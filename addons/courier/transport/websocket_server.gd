extends "res://addons/courier/transport/transport_server.gd"

## WebSocket (TCP) server transport. Pass a certificate and private key to
## enable TLS (wss://). It accepts plain TCP streams through TCPServer, so the
## transport also works in headless builds.

const Protocol = preload("res://addons/courier/core/protocol.gd")
const MAX_PACKETS_PER_TICK := 8
const MAX_ACCEPTS_PER_POLL := 16
const BUFFER_SIZE := Protocol.MAX_PACKET_SIZE

var _secure := false
var _tls_options: TLSOptions
var _server: TCPServer
var _peers: Dictionary[int, WebSocketPeer] = {}
var _tls: Dictionary[int, StreamPeerTLS] = {}
var _connected: Dictionary[int, bool] = {}
var _max_clients := 0
var _next_id := 0
var _max_packets_per_tick := MAX_PACKETS_PER_TICK


func _init(
	secure := false,
	certificate: X509Certificate = null,
	private_key: CryptoKey = null,
	max_packets_per_tick := MAX_PACKETS_PER_TICK
):
	_secure = secure
	_max_packets_per_tick = max_packets_per_tick

	if _secure:
		assert(certificate != null, "secure WebSocket transport needs a certificate")
		assert(private_key != null, "secure WebSocket transport needs a private key")
		_tls_options = TLSOptions.server(private_key, certificate)


func open(host: String, port: int, max_clients: int) -> Error:
	_closed = false
	if _server != null:
		_server.stop()
		_server = null
	for peer in _peers.values():
		(peer as WebSocketPeer).close()
	for peer in _tls.values():
		(peer as StreamPeerTLS).disconnect_from_stream()

	_peers.clear()
	_tls.clear()
	_connected.clear()
	_max_clients = max_clients
	_next_id = 0

	var server := TCPServer.new()
	var bind := host
	if bind == "" or bind == "0.0.0.0":
		bind = "*"

	var err := server.listen(port, bind)
	if err != OK:
		return err

	_server = server
	return OK


func poll(dt: float) -> void:
	poll_budgeted(dt, 0)


func poll_budgeted(_dt: float, deadline_us := 0) -> void:
	if _server == null:
		return

	_try_accept(deadline_us)

	for peer_id in _tls.keys():
		if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
			return

		var tls := _tls[peer_id] as StreamPeerTLS
		if tls == null:
			_close_peer(peer_id)
			continue

		tls.poll()
		match tls.get_status():
			StreamPeerTLS.STATUS_CONNECTED:
				var ws := WebSocketPeer.new()
				ws.inbound_buffer_size = BUFFER_SIZE
				ws.outbound_buffer_size = BUFFER_SIZE
				if ws.accept_stream(tls) != OK:
					_close_peer(peer_id)
					continue
				_tls.erase(peer_id)
				_peers[peer_id] = ws

			StreamPeerTLS.STATUS_ERROR, \
			StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH, \
			StreamPeerTLS.STATUS_DISCONNECTED:
				_close_peer(peer_id)

	for peer_id in _peers.keys():
		if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
			return

		var peer := _peers[peer_id] as WebSocketPeer
		if peer == null:
			_disconnect_peer(peer_id)
			continue

		peer.poll()
		match peer.get_ready_state():
			WebSocketPeer.STATE_OPEN:
				if not _connected.has(peer_id):
					_connected[peer_id] = true
					client_connected.emit(peer_id)

				for i in mini(_max_packets_per_tick, peer.get_available_packet_count()):
					if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
						return
					packet_received.emit(peer_id, peer.get_packet())

			WebSocketPeer.STATE_CLOSED:
				_disconnect_peer(peer_id)


func send_to(target: Variant, buf: PackedByteArray) -> void:
	match typeof(target):
		TYPE_INT:
			var peer := _peers.get(target) as WebSocketPeer
			if peer != null and peer.get_ready_state() == WebSocketPeer.STATE_OPEN:
				peer.send(buf)

		TYPE_ARRAY:
			for id in target:
				var peer := _peers.get(id) as WebSocketPeer
				if peer != null and peer.get_ready_state() == WebSocketPeer.STATE_OPEN:
					peer.send(buf)

		TYPE_CALLABLE:
			for id in _peers:
				var peer := _peers[id] as WebSocketPeer
				if peer.get_ready_state() == WebSocketPeer.STATE_OPEN and target.call(id):
					peer.send(buf)


func kick(id: int) -> void:
	var peer := _peers.get(id) as WebSocketPeer
	if peer != null:
		peer.close()
		return
	if _tls.has(id):
		_close_peer(id)


func close() -> void:
	if _server != null:
		_server.stop()
		_server = null

	for peer in _peers.values():
		(peer as WebSocketPeer).close()
	for peer in _tls.values():
		(peer as StreamPeerTLS).disconnect_from_stream()

	_peers.clear()
	_tls.clear()
	_connected.clear()
	_notify_closed()


func _try_accept(deadline_us := 0) -> void:
	for i in MAX_ACCEPTS_PER_POLL:
		if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
			return
		if not _server.is_connection_available():
			return

		if _peers.size() + _tls.size() >= _max_clients:
			var drop := _server.take_connection()
			if drop != null:
				drop.disconnect_from_host()
			return

		_accept_one()


func _accept_one() -> void:
	var stream := _server.take_connection()
	if stream == null:
		return

	_next_id += 1
	var peer_id := _next_id

	if _secure:
		var tls := StreamPeerTLS.new()
		if tls.accept_stream(stream, _tls_options) != OK:
			stream.disconnect_from_host()
			return
		_tls[peer_id] = tls
		return

	var ws := WebSocketPeer.new()
	ws.inbound_buffer_size = BUFFER_SIZE
	ws.outbound_buffer_size = BUFFER_SIZE
	if ws.accept_stream(stream) != OK:
		stream.disconnect_from_host()
		return
	_peers[peer_id] = ws


func _disconnect_peer(id: int) -> void:
	var was_connected := _connected.has(id)
	_peers.erase(id)
	_tls.erase(id)
	_connected.erase(id)
	if was_connected:
		client_disconnected.emit(id)


func _close_peer(id: int) -> void:
	var tls := _tls.get(id) as StreamPeerTLS
	if tls != null:
		tls.disconnect_from_stream()

	var was_connected := _connected.has(id)
	_tls.erase(id)
	_peers.erase(id)
	_connected.erase(id)
	if was_connected:
		client_disconnected.emit(id)

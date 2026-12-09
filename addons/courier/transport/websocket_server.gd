extends "res://addons/courier/transport/transport_server.gd"

## WebSocket (TCP) server transport.
##
## [param secure] enables TLS (wss://) using [param certificate] and
## [param private_key]. [param max_packets_per_tick] caps how many frames a
## single poll_once() may read. It accepts TCP streams through TCPServer, so it
## also works in headless builds.

const MAX_PACKETS_PER_TICK := 8
const BUFFER_SIZE := Protocol.MAX_PACKET_SIZE
const MAX_PENDING_BYTES := Protocol.MAX_PACKET_SIZE * 2
const CLOSE_TIMEOUT_MS := 1000

var _secure := false
var _tls_options: TLSOptions
var _server: TCPServer
var _peers: Dictionary[int, WebSocketPeer] = {}
var _tls: Dictionary[int, StreamPeerTLS] = {}
var _connected: Dictionary[int, bool] = {}
var _max_clients := 0
var _next_id := 0
var _max_packets_per_tick := MAX_PACKETS_PER_TICK
var _closing := false
var _close_started := 0

## Peers that reported at least one queued packet, so they can be served
## without polling every connection per packet.
var _ready_peers: Array[int] = []
var _queued: Dictionary[int, bool] = {}
## Per-peer outbound queue used when WebSocketPeer.send() cannot accept a frame.
var _pending: Dictionary[int, Array] = {}
var _pending_bytes: Dictionary[int, int] = {}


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
	_closing = false
	_close_started = 0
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
	_ready_peers.clear()
	_queued.clear()
	_pending.clear()
	_pending_bytes.clear()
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
	for i in _max_packets_per_tick:
		if not poll_once(dt):
			break


func poll_once(_dt: float) -> bool:
	if _closing:
		_poll_closing()
		return not _closed

	if _server == null:
		return false

	var did_work := false

	if _server.is_connection_available():
		if _peers.size() + _tls.size() >= _max_clients:
			var drop := _server.take_connection()
			if drop != null:
				drop.disconnect_from_host()
		else:
			_accept_one()
		did_work = true

	for peer_id in _tls.keys():
		var tls := _tls[peer_id] as StreamPeerTLS
		if tls == null:
			_close_peer(peer_id)
			did_work = true
			continue

		tls.poll()
		match tls.get_status():
			StreamPeerTLS.STATUS_CONNECTED:
				var ws := WebSocketPeer.new()
				ws.inbound_buffer_size = BUFFER_SIZE
				ws.outbound_buffer_size = BUFFER_SIZE
				if ws.accept_stream(tls) != OK:
					_close_peer(peer_id)
					did_work = true
					continue
				_tls.erase(peer_id)
				_peers[peer_id] = ws
				did_work = true

			StreamPeerTLS.STATUS_ERROR, \
			StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH, \
			StreamPeerTLS.STATUS_DISCONNECTED:
				_close_peer(peer_id)
				did_work = true

	if not _tls.is_empty():
		# Keep the TLS handshake moving while the RPC budget allows it.
		did_work = true

	if not _ready_peers.is_empty():
		var peer_id: int = _ready_peers.pop_front()
		_queued.erase(peer_id)
		var peer := _peers.get(peer_id) as WebSocketPeer
		if peer == null:
			_disconnect_peer(peer_id)
			return true

		peer.poll()
		_flush_pending(peer_id, peer)
		match peer.get_ready_state():
			WebSocketPeer.STATE_OPEN:
				if peer.get_available_packet_count() > 0:
					packet_received.emit(peer_id, peer.get_packet())
					if (
						peer.get_ready_state() == WebSocketPeer.STATE_OPEN
						and peer.get_available_packet_count() > 0
					):
						_enqueue_peer(peer_id)
				return true

			WebSocketPeer.STATE_CLOSED:
				_disconnect_peer(peer_id)

		return true

	for peer_id in _peers.keys():
		var peer := _peers[peer_id] as WebSocketPeer
		if peer == null:
			_disconnect_peer(peer_id)
			did_work = true
			continue

		peer.poll()
		if _flush_pending(peer_id, peer):
			did_work = true

		match peer.get_ready_state():
			WebSocketPeer.STATE_OPEN:
				if not _connected.has(peer_id):
					_connected[peer_id] = true
					client_connected.emit(peer_id)
					did_work = true

				if peer.get_available_packet_count() > 0:
					_enqueue_peer(peer_id)
					did_work = true

			WebSocketPeer.STATE_CONNECTING:
				did_work = true

			WebSocketPeer.STATE_CLOSED:
				_disconnect_peer(peer_id)
				did_work = true

	return did_work


func send_to(target: Variant, buf: PackedByteArray) -> void:
	match typeof(target):
		TYPE_INT:
			_send_to_id(target, buf)

		TYPE_ARRAY:
			for id in target:
				_send_to_id(id, buf)

		TYPE_CALLABLE:
			for id in _peers:
				if target.call(id):
					_send_to_id(id, buf)


func _send_to_id(id: int, buf: PackedByteArray) -> void:
	var peer := _peers.get(id) as WebSocketPeer
	if peer == null or peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return

	if _pending.has(id):
		_queue_send(id, buf)
		return

	if peer.send(buf) != OK:
		_queue_send(id, buf)


func _queue_send(id: int, buf: PackedByteArray) -> void:
	var used: int = _pending_bytes.get(id, 0)
	if used + buf.size() > MAX_PENDING_BYTES:
		error.emit()
		return

	var queue: Array = _pending.get(id, [])
	queue.push_back(buf)
	_pending[id] = queue
	_pending_bytes[id] = used + buf.size()


func _flush_pending(id: int, peer: WebSocketPeer) -> bool:
	var queue: Array = _pending.get(id, [])
	if queue.is_empty():
		return false

	if peer.send(queue[0]) != OK:
		return false

	var size: int = (queue[0] as PackedByteArray).size()
	queue.pop_front()
	if queue.is_empty():
		_pending.erase(id)
		_pending_bytes.erase(id)
	else:
		_pending_bytes[id] = maxi(0, int(_pending_bytes.get(id, 0)) - size)
	return true


func _enqueue_peer(id: int) -> void:
	if _queued.has(id):
		return
	_queued[id] = true
	_ready_peers.push_back(id)


func kick(id: int) -> void:
	_drop_peer_buffers(id)
	var peer := _peers.get(id) as WebSocketPeer
	if peer != null:
		peer.close()
		return
	if _tls.has(id):
		_close_peer(id)


func close() -> void:
	if _closing:
		return

	_closing = true
	_close_started = Time.get_ticks_msec()
	if _server != null:
		_server.stop()
		_server = null

	_ready_peers.clear()
	_queued.clear()
	_pending.clear()
	_pending_bytes.clear()

	for peer in _peers.values():
		(peer as WebSocketPeer).close()
	for peer in _tls.values():
		(peer as StreamPeerTLS).disconnect_from_stream()

	if _peers.is_empty() and _tls.is_empty():
		_finish_close()


func _poll_closing() -> void:
	for peer_id in _peers.keys():
		var peer := _peers[peer_id] as WebSocketPeer
		if peer == null:
			_disconnect_peer(peer_id)
			continue
		peer.poll()
		if peer.get_ready_state() == WebSocketPeer.STATE_CLOSED:
			_disconnect_peer(peer_id)

	for peer_id in _tls.keys():
		var tls := _tls[peer_id] as StreamPeerTLS
		if tls == null:
			_close_peer(peer_id)
			continue
		tls.poll()
		match tls.get_status():
			StreamPeerTLS.STATUS_ERROR, \
			StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH, \
			StreamPeerTLS.STATUS_DISCONNECTED:
				_close_peer(peer_id)

	if _peers.is_empty() and _tls.is_empty():
		_finish_close()
	elif Time.get_ticks_msec() - _close_started >= CLOSE_TIMEOUT_MS:
		_finish_close()


func _finish_close() -> void:
	for peer in _peers.values():
		(peer as WebSocketPeer).close()
	for peer in _tls.values():
		(peer as StreamPeerTLS).disconnect_from_stream()

	_peers.clear()
	_tls.clear()
	_connected.clear()
	_ready_peers.clear()
	_queued.clear()
	_pending.clear()
	_pending_bytes.clear()
	_closing = false
	_notify_closed()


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


func _drop_peer_buffers(id: int) -> void:
	_queued.erase(id)
	_ready_peers.erase(id)
	_pending.erase(id)
	_pending_bytes.erase(id)


func _disconnect_peer(id: int) -> void:
	var was_connected := _connected.has(id)
	_drop_peer_buffers(id)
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
	_drop_peer_buffers(id)
	_tls.erase(id)
	_peers.erase(id)
	_connected.erase(id)
	if was_connected:
		client_disconnected.emit(id)

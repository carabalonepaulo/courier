extends "res://addons/courier/transport/transport_server.gd"

## Raw TCP server transport.
##
## [param secure] enables TLS (tls://) using [param certificate] and
## [param private_key]. Packets are length-prefixed by [code]tcp_framing.gd[/code].

const Framing = preload("res://addons/courier/transport/tcp_framing.gd")
const CLOSE_TIMEOUT_MS := 1000
const MAX_PENDING_BYTES := Protocol.MAX_PACKET_SIZE * 2
const FLUSH_THRESHOLD := 16 * 1024


class Peer extends RefCounted:
	var id := 0
	var tcp: StreamPeerTCP
	var tls: StreamPeerTLS
	var stream: StreamPeer
	var connected := false
	var sent_since_poll := false
	var framing
	var outbox := PackedByteArray()


var _server: TCPServer
var _peers: Dictionary[int, Peer] = {}
var _order: Array[int] = []
var _cursor := 0
var _next_id := 0
var _max_clients := 0
var _secure := false
var _tls_options: TLSOptions
var _closing := false
var _close_started := 0


func _init(
	secure := false,
	certificate: X509Certificate = null,
	private_key: CryptoKey = null
):
	_secure = secure
	if _secure:
		assert(certificate != null, "secure TCP transport needs a certificate")
		assert(private_key != null, "secure TCP transport needs a private key")
		_tls_options = TLSOptions.server(private_key, certificate)


func open(host: String, port: int, max_clients: int) -> Error:
	_reset()
	_closed = false
	_max_clients = max_clients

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
	for i in MAX_POLL_STEPS:
		if not poll_once(dt):
			break


func poll_once(_dt: float) -> bool:
	if _closing:
		return _poll_closing()
	if _server == null:
		return false

	if _server.is_connection_available():
		if _peers.size() >= _max_clients:
			var drop := _server.take_connection()
			if drop != null:
				drop.disconnect_from_host()
		else:
			_accept_one()
		return true

	var count := _order.size()
	for i in count:
		if _order.is_empty():
			break
		_cursor = _cursor % _order.size()
		var id: int = _order[_cursor]
		_cursor += 1
		var peer: Peer = _peers.get(id)
		if peer == null:
			continue
		if _poll_peer(peer):
			return true
	return false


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


func kick(id: int) -> void:
	var peer: Peer = _peers.get(id)
	if peer != null:
		_drop_peer(id, peer.connected)


func close() -> void:
	if _closing:
		return

	_closing = true
	_close_started = Time.get_ticks_msec()

	if _server != null:
		_server.stop()
		_server = null

	var pending := false
	for peer in _peers.values():
		if peer.tls != null:
			peer.tls.disconnect_from_stream()
			pending = true
		elif peer.tcp != null:
			peer.tcp.disconnect_from_host()

	if not pending:
		_finish_close()


func _accept_one() -> void:
	var tcp := _server.take_connection()
	if tcp == null:
		return

	_next_id += 1
	var peer := Peer.new()
	peer.id = _next_id
	peer.tcp = tcp
	peer.framing = Framing.new()

	if _secure:
		var tls := StreamPeerTLS.new()
		if tls.accept_stream(tcp, _tls_options) != OK:
			tcp.disconnect_from_host()
			return
		peer.tls = tls
	else:
		peer.stream = tcp
		peer.connected = true

	_peers[peer.id] = peer
	_order.push_back(peer.id)

	if not _secure:
		client_connected.emit(peer.id)


func _poll_peer(peer: Peer) -> bool:
	# Deliver buffered frames before touching the socket again.
	if peer.connected:
		var buffered: PackedByteArray = peer.framing.next_frame()
		if peer.framing.invalid:
			error.emit()
			_drop_peer(peer.id, true)
			return true
		if not buffered.is_empty():
			packet_received.emit(peer.id, buffered)
			_flush_if_needed(peer)
			return true

	if peer.tls != null:
		peer.tcp.poll()
		peer.tls.poll()
		match peer.tls.get_status():
			StreamPeerTLS.STATUS_HANDSHAKING:
				return true
			StreamPeerTLS.STATUS_CONNECTED:
				if not peer.connected:
					peer.connected = true
					peer.stream = peer.tls
					client_connected.emit(peer.id)
					return true
			_:
				_drop_peer(peer.id, peer.connected)
				return true
	else:
		var err := peer.tcp.poll()
		if err != OK:
			_drop_peer(peer.id, peer.connected)
			return true
		match peer.tcp.get_status():
			StreamPeerTCP.STATUS_CONNECTED:
				pass
			_:
				_drop_peer(peer.id, peer.connected)
				return true

	if peer.stream == null:
		return false

	var available := peer.stream.get_available_bytes()
	if available > 0:
		var result := peer.stream.get_partial_data(available)
		if result[0] != OK:
			_drop_peer(peer.id, peer.connected)
			return true
		var data: PackedByteArray = result[1]
		if not data.is_empty():
			peer.framing.feed(data)
			var frame: PackedByteArray = peer.framing.next_frame()
			if peer.framing.invalid:
				error.emit()
				_drop_peer(peer.id, peer.connected)
				return true
			if not frame.is_empty():
				packet_received.emit(peer.id, frame)
				_flush_if_needed(peer)
			return true

	return _flush_peer(peer)


func _send_to_id(id: int, buf: PackedByteArray) -> void:
	var peer: Peer = _peers.get(id)
	if peer == null or not peer.connected:
		return

	var framed := Framing.encode(buf)
	if peer.outbox.size() + framed.size() > MAX_PENDING_BYTES:
		error.emit()
		return

	peer.outbox.append_array(framed)
	if not peer.sent_since_poll or peer.outbox.size() >= FLUSH_THRESHOLD:
		_flush_peer(peer)
	peer.sent_since_poll = true


## Releases everything queued during this poll, one write per peer. Called once
## by Server.poll() at the end of the tick; the next send may flush immediately.
func flush() -> void:
	for peer in _peers.values():
		if peer.connected:
			_flush_peer(peer)
			peer.sent_since_poll = false


func _flush_if_needed(peer: Peer) -> void:
	if peer.outbox.size() >= FLUSH_THRESHOLD:
		_flush_peer(peer)
		peer.sent_since_poll = true


func _flush_peer(peer: Peer) -> bool:
	if peer.stream == null or peer.outbox.is_empty():
		return false

	var result := peer.stream.put_partial_data(peer.outbox)
	if result[0] != OK:
		if result[0] == ERR_BUSY:
			return false
		_drop_peer(peer.id, peer.connected)
		return true

	var sent: int = result[1]
	if sent <= 0:
		return false
	if sent >= peer.outbox.size():
		peer.outbox.clear()
	else:
		peer.outbox = peer.outbox.slice(sent)
	return true


func _drop_peer(id: int, notify: bool) -> void:
	var peer: Peer = _peers.get(id)
	if peer == null:
		return

	if peer.tls != null:
		peer.tls.disconnect_from_stream()
	if peer.tcp != null:
		peer.tcp.disconnect_from_host()

	_peers.erase(id)
	var index := _order.find(id)
	if index >= 0:
		_order.remove_at(index)
		if _cursor > index:
			_cursor -= 1

	if notify:
		peer.connected = false
		client_disconnected.emit(id)


func _poll_closing() -> bool:
	var pending := false
	for peer in _peers.values():
		if peer.tls == null:
			continue
		var status: int = peer.tls.get_status()
		if status == StreamPeerTLS.STATUS_HANDSHAKING or status == StreamPeerTLS.STATUS_CONNECTED:
			peer.tls.poll()
			status = peer.tls.get_status()
		match status:
			StreamPeerTLS.STATUS_HANDSHAKING, StreamPeerTLS.STATUS_CONNECTED:
				pending = true
			_:
				peer.tls = null

	if pending and Time.get_ticks_msec() - _close_started < CLOSE_TIMEOUT_MS:
		return true

	_finish_close()
	return false


func _finish_close() -> void:
	for peer in _peers.values():
		if peer.tls != null:
			peer.tls.disconnect_from_stream()
		if peer.tcp != null:
			peer.tcp.disconnect_from_host()

	_peers.clear()
	_order.clear()
	_cursor = 0
	_closing = false
	_notify_closed()


func _reset() -> void:
	if _server != null:
		_server.stop()
		_server = null

	for peer in _peers.values():
		if peer.tls != null:
			peer.tls.disconnect_from_stream()
		if peer.tcp != null:
			peer.tcp.disconnect_from_host()

	_peers.clear()
	_order.clear()
	_cursor = 0
	_next_id = 0
	_closing = false
	_close_started = 0

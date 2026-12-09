extends "res://addons/courier/transport/transport_client.gd"

## WebSocket (TCP) client transport.
##
## [param secure] selects wss://. [param max_packets_per_tick] caps how many
## frames a single poll_once() may read. [param tls_client_options] overrides
## certificate verification (custom CAs, or TLSOptions.client_unsafe() in tests).

const MAX_PACKETS_PER_TICK := 8
const BUFFER_SIZE := Protocol.MAX_PACKET_SIZE
const MAX_PENDING_BYTES := Protocol.MAX_PACKET_SIZE * 2
const CLOSE_TIMEOUT_MS := 1000

var _secure := false
var _max_packets_per_tick := MAX_PACKETS_PER_TICK
var _tls_client_options: TLSOptions
var _client: WebSocketPeer
var _connected := false
var _closing := false
var _close_started := 0
var _pending: Array[PackedByteArray] = []
var _pending_bytes := 0


func _init(
	secure := false,
	max_packets_per_tick := MAX_PACKETS_PER_TICK,
	tls_client_options: TLSOptions = null
):
	_secure = secure
	_max_packets_per_tick = max_packets_per_tick
	_tls_client_options = tls_client_options


func connect_to_server(host: String, port: int) -> void:
	_closed = false
	_connected = false
	_closing = false
	_close_started = 0
	_pending.clear()
	_pending_bytes = 0
	if _client != null:
		_client.close()
		_client = null

	var peer := WebSocketPeer.new()
	peer.inbound_buffer_size = BUFFER_SIZE
	peer.outbound_buffer_size = BUFFER_SIZE
	var err := peer.connect_to_url(
		"%s://%s:%d" % ["wss" if _secure else "ws", host, port],
		_tls_client_options
	)
	if err != OK:
		error.emit()
		_notify_closed()
		return

	_client = peer


func poll(dt: float) -> void:
	for i in _max_packets_per_tick:
		if not poll_once(dt):
			break


func poll_once(_dt: float) -> bool:
	if _closing:
		if _client == null:
			_finish_close()
			return false
		_client.poll()
		if _client.get_ready_state() == WebSocketPeer.STATE_CLOSED:
			_finish_close()
			return false
		if Time.get_ticks_msec() - _close_started >= CLOSE_TIMEOUT_MS:
			_finish_close()
			return false
		return true

	if _client == null:
		return false

	_client.poll()
	var state := _client.get_ready_state()

	if state == WebSocketPeer.STATE_OPEN:
		if not _pending.is_empty():
			_flush_pending()
			return true

		if not _connected:
			_connected = true
			connected.emit()
			return true

		if _client.get_available_packet_count() > 0:
			packet_received.emit(_client.get_packet())
			return true
		return false

	if state == WebSocketPeer.STATE_CLOSING:
		return true

	if state == WebSocketPeer.STATE_CLOSED:
		var was_connected := _connected
		_connected = false
		_client = null
		_pending.clear()
		_pending_bytes = 0
		if was_connected:
			disconnected.emit()
		else:
			error.emit()
		_notify_closed()
		return false

	return true


func send(buf: PackedByteArray) -> void:
	if _closing or _client == null:
		return
	if _client.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return

	# Preserve order once a send has been queued.
	if not _pending.is_empty():
		_queue_send(buf)
		return

	if _client.send(buf) != OK:
		_queue_send(buf)


func _queue_send(buf: PackedByteArray) -> void:
	if _pending_bytes + buf.size() > MAX_PENDING_BYTES:
		error.emit()
		return
	_pending.push_back(buf)
	_pending_bytes += buf.size()


func _flush_pending() -> void:
	if _pending.is_empty():
		return
	var err := _client.send(_pending[0])
	if err != OK:
		return
	_pending_bytes -= _pending[0].size()
	_pending.pop_front()


func close() -> void:
	if _closing:
		return

	_closing = true
	_close_started = Time.get_ticks_msec()
	_pending.clear()
	_pending_bytes = 0

	if _client == null:
		_finish_close()
		return

	_client.close()


func _finish_close() -> void:
	if _client != null:
		_client.close()
		_client = null

	var was_connected := _connected
	_connected = false
	_closing = false
	_pending.clear()
	_pending_bytes = 0

	if was_connected:
		disconnected.emit()
	_notify_closed()

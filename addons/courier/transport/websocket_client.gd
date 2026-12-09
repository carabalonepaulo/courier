extends "res://addons/courier/transport/transport_client.gd"

## WebSocket (TCP) client transport. [param secure] selects wss://.

const Protocol = preload("res://addons/courier/core/protocol.gd")
const MAX_PACKETS_PER_TICK := 8
const BUFFER_SIZE := Protocol.MAX_PACKET_SIZE

var _secure := false
var _max_packets_per_tick := MAX_PACKETS_PER_TICK
var _client: WebSocketPeer
var _connected := false


func _init(secure := false, max_packets_per_tick := MAX_PACKETS_PER_TICK):
	_secure = secure
	_max_packets_per_tick = max_packets_per_tick


func connect_to_server(host: String, port: int) -> void:
	_closed = false
	_connected = false
	if _client != null:
		_client.close()
		_client = null

	var peer := WebSocketPeer.new()
	peer.inbound_buffer_size = BUFFER_SIZE
	peer.outbound_buffer_size = BUFFER_SIZE
	var err := peer.connect_to_url("%s://%s:%d" % ["wss" if _secure else "ws", host, port])
	if err != OK:
		error.emit()
		_notify_closed()
		return

	_client = peer


func poll(dt: float) -> void:
	poll_budgeted(dt, 0)


func poll_budgeted(_dt: float, deadline_us := 0) -> void:
	if _client == null:
		return
	if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
		return

	_client.poll()
	var state := _client.get_ready_state()

	if state == WebSocketPeer.STATE_OPEN:
		if not _connected:
			_connected = true
			connected.emit()

		for i in mini(_max_packets_per_tick, _client.get_available_packet_count()):
			if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
				return
			packet_received.emit(_client.get_packet())

	elif state == WebSocketPeer.STATE_CLOSED:
		var was_connected := _connected
		_connected = false
		_client = null
		if was_connected:
			disconnected.emit()
		else:
			error.emit()
		_notify_closed()


func send(buf: PackedByteArray) -> void:
	if _client == null:
		return
	if _client.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	_client.send(buf)


func close() -> void:
	if _client != null:
		_client.close()
		_client = null

	if _connected:
		_connected = false
		disconnected.emit()

	_notify_closed()

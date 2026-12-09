extends "res://addons/courier/core/peer.gd"

## RPC client. Create it with a transport and an optional ClientOptions, call
## [method start] once, and keep calling [method poll] from your loop.

const TaskPool = preload("res://addons/courier/core/task_pool.gd")
const ClientOptions = preload("res://addons/courier/core/client_options.gd")
const TransportClient = preload("res://addons/courier/transport/transport_client.gd")

## Emitted after the version handshake succeeds.
signal connected
## Emitted once after a successful connection ends.
signal disconnected

var _transport: TransportClient
var _options: ClientOptions
var _pool := TaskPool.new()
var _ready := false
var _should_run := false
var _connected_once := false
var _outbox: Array = []
var _started_at := 0


func _init(transport: TransportClient, options: ClientOptions = null):
	assert(transport != null, "Courier.Client needs a transport")

	_transport = transport
	_options = options if options != null else ClientOptions.new()
	_pool.max_active = _options.max_pending_invokes
	_max_packet_size = _options.max_packet_size


## Starts connecting. Safe to call again after [method stop].
func start() -> void:
	if _should_run:
		return

	_connect_transport()
	_should_run = true
	_ready = false
	_connected_once = false
	_outbox.clear()
	_started_at = Time.get_ticks_msec()
	_transport.connect_to_server(_options.host, _options.port)


## Closes the transport and fails every pending invoke.
func stop() -> void:
	_should_run = false
	_ready = false
	_outbox.clear()
	_transport.close()
	_disconnect_transport()
	_pool.fail_all(_report, Protocol.ErrorCode.DISCONNECTED, "client stopped")
	_notify_disconnected()


## Services the transport and expires timed out invokes.
##
## At most [member ClientOptions.poll_budget_ms] milliseconds are spent on
## packet processing per call. Remaining packets are left for the next poll.
func poll(dt: float = 0.0) -> void:
	var deadline := _make_deadline(_options.poll_budget_ms)
	_poll_transport(_transport, dt, deadline)

	if _should_run and not _ready and _options.handshake_timeout_ms > 0:
		if Time.get_ticks_msec() - _started_at > _options.handshake_timeout_ms:
			_report(Protocol.ErrorCode.TIMEOUT, "handshake timed out")
			_close_from_error("handshake timed out")
			return

	var now := Time.get_ticks_msec()
	if _pool._next_deadline != 0 and now >= _pool._next_deadline:
		_pool.expire(now, _report)


## True after the version handshake completed, i.e. when [signal connected] has
## fired and calls can be sent. False while connecting, after [method stop] and
## after a disconnect.
func is_ready() -> bool:
	return _ready


## Fire-and-forget call. It has no result; use [method invoke] when you need one.
func exec(fn_path: StringName, args: Array = []) -> void:
	if not _should_run:
		_report(Protocol.ErrorCode.DISCONNECTED, "client is not started")
		return

	var pair: Vector2i = _path_cache.get(fn_path, INVALID_PATH_PAIR)
	if pair == INVALID_PATH_PAIR:
		var ids := Protocol.split_path(fn_path)
		if ids.is_empty():
			_report(Protocol.ErrorCode.PROTOCOL, "invalid function path: %s" % fn_path)
			return
		pair = Vector2i(ids[0], ids[1])
		_path_cache[fn_path] = pair

	_send_or_queue([Protocol.EXEC, pair.x, pair.y, args])


## Calls a remote function and awaits its result.
##
## Returns null on error, timeout or disconnect. Connect to [signal error] to
## inspect the reason. [param timeout_ms] = 0 waits until a result arrives or the
## connection ends.
func invoke(fn_path: StringName, args: Array = [], timeout_ms := 0) -> Variant:
	if not _should_run:
		_report(Protocol.ErrorCode.DISCONNECTED, "client is not started")
		return null

	var pair: Vector2i = _path_cache.get(fn_path, INVALID_PATH_PAIR)
	if pair == INVALID_PATH_PAIR:
		var ids := Protocol.split_path(fn_path)
		if ids.is_empty():
			_report(Protocol.ErrorCode.PROTOCOL, "invalid function path: %s" % fn_path)
			return null
		pair = Vector2i(ids[0], ids[1])
		_path_cache[fn_path] = pair

	var deadline := 0
	if timeout_ms > 0:
		deadline = Time.get_ticks_msec() + timeout_ms

	var task := _pool.acquire(fn_path, deadline)
	if task == null:
		_report(
			Protocol.ErrorCode.BUSY,
			"too many pending invokes (max %d)" % _options.max_pending_invokes
		)
		return null

	if not _send_or_queue([Protocol.INVOKE, pair.x, pair.y, args, task.id]):
		_pool.release(task)
		return null

	# A transport could theoretically deliver the result synchronously.
	if task.completed:
		var early: Variant = task.result
		_pool.release(task)
		return early

	var value: Variant = await task.done
	_pool.release(task)
	return value


func _send_or_queue(packet: Array) -> bool:
	var buf := var_to_bytes(packet)
	if buf.is_empty():
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return false

	if _ready:
		_transport.send(buf)
	else:
		_outbox.push_back(buf)
	return true


func _send_packet(packet: Array) -> bool:
	var buf := var_to_bytes(packet)
	if buf.is_empty():
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return false

	_transport.send(buf)
	return true


func _send_to_peer(_peer_id: int, packet: Array) -> bool:
	var buf := var_to_bytes(packet)
	if buf.is_empty():
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return false
	_transport.send(buf)
	return true


func _flush_outbox() -> void:
	for buf in _outbox:
		# Drop invokes that already timed out while the handshake was pending.
		var packet := _decode_packet(buf)
		if (
			not packet.is_empty()
			and typeof(packet[0]) == TYPE_INT
			and packet[0] == Protocol.INVOKE
		):
			if packet.size() < 5 or typeof(packet[4]) != TYPE_INT or _pool.get_task(packet[4]) == null:
				continue
		_transport.send(buf)
	_outbox.clear()


func _notify_disconnected() -> void:
	if not _connected_once:
		return
	_connected_once = false
	disconnected.emit()


func _connect_transport() -> void:
	if not _transport.connected.is_connected(_on_transport_connected):
		_transport.connected.connect(_on_transport_connected)
	if not _transport.disconnected.is_connected(_on_transport_disconnected):
		_transport.disconnected.connect(_on_transport_disconnected)
	if not _transport.error.is_connected(_on_transport_error):
		_transport.error.connect(_on_transport_error)
	if not _transport.packet_received.is_connected(_on_packet):
		_transport.packet_received.connect(_on_packet)


func _disconnect_transport() -> void:
	# Break the RefCounted cycle transport -> Callable(self) -> client.
	if _transport.connected.is_connected(_on_transport_connected):
		_transport.connected.disconnect(_on_transport_connected)
	if _transport.disconnected.is_connected(_on_transport_disconnected):
		_transport.disconnected.disconnect(_on_transport_disconnected)
	if _transport.error.is_connected(_on_transport_error):
		_transport.error.disconnect(_on_transport_error)
	if _transport.packet_received.is_connected(_on_packet):
		_transport.packet_received.disconnect(_on_packet)


func _close_from_error(reason: String) -> void:
	_should_run = false
	_ready = false
	_outbox.clear()
	_transport.close()
	_disconnect_transport()
	_pool.fail_all(_report, Protocol.ErrorCode.DISCONNECTED, reason)
	_notify_disconnected()


func _on_transport_connected() -> void:
	if not _should_run:
		return
	_send_packet([Protocol.HELLO, Protocol.PROTOCOL_VERSION])


func _on_transport_disconnected() -> void:
	_should_run = false
	_ready = false
	_outbox.clear()
	_disconnect_transport()
	_pool.fail_all(_report, Protocol.ErrorCode.DISCONNECTED, "connection closed")
	_notify_disconnected()


func _on_transport_error() -> void:
	_report(Protocol.ErrorCode.INTERNAL, "transport error")
	_close_from_error("transport error")


func _on_packet(packet_buf: PackedByteArray) -> void:
	var packet := _decode_packet(packet_buf)
	if packet.is_empty():
		_report(Protocol.ErrorCode.PROTOCOL, "invalid packet from server")
		return

	if typeof(packet[0]) != TYPE_INT:
		_report(Protocol.ErrorCode.PROTOCOL, "invalid packet action from server")
		return

	var action: int = packet[0]
	match action:
		Protocol.HELLO_ACK:
			if _ready:
				return
			if packet.size() != 2 or typeof(packet[1]) != TYPE_INT:
				_report(Protocol.ErrorCode.PROTOCOL, "malformed handshake reply")
				_close_from_error("malformed handshake reply")
				return
			if packet[1] != Protocol.PROTOCOL_VERSION:
				_report(
					Protocol.ErrorCode.VERSION_MISMATCH,
					"protocol version mismatch (server=%s, client=%s)" % [
						packet[1],
						Protocol.PROTOCOL_VERSION,
					]
				)
				_close_from_error("protocol version mismatch")
				return

			_ready = true
			_connected_once = true
			_flush_outbox()
			connected.emit()

		Protocol.REJECT:
			var reason := "connection rejected by server"
			if packet.size() >= 3 and typeof(packet[2]) == TYPE_STRING:
				reason = packet[2]
			_report(Protocol.ErrorCode.VERSION_MISMATCH, reason)
			_close_from_error(reason)

		Protocol.EXEC:
			if not _require_ready("EXEC"):
				return
			if (
				packet.size() != 4
				or typeof(packet[1]) != TYPE_INT
				or typeof(packet[2]) != TYPE_INT
				or typeof(packet[3]) != TYPE_ARRAY
			):
				_report(Protocol.ErrorCode.PROTOCOL, "malformed EXEC packet from server")
				return
			_dispatch_request(action, packet, -1)

		Protocol.INVOKE:
			if not _require_ready("INVOKE"):
				return
			if (
				packet.size() != 5
				or typeof(packet[1]) != TYPE_INT
				or typeof(packet[2]) != TYPE_INT
				or typeof(packet[3]) != TYPE_ARRAY
				or typeof(packet[4]) != TYPE_INT
			):
				_report(Protocol.ErrorCode.PROTOCOL, "malformed INVOKE packet from server")
				return
			_dispatch_request(action, packet, -1)

		Protocol.RESULT:
			if (
				packet.size() != 3
				or typeof(packet[1]) != TYPE_INT
			):
				_report(Protocol.ErrorCode.PROTOCOL, "malformed RESULT packet from server")
				return

			var task = _pool.take(packet[1])
			if task == null:
				# Late result after a timeout; this is expected, not an error.
				return
			task.complete(packet[2])

		Protocol.ERROR:
			if (
				packet.size() != 4
				or typeof(packet[1]) != TYPE_INT
				or typeof(packet[2]) != TYPE_INT
				or typeof(packet[3]) != TYPE_STRING
			):
				_report(Protocol.ErrorCode.PROTOCOL, "malformed ERROR packet from server")
				return

			var task = _pool.take(packet[1])
			if task == null:
				return
			_report(packet[2], packet[3])
			task.complete(null)

		_:
			_report(Protocol.ErrorCode.PROTOCOL, "unknown action %d from server" % action)


func _require_ready(what: String) -> bool:
	if _ready:
		return true
	_report(Protocol.ErrorCode.PROTOCOL, "received %s before handshake" % what)
	return false

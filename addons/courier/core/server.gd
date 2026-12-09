extends "res://addons/courier/core/peer.gd"

## RPC server. Create it with a transport and an optional ServerOptions, call
## [method start] once, and keep calling [method poll] from your loop.

const TaskPool = preload("res://addons/courier/core/task_pool.gd")
const ServerOptions = preload("res://addons/courier/core/server_options.gd")
const TransportServer = preload("res://addons/courier/transport/transport_server.gd")

## Emitted after a client completes the version handshake.
signal client_connected(id: int)
## Emitted when a handshaken client disconnects.
signal client_disconnected(id: int)


class ClientState extends RefCounted:
	var id := 0
	var ready := false
	var connected_at := 0
	var pending_incoming := 0
	var pool


var _transport: TransportServer
var _options: ServerOptions
var _clients: Dictionary[int, ClientState] = {}
var _running := false


func _init(transport: TransportServer, options: ServerOptions = null):
	assert(transport != null, "Courier.Server needs a transport")

	_transport = transport
	_options = options if options != null else ServerOptions.new()
	_max_packet_size = _options.max_packet_size


## Opens the transport and starts accepting clients. Returns an [enum Error];
## on failure the server stays stopped.
func start() -> Error:
	if _running:
		stop()

	_connect_transport()
	_clients.clear()
	var err := _transport.open(_options.host, _options.port, _options.max_clients)
	_running = err == OK
	if err != OK:
		_disconnect_transport()
	return err


## Closes the transport and fails every pending invoke.
func stop() -> void:
	_running = false
	_transport.close()
	_disconnect_transport()

	for id in _clients.keys():
		var state: ClientState = _clients[id]
		state.pool.fail_all(_report, Protocol.ErrorCode.DISCONNECTED, "server stopped")
	_clients.clear()


## Services the transport, handshake timeouts and invoke timeouts.
##
## At most [member ServerOptions.poll_budget_ms] milliseconds are spent on
## packet processing per call. Remaining packets are left for the next poll.
func poll(dt: float = 0.0) -> void:
	var deadline := _make_deadline(_options.poll_budget_ms)
	_poll_transport(_transport, dt, deadline)
	if _clients.is_empty():
		return

	var now := Time.get_ticks_msec()
	for id in _clients.keys():
		if deadline > 0 and Time.get_ticks_usec() >= deadline:
			return
		var state: ClientState = _clients[id]
		if not state.ready:
			if (
				_options.handshake_timeout_ms > 0
				and now - state.connected_at > _options.handshake_timeout_ms
			):
				_kick(id, "handshake timed out")
			continue

		if state.pool._next_deadline != 0 and now >= state.pool._next_deadline:
			state.pool.expire(now, _report)


## True between a successful [method start] and [method stop].
func is_running() -> bool:
	return _running


## Ids of clients that completed the handshake.
func clients() -> Array[int]:
	var out: Array[int] = []
	for id in _clients:
		if _clients[id].ready:
			out.push_back(id)
	return out


## One-way call. [param target] is an id, an Array of ids, or a Callable filter
## that receives an id and returns a bool.
func exec(target: Variant, fn_path: StringName, args: Array = []) -> void:
	var pair: Vector2i = _path_cache.get(fn_path, INVALID_PATH_PAIR)
	if pair == INVALID_PATH_PAIR:
		var ids := Protocol.split_path(fn_path)
		if ids.is_empty():
			_report(Protocol.ErrorCode.PROTOCOL, "invalid function path: %s" % fn_path)
			return
		pair = Vector2i(ids[0], ids[1])
		_path_cache[fn_path] = pair

	var buf := var_to_bytes([Protocol.EXEC, pair.x, pair.y, args])
	if buf.is_empty():
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return

	if typeof(target) == TYPE_INT:
		if _is_ready(target):
			_transport.send_to(target, buf)
		else:
			_report(Protocol.ErrorCode.DISCONNECTED, "client %d is not connected" % target)
		return

	_send_target(target, buf)


## Calls a function on one client and awaits its result. Returns null on error,
## timeout or disconnect.
func invoke(target: int, fn_path: StringName, args: Array = [], timeout_ms := 0) -> Variant:
	var state: ClientState = _clients.get(target)
	if state == null or not state.ready:
		_report(Protocol.ErrorCode.DISCONNECTED, "client %d is not connected" % target)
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

	var task = state.pool.acquire(fn_path, deadline)
	if task == null:
		_report(
			Protocol.ErrorCode.BUSY,
			"too many pending invokes for client %d (max %d)" % [
				target,
				_options.max_pending_outgoing,
			]
		)
		return null

	var buf := var_to_bytes([Protocol.INVOKE, pair.x, pair.y, args, task.id])
	if buf.is_empty():
		state.pool.release(task)
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return null

	_transport.send_to(target, buf)

	if task.completed:
		var early: Variant = task.result
		state.pool.release(task)
		return early

	var value: Variant = await task.done
	state.pool.release(task)
	return value


func _send_target(target: Variant, buf: PackedByteArray) -> void:
	match typeof(target):
		TYPE_INT:
			if _is_ready(target):
				_transport.send_to(target, buf)
			else:
				_report(Protocol.ErrorCode.DISCONNECTED, "client %d is not connected" % target)

		TYPE_ARRAY:
			for id in target:
				if typeof(id) == TYPE_INT and _is_ready(id):
					_transport.send_to(id, buf)

		TYPE_CALLABLE:
			for id in _clients:
				if _clients[id].ready and target.call(id):
					_transport.send_to(id, buf)

		_:
			_report(Protocol.ErrorCode.INVALID_ARGUMENTS, "invalid exec target: %s" % typeof(target))


func _is_ready(id: int) -> bool:
	var state: ClientState = _clients.get(id)
	return state != null and state.ready


func _send_raw(id: int, packet: Array) -> bool:
	var buf := var_to_bytes(packet)
	if buf.is_empty():
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return false
	_transport.send_to(id, buf)
	return true


func _send_to_peer(peer_id: int, packet: Array) -> bool:
	var state: ClientState = _clients.get(peer_id)
	if state == null or not state.ready:
		return false

	var buf := var_to_bytes(packet)
	if buf.is_empty():
		_report(Protocol.ErrorCode.INTERNAL, "failed to serialize packet")
		return false

	_transport.send_to(peer_id, buf)
	return true


func _kick(client_id: int, reason: String) -> void:
	_report(Protocol.ErrorCode.PROTOCOL, "client %d kicked: %s" % [client_id, reason])
	_transport.kick(client_id)
	_remove_client(client_id)


func _remove_client(client_id: int) -> void:
	var state: ClientState = _clients.get(client_id)
	if state == null:
		return

	_clients.erase(client_id)
	state.pool.fail_all(
		_report,
		Protocol.ErrorCode.DISCONNECTED,
		"client %d disconnected" % client_id
	)
	if state.ready:
		client_disconnected.emit(client_id)


func _connect_transport() -> void:
	if not _transport.client_connected.is_connected(_on_transport_client_connected):
		_transport.client_connected.connect(_on_transport_client_connected)
	if not _transport.client_disconnected.is_connected(_on_transport_client_disconnected):
		_transport.client_disconnected.connect(_on_transport_client_disconnected)
	if not _transport.error.is_connected(_on_transport_error):
		_transport.error.connect(_on_transport_error)
	if not _transport.packet_received.is_connected(_on_packet):
		_transport.packet_received.connect(_on_packet)


func _disconnect_transport() -> void:
	# Break the RefCounted cycle transport -> Callable(self) -> server.
	if _transport.client_connected.is_connected(_on_transport_client_connected):
		_transport.client_connected.disconnect(_on_transport_client_connected)
	if _transport.client_disconnected.is_connected(_on_transport_client_disconnected):
		_transport.client_disconnected.disconnect(_on_transport_client_disconnected)
	if _transport.error.is_connected(_on_transport_error):
		_transport.error.disconnect(_on_transport_error)
	if _transport.packet_received.is_connected(_on_packet):
		_transport.packet_received.disconnect(_on_packet)


func _on_transport_client_connected(client_id: int) -> void:
	var state := ClientState.new()
	state.id = client_id
	state.connected_at = Time.get_ticks_msec()
	state.pool = TaskPool.new()
	state.pool.max_active = _options.max_pending_outgoing
	_clients[client_id] = state


func _on_transport_client_disconnected(client_id: int) -> void:
	_remove_client(client_id)


func _on_transport_error() -> void:
	_report(Protocol.ErrorCode.INTERNAL, "transport error")


func _on_packet(client_id: int, packet_buf: PackedByteArray) -> void:
	var state: ClientState = _clients.get(client_id)
	if state == null:
		return

	var packet := _decode_packet(packet_buf)
	if packet.is_empty():
		_kick(client_id, "invalid packet")
		return

	if typeof(packet[0]) != TYPE_INT:
		_kick(client_id, "invalid packet action")
		return

	var action: int = packet[0]
	if action == Protocol.HELLO:
		_handle_hello(client_id, state, packet)
		return

	if not state.ready:
		_kick(client_id, "packet before handshake")
		return

	match action:
		Protocol.EXEC:
			if (
				packet.size() != 4
				or typeof(packet[1]) != TYPE_INT
				or typeof(packet[2]) != TYPE_INT
				or typeof(packet[3]) != TYPE_ARRAY
			):
				_kick(client_id, "malformed EXEC packet")
				return
			_dispatch_request(action, packet, client_id)

		Protocol.INVOKE:
			if (
				packet.size() != 5
				or typeof(packet[1]) != TYPE_INT
				or typeof(packet[2]) != TYPE_INT
				or typeof(packet[3]) != TYPE_ARRAY
				or typeof(packet[4]) != TYPE_INT
			):
				_kick(client_id, "malformed INVOKE packet")
				return

			if (
				_options.max_pending_incoming > 0
				and state.pending_incoming >= _options.max_pending_incoming
			):
				_send_error(
					client_id,
					packet[4],
					Protocol.ErrorCode.BUSY,
					"too many pending invokes on this client (max %d)" % _options.max_pending_incoming
				)
				return

			state.pending_incoming += 1
			_dispatch_request(action, packet, client_id, state)

		Protocol.RESULT:
			if packet.size() != 3 or typeof(packet[1]) != TYPE_INT:
				_kick(client_id, "malformed RESULT packet")
				return

			var task = state.pool.take(packet[1])
			if task == null:
				# Late result after a timeout; expected, not an error.
				return
			task.complete(packet[2])

		Protocol.ERROR:
			if (
				packet.size() != 4
				or typeof(packet[1]) != TYPE_INT
				or typeof(packet[2]) != TYPE_INT
				or typeof(packet[3]) != TYPE_STRING
			):
				_kick(client_id, "malformed ERROR packet")
				return

			var task = state.pool.take(packet[1])
			if task == null:
				return
			_report(packet[2], packet[3])
			task.complete(null)

		_:
			_kick(client_id, "unknown action %d" % action)


func _handle_hello(client_id: int, state: ClientState, packet: Array) -> void:
	if state.ready:
		return

	if packet.size() != 2 or typeof(packet[1]) != TYPE_INT:
		_kick(client_id, "malformed HELLO")
		return

	if packet[1] != Protocol.PROTOCOL_VERSION:
		_send_raw(client_id, [
			Protocol.REJECT,
			Protocol.PROTOCOL_VERSION,
			"protocol version mismatch (client=%s, server=%s)" % [
				packet[1],
				Protocol.PROTOCOL_VERSION,
			],
		])
		_kick(client_id, "protocol version mismatch")
		return

	state.ready = true
	_send_to_peer(client_id, [Protocol.HELLO_ACK, Protocol.PROTOCOL_VERSION])
	client_connected.emit(client_id)

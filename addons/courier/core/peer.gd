extends RefCounted

## Shared base for Client and Server: registration, packet decoding and request
## dispatch. It never touches the scene tree and never polls a transport.

const Protocol = preload("res://addons/courier/core/protocol.gd")
const Registry = preload("res://addons/courier/core/registry.gd")

## Emitted for every local/protocol/remote error.
signal error(code: int, message: String)

const INVALID_PATH_PAIR := Vector2i(-1, -1)

var _registry := Registry.new()
var _sender_id := -1
var _max_packet_size := Protocol.MAX_PACKET_SIZE
var _path_cache: Dictionary[StringName, Vector2i] = {}


## Registers every callable in [param remote_funcs] under [param ns_name].
## A plain array literal is accepted: [code]register(&"player", [player.jump])[/code].
func register(ns_name: StringName, remote_funcs: Array) -> void:
	for message in _registry.register(ns_name, remote_funcs):
		_report(Protocol.ErrorCode.PROTOCOL, message)


## Registers a single callable under the exact path "ns_name.method". Use this
## for anonymous lambdas: [code]register_path(&"math.add", func(a, b): return a + b)[/code].
func register_path(fn_path: StringName, fn: Callable) -> void:
	var message := _registry.register_path(fn_path, fn)
	if message != "":
		_report(Protocol.ErrorCode.PROTOCOL, message)


func unregister(ns_name: StringName, remote_funcs: Array) -> void:
	_registry.unregister(ns_name, remote_funcs)


func unregister_path(fn_path: StringName) -> void:
	_registry.unregister_path(fn_path)


## Id of the client whose packet is currently being handled on a server.
##
## Valid only during the synchronous part of a handler. If the handler awaits,
## another packet may overwrite this value; capture it in a local variable on the
## first line of the handler.
func sender_id() -> int:
	return _sender_id


## Splits a path once per distinct StringName and caches the result. RPC calls
## usually hit the same small set of paths every frame. Hot call sites inline
## this lookup; this method remains for cold paths and benchmarks.
func _path_pair(fn_path: StringName) -> Vector2i:
	var pair: Vector2i = _path_cache.get(fn_path, INVALID_PATH_PAIR)
	if pair != INVALID_PATH_PAIR:
		return pair

	var ids := Protocol.split_path(fn_path)
	if ids.is_empty():
		return INVALID_PATH_PAIR

	pair = Vector2i(ids[0], ids[1])
	_path_cache[fn_path] = pair
	return pair


func _make_deadline(budget_ms: float) -> int:
	if budget_ms > 0.0:
		return Time.get_ticks_usec() + int(budget_ms * 1000.0)
	return 0


## Drains transport.poll_once() until it has no work or the deadline is reached.
## This is the only place where the poll budget is enforced. The transport is
## flushed once afterwards, so queued sends leave in the same poll/tick.
func _poll_transport(transport, dt: float, deadline_us: int) -> void:
	var steps := 0
	while steps < Protocol.MAX_POLL_STEPS:
		if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
			break
		if not transport.poll_once(dt):
			break
		steps += 1
	transport.flush()


## [param request_owner] is optional. When set, it must expose
## [code]pending_incoming[/code]; the counter is decremented when an INVOKE
## finishes (success or validation error). This avoids allocating a Callable per
## incoming call.
func _dispatch_request(
	action: int,
	packet: Array,
	peer_id: int,
	request_owner = null
) -> void:
	var ns_id: int = packet[1]
	var fn_id: int = packet[2]
	var args: Array = packet[3]
	var task_id: int = packet[4] if action == Protocol.INVOKE else -1
	# Inline the hot lookup: (ns_id, fn_id) packed into one 64-bit key.
	var info = _registry.functions.get((ns_id << 32) | (fn_id & 0xFFFFFFFF))

	if info == null:
		var message := "unknown function (ns=%d fn=%d)" % [ns_id, fn_id]
		if action == Protocol.INVOKE:
			_send_error(peer_id, task_id, Protocol.ErrorCode.UNKNOWN_FUNCTION, message)
			if request_owner != null:
				request_owner.pending_incoming -= 1
		else:
			_report(Protocol.ErrorCode.UNKNOWN_FUNCTION, message)
		return

	var args_valid := false
	if info.simple:
		# Inlined fast path: fully typed, no untyped parameters, no float
		# promotion. This is the common case for game RPCs.
		var count := args.size()
		if count >= info.min_args and (info.max_args < 0 or count <= info.max_args):
			args_valid = true
			var types: Array = info.args_ty
			for i in count:
				if typeof(args[i]) != types[i]:
					args_valid = false
					break
	elif not info.has_untyped:
		# Typed parameters, but at least one float (int -> float promotion) or a
		# vararg with fully typed fixed arguments.
		var count := args.size()
		if count >= info.min_args and (info.max_args < 0 or count <= info.max_args):
			args_valid = true
			var types: Array = info.args_ty
			var checked := mini(count, types.size())
			for i in checked:
				var expected: int = types[i]
				var actual := typeof(args[i])
				if actual == expected:
					continue
				if expected == TYPE_FLOAT and actual == TYPE_INT:
					continue
				args_valid = false
				break
	else:
		args_valid = _registry.validate(info, args)

	if not args_valid:
		var message := "invalid arguments for %s (got %d)" % [info.path, args.size()]
		if action == Protocol.INVOKE:
			_send_error(peer_id, task_id, Protocol.ErrorCode.INVALID_ARGUMENTS, message)
			if request_owner != null:
				request_owner.pending_incoming -= 1
		else:
			_report(Protocol.ErrorCode.INVALID_ARGUMENTS, message)
		return

	var previous_sender := _sender_id
	_sender_id = peer_id

	if action == Protocol.EXEC:
		info.callable.callv(args)
		_sender_id = previous_sender
		return

	var value: Variant = await info.callable.callv(args)
	_sender_id = previous_sender
	if not _send_to_peer(peer_id, [Protocol.RESULT, task_id, value]):
		_send_error(
			peer_id,
			task_id,
			Protocol.ErrorCode.INTERNAL,
			"failed to serialize result for %s" % info.path
		)
	if request_owner != null:
		request_owner.pending_incoming -= 1


func _send_error(peer_id: int, task_id: int, code: int, message: String) -> void:
	_send_to_peer(peer_id, [Protocol.ERROR, task_id, code, message])


func _decode_packet(packet_buf: PackedByteArray) -> Array:
	if packet_buf.size() > _max_packet_size:
		return []

	# Cheap header check before calling bytes_to_var(): Godot logs an engine
	# error for arbitrary garbage, and clients may send anything.
	# A Variant Array starts with 28,0,0,0 followed by its element count.
	if packet_buf.size() < 8:
		return []
	if packet_buf[0] != TYPE_ARRAY or packet_buf[1] != 0 or packet_buf[2] != 0 or packet_buf[3] != 0:
		return []

	var decoded: Variant = bytes_to_var(packet_buf)
	if typeof(decoded) != TYPE_ARRAY:
		return []
	return decoded as Array


func _report(code: int, message: String) -> void:
	error.emit(code, message)


## Returns false when the packet could not be serialized or the peer is gone.
func _send_to_peer(_peer_id: int, _packet: Array) -> bool:
	return false

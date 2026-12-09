extends SceneTree

## Courier hot-path benchmark.
##
##   just bench
##
## Compares Courier's current hot path with the original gist prototype on the
## same machine. The legacy fixture is extracted from the root commit by the
## justfile into bench/legacy_rpc_tmp.gd (ignored by Git).

const Protocol = preload("res://addons/courier/core/protocol.gd")
const Registry = preload("res://addons/courier/core/registry.gd")
const TaskPool = preload("res://addons/courier/core/task_pool.gd")
const TcpFraming = preload("res://addons/courier/transport/tcp_framing.gd")
const NativeRpc = preload("res://bench/native_rpc.gd")

const LEGACY_PATH := "res://bench/legacy_rpc_tmp.gd"
const SEQUENTIAL_INVOKES := 100
const PARALLEL_INVOKES := 256
const POLL_BUDGET_MS := 2.0

var pumps: Array[Callable] = []
var log_file: FileAccess
var sink := 0
var failures := 0
var port_counter := 19300
var _poll_max_us := 0
var _poll_total_us := 0
var _poll_count := 0

var _bench_server
var _flat: Dictionary = {}
var _two: Dictionary = {}
var _ns_funcs: Dictionary = {}
var _flat_key := 0
var _lookup_key := 0
var _two_ns := 0
var _two_fn := 0
var _lookup_registry := Registry.new()
var _lookup_ns := 0
var _lookup_fn := 0
var _validate_registry := Registry.new()
var _validate_info
var _validate_simple_registry := Registry.new()
var _validate_simple_info
var _two_lookup := TwoLookup.new()
var _flat_lookup := FlatLookup.new()
var _flat_static_lookup := FlatStaticLookup.new()
var _send_server
var _send_packet
var _shape_packet
var _path := &"bench.bench_echo_int"
var _path_ids := []
var _path_array_cache: Dictionary[StringName, Array] = {}
var _path_vector_cache: Dictionary[StringName, Vector2i] = {}
var _path_packed_cache: Dictionary[StringName, int] = {}
var _path_hash_cache: Dictionary[int, Array] = {}
var _path_untyped_cache := {}


class TwoLookup:
	var data := {}

	func lookup(ns_id: int, fn_id: int):
		var ns = data.get(ns_id)
		if ns == null:
			return null
		return ns.get(fn_id)


class FlatLookup:
	var data := {}

	func lookup(ns_id: int, fn_id: int):
		return data.get((ns_id << 32) | (fn_id & 0xFFFFFFFF))


class FlatStaticLookup:
	var data := {}

	func lookup(ns_id: int, fn_id: int):
		return data.get(_key(ns_id, fn_id))

	static func _key(ns_id: int, fn_id: int) -> int:
		return (ns_id << 32) | (fn_id & 0xFFFFFFFF)


class BenchState:
	var pending_incoming := 0


func _initialize() -> void:
	log_file = FileAccess.open("res://bench/last_run.log", FileAccess.WRITE)
	_run.call_deferred()


func _process(_delta: float) -> bool:
	for pump in pumps:
		pump.call()
	return false


func _run() -> void:
	tlog("Courier benchmark - %s" % Engine.get_version_info().string)
	tlog("")

	_setup_micro()
	_bench_path()
	_bench_lookup()
	_bench_shape()
	_bench_validate()
	_bench_tasks()
	_bench_invoke_callback()
	_bench_server_send()
	_bench_async_call()
	_bench_expiry()
	_bench_serialization()
	_bench_tcp_framing()

	tlog("")
	await _bench_new(
		"ENet",
		Courier.EnetTransportServer.new(),
		Courier.EnetTransportClient.new(),
		POLL_BUDGET_MS
	)
	await _bench_new(
		"ENet",
		Courier.EnetTransportServer.new(),
		Courier.EnetTransportClient.new(),
		0.0
	)
	await _bench_new(
		"WebSocket",
		Courier.WebSocketTransportServer.new(),
		Courier.WebSocketTransportClient.new(),
		POLL_BUDGET_MS
	)
	await _bench_new(
		"TCP",
		Courier.TcpTransportServer.new(),
		Courier.TcpTransportClient.new(),
		POLL_BUDGET_MS
	)
	await _bench_new(
		"TCP",
		Courier.TcpTransportServer.new(),
		Courier.TcpTransportClient.new(),
		0.0
	)

	var crypto := Crypto.new()
	var key := crypto.generate_rsa(2048)
	var certificate := crypto.generate_self_signed_certificate(key, "CN=localhost")
	await _bench_new(
		"TCP+TLS",
		Courier.TcpTransportServer.new(true, certificate, key),
		Courier.TcpTransportClient.new(true, TLSOptions.client_unsafe()),
		POLL_BUDGET_MS
	)
	await _bench_new(
		"TCP+TLS",
		Courier.TcpTransportServer.new(true, certificate, key),
		Courier.TcpTransportClient.new(true, TLSOptions.client_unsafe()),
		0.0
	)
	await _bench_native_rpc()
	await _bench_enet_legacy()

	tlog("")
	if failures == 0:
		tlog("RESULT: PASS")
	else:
		tlog("RESULT: FAIL (%d)" % failures)

	await process_frame
	quit(0 if failures == 0 else 1)


# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------


func tlog(message: String) -> void:
	print("[bench] ", message)
	if log_file != null:
		log_file.store_line(message)
		log_file.flush()


func fail(message: String) -> void:
	failures += 1
	tlog("FAIL: " + message)


func measure(label: String, iterations: int, fn: Callable) -> void:
	var started := Time.get_ticks_usec()
	var result = fn.call(iterations)
	var elapsed := Time.get_ticks_usec() - started
	sink ^= int(result)
	var ns_per_op := float(elapsed) * 1000.0 / float(iterations)
	tlog("%-32s %8d ops %9.2f ms %8.2f ns/op" % [
		label,
		iterations,
		float(elapsed) / 1000.0,
		ns_per_op,
	])


func pump(callable: Callable) -> void:
	pumps.push_back(callable)


func wait_until(predicate: Callable, timeout_ms := 5000) -> bool:
	var started := Time.get_ticks_msec()
	while not predicate.call():
		if Time.get_ticks_msec() - started > timeout_ms:
			return false
		await process_frame
	return true


func wait_frames(count: int) -> void:
	for i in count:
		await process_frame


func next_port() -> int:
	port_counter += 1
	return port_counter


func reset_poll_stats() -> void:
	_poll_max_us = 0
	_poll_total_us = 0
	_poll_count = 0


func timed_poll(peer) -> void:
	var started := Time.get_ticks_usec()
	peer.poll(0.0)
	var elapsed := Time.get_ticks_usec() - started
	_poll_max_us = maxi(_poll_max_us, elapsed)
	_poll_total_us += elapsed
	_poll_count += 1


## Drives a peer that only drains one event per poll() the way Courier does:
## keep polling until no packet was handled or the budget is spent.
## [param work] is a counter incremented by the transport's packet_received.
func timed_budget_poll(peer, work: Array, budget_ms: float) -> void:
	var started := Time.get_ticks_usec()
	var limit_us := int(budget_ms * 1000.0)
	while true:
		var before: int = work[0]
		peer.poll(0.0)
		if work[0] == before:
			break
		if limit_us > 0 and Time.get_ticks_usec() - started >= limit_us:
			break
	var elapsed := Time.get_ticks_usec() - started
	_poll_max_us = maxi(_poll_max_us, elapsed)
	_poll_total_us += elapsed
	_poll_count += 1


## Native multiplayer has no budget, so each poll is timed as-is.
func timed_native_poll(api) -> void:
	var started := Time.get_ticks_usec()
	api.poll()
	var elapsed := Time.get_ticks_usec() - started
	_poll_max_us = maxi(_poll_max_us, elapsed)
	_poll_total_us += elapsed
	_poll_count += 1


func log_poll_stats(label: String, budget_ms: float) -> void:
	var avg := 0.0
	if _poll_count > 0:
		avg = float(_poll_total_us) / float(_poll_count)
	var budget := "off" if budget_ms <= 0.0 else "%.1f ms" % budget_ms
	tlog("%s poll: avg %.1f us, max %.1f us, n=%d (budget %s)" % [
		label,
		avg,
		float(_poll_max_us),
		_poll_count,
		budget,
	])


func bench_echo_int(value: int) -> int:
	return value


func bench_echo(a: int, b: String, c: float) -> String:
	return "%s:%s:%s" % [a, b, c]


func bench_simple(a: int, b: String, c: int) -> String:
	return "%s:%s:%s" % [a, b, c]


# ---------------------------------------------------------------------------
# Micro benchmarks
# ---------------------------------------------------------------------------


func _setup_micro() -> void:
	_bench_server = Courier.Server.new(Courier.EnetTransportServer.new())
	_bench_server._path_pair(_path)

	_path_ids = Protocol.split_path(_path)
	_path_array_cache[_path] = _path_ids
	_path_vector_cache[_path] = Vector2i(_path_ids[0], _path_ids[1])
	_path_packed_cache[_path] = (_path_ids[0] << 32) | (_path_ids[1] & 0xFFFFFFFF)
	_path_hash_cache[_path.hash()] = _path_ids
	_path_untyped_cache[_path] = _path_ids

	# 1000 functions over 10 namespaces, to make dictionary lookups realistic.
	for i in 1000:
		var path := "ns%d.fn%d" % [i % 10, i]
		var ids := Protocol.split_path(path)
		_flat[path.hash()] = i
		if not _two.has(ids[0]):
			_two[ids[0]] = {}
			_two_lookup.data[ids[0]] = {}
			_ns_funcs[ids[0]] = {}
		_two[ids[0]][ids[1]] = i
		_two_lookup.data[ids[0]][ids[1]] = i
		_ns_funcs[ids[0]][ids[1]] = i
		var key := (ids[0] << 32) | (ids[1] & 0xFFFFFFFF)
		_flat_lookup.data[key] = i
		_flat_static_lookup.data[key] = i
		_lookup_registry.register_path(path, func(): return 0)

	var hot := Protocol.split_path(&"ns0.fn0")
	_two_ns = hot[0]
	_two_fn = hot[1]
	_flat_key = (&"ns0.fn0").hash()
	_lookup_ns = hot[0]
	_lookup_fn = hot[1]
	_lookup_key = (_lookup_ns << 32) | (_lookup_fn & 0xFFFFFFFF)

	_validate_registry.register(&"bench", [bench_echo])
	_validate_info = _validate_registry.lookup(
		Protocol.namespace_id(&"bench"),
		Protocol.function_id(&"bench_echo")
	)

	_validate_simple_registry.register(&"bench", [bench_simple])
	_validate_simple_info = _validate_simple_registry.lookup(
		Protocol.namespace_id(&"bench"),
		Protocol.function_id(&"bench_simple")
	)

	_send_server = Courier.Server.new(Courier.TransportServer.new())
	_send_server._on_transport_client_connected(1)
	_send_server._clients[1].ready = true
	_send_packet = [Protocol.RESULT, 1, 42]
	_shape_packet = [Protocol.INVOKE, 123, 456, [1, "x"], 789]


func mb_path_old(n: int) -> int:
	var path := &"bench.bench_echo_int"
	var acc := 0
	for i in n:
		acc ^= path.hash()
	return acc


func mb_path_split(n: int) -> int:
	var path := &"bench.bench_echo_int"
	var acc := 0
	for i in n:
		var ids := Protocol.split_path(path)
		acc ^= ids[0] ^ ids[1]
	return acc


func mb_path_cached(n: int) -> int:
	var path := &"bench.bench_echo_int"
	var acc := 0
	for i in n:
		var pair = _bench_server._path_pair(path)
		acc ^= pair.x ^ pair.y
	return acc


func mb_path_inline_array(n: int) -> int:
	var cache := _path_array_cache
	var acc := 0
	for i in n:
		var ids = cache.get(_path)
		if ids == null:
			ids = Protocol.split_path(_path)
			cache[_path] = ids
		acc ^= ids[0] ^ ids[1]
	return acc


func mb_path_inline_vector(n: int) -> int:
	var cache := _path_vector_cache
	var acc := 0
	for i in n:
		var pair: Vector2i = cache.get(_path)
		acc ^= pair.x ^ pair.y
	return acc


func mb_path_inline_vector_sentinel(n: int) -> int:
	var cache := _path_vector_cache
	var invalid := Vector2i(-1, -1)
	var acc := 0
	for i in n:
		var pair: Vector2i = cache.get(_path, invalid)
		if pair == invalid:
			var ids := Protocol.split_path(_path)
			pair = Vector2i(ids[0], ids[1])
			cache[_path] = pair
		acc ^= pair.x ^ pair.y
	return acc


func mb_path_inline_packed(n: int) -> int:
	var cache := _path_packed_cache
	var acc := 0
	for i in n:
		var packed: int = cache.get(_path)
		acc ^= (packed >> 32) ^ (packed & 0xFFFFFFFF)
	return acc


func mb_path_hash_array(n: int) -> int:
	var cache := _path_hash_cache
	var acc := 0
	for i in n:
		var ids = cache.get(_path.hash())
		acc ^= ids[0] ^ ids[1]
	return acc


func mb_path_untyped_array(n: int) -> int:
	var cache := _path_untyped_cache
	var acc := 0
	for i in n:
		var ids = cache.get(_path)
		acc ^= ids[0] ^ ids[1]
	return acc


func _bench_path() -> void:
	tlog("-- path -> ids (per outgoing call)")
	measure("legacy: one String.hash()", 500000, mb_path_old)
	measure("v1 before cache: split + 2 hash", 500000, mb_path_split)
	measure("v1 cached: method + Vector2i", 500000, mb_path_cached)
	measure("inline: typed Array", 500000, mb_path_inline_array)
	measure("inline: Vector2i", 500000, mb_path_inline_vector)
	measure("inline: Vector2i + sentinel", 500000, mb_path_inline_vector_sentinel)
	measure("inline: packed int", 500000, mb_path_inline_packed)
	measure("inline: int hash key + Array", 500000, mb_path_hash_array)
	measure("inline: untyped dict + Array", 500000, mb_path_untyped_array)


func mb_lookup_flat(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_flat.get(_flat_key))
	return acc


func mb_lookup_two(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_two[_two_ns][_two_fn])
	return acc


func mb_lookup_registry(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_lookup_registry.lookup(_lookup_ns, _lookup_fn) != null)
	return acc


func mb_lookup_direct_table(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(
			_lookup_registry.functions.get((_lookup_ns << 32) | (_lookup_fn & 0xFFFFFFFF)) != null
		)
	return acc


func mb_lookup_two_dispatch(n: int) -> int:
	var acc := 0
	for i in n:
		var ns = _lookup_registry._namespaces.get(_lookup_ns)
		var info = null
		if ns != null:
			info = ns["funcs"].get(_lookup_fn)
		acc ^= int(info != null)
	return acc


func mb_lookup_direct_precomputed(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_lookup_registry.functions.get(_lookup_key) != null)
	return acc


func mb_lookup_ns_funcs(n: int) -> int:
	var acc := 0
	for i in n:
		var funcs = _ns_funcs.get(_lookup_ns)
		var info = null
		if funcs != null:
			info = funcs.get(_lookup_fn)
		acc ^= int(info != null)
	return acc


func mb_lookup_two_method(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_two_lookup.lookup(_lookup_ns, _lookup_fn) != null)
	return acc


func mb_lookup_flat_method(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_flat_lookup.lookup(_lookup_ns, _lookup_fn) != null)
	return acc


func mb_lookup_flat_static(n: int) -> int:
	var acc := 0
	for i in n:
		acc ^= int(_flat_static_lookup.lookup(_lookup_ns, _lookup_fn) != null)
	return acc


func _bench_lookup() -> void:
	tlog("-- registry lookup (per incoming/outgoing dispatch)")
	measure("legacy: direct flat Dictionary", 500000, mb_lookup_flat)
	measure("legacy shape: method, two-level", 500000, mb_lookup_two_method)
	measure("v1 shape: method, flat inline key", 500000, mb_lookup_flat_method)
	measure("v1 shape: method, flat static key", 500000, mb_lookup_flat_static)
	measure("v1 actual Registry.lookup", 500000, mb_lookup_registry)
	measure("v1 hot dispatch (direct table)", 500000, mb_lookup_direct_table)
	measure("v1 flat, precomputed key", 500000, mb_lookup_direct_precomputed)
	measure("v1 ns -> funcs direct map", 500000, mb_lookup_ns_funcs)
	measure("v1 two-level dispatch (inline)", 500000, mb_lookup_two_dispatch)
	measure("direct two-level (reference)", 500000, mb_lookup_two)


func mb_shape_helpers(n: int) -> int:
	var packet: Array = _shape_packet
	var acc := 0
	for i in n:
		if (
			packet.size() != 5
			or not Protocol.is_int(packet[1])
			or not Protocol.is_int(packet[2])
			or not Protocol.is_array(packet[3])
			or not Protocol.is_int(packet[4])
		):
			continue
		acc += 1
	return acc


func mb_shape_inline(n: int) -> int:
	var packet: Array = _shape_packet
	var acc := 0
	for i in n:
		if (
			packet.size() != 5
			or typeof(packet[1]) != TYPE_INT
			or typeof(packet[2]) != TYPE_INT
			or typeof(packet[3]) != TYPE_ARRAY
			or typeof(packet[4]) != TYPE_INT
		):
			continue
		acc += 1
	return acc


func _bench_shape() -> void:
	tlog("-- packet shape check (INVOKE)")
	measure("helpers: Protocol.is_*", 300000, mb_shape_helpers)
	measure("inline: typeof == TYPE_*", 300000, mb_shape_inline)


func mb_validate_old(n: int) -> int:
	var types := [TYPE_INT, TYPE_STRING, TYPE_FLOAT]
	var args := [1, "x", 2.5]
	var acc := 0
	for i in n:
		var ok := args.size() == types.size()
		if ok:
			for j in args.size():
				if typeof(args[j]) != types[j]:
					ok = false
					break
		acc += 1 if ok else 0
	return acc


func mb_validate_new(n: int) -> int:
	var args := [1, "x", 2.5]
	var acc := 0
	for i in n:
		acc += 1 if _validate_registry.validate(_validate_info, args) else 0
	return acc


func mb_validate_simple(n: int) -> int:
	var args := [1, "x", 2]
	var acc := 0
	for i in n:
		acc += 1 if _validate_simple_registry.validate(_validate_simple_info, args) else 0
	return acc


func mb_validate_inline_simple(n: int) -> int:
	var info = _validate_simple_info
	var args := [1, "x", 2]
	var acc := 0
	for i in n:
		var count := args.size()
		var valid: bool = count >= info.min_args and (info.max_args < 0 or count <= info.max_args)
		if valid:
			var types = info.args_ty
			for j in count:
				if typeof(args[j]) != types[j]:
					valid = false
					break
		acc += 1 if valid else 0
	return acc


func mb_validate_inline_float(n: int) -> int:
	var info = _validate_info
	var args := [1, "x", 2.5]
	var acc := 0
	for i in n:
		var count := args.size()
		var valid: bool = count >= info.min_args and (info.max_args < 0 or count <= info.max_args)
		if valid:
			var types: Array = info.args_ty
			var checked := mini(count, types.size())
			for j in checked:
				var expected: int = types[j]
				var actual := typeof(args[j])
				if actual == expected:
					continue
				if expected == TYPE_FLOAT and actual == TYPE_INT:
					continue
				valid = false
				break
		acc += 1 if valid else 0
	return acc


func _bench_validate() -> void:
	tlog("-- argument validation (3 typed args)")
	measure("legacy: exact type loop", 200000, mb_validate_old)
	measure("v1 general: float branch", 200000, mb_validate_new)
	measure("v1 inline float (target)", 200000, mb_validate_inline_float)
	measure("v1 simple: Registry.validate", 200000, mb_validate_simple)
	measure("v1 inline simple (target)", 200000, mb_validate_inline_simple)


func mb_task_old(n: int) -> int:
	var slots: Array = []
	slots.resize(1024)
	for i in 768:
		slots[i] = i

	var release_slot := 768
	for i in n:
		var index := slots.find(null)
		if index < 0:
			return -1
		slots[index] = i
		slots[release_slot] = null
		release_slot += 1
		if release_slot >= 1024:
			release_slot = 768
	return release_slot


func mb_task_new(n: int) -> int:
	var pool := TaskPool.new()
	var tasks: Array = []
	for i in 768:
		tasks.append(pool.acquire("bench"))

	var index := 0
	for i in n:
		pool.release(tasks[index])
		tasks[index] = pool.acquire("bench")
		index += 1
		if index >= 768:
			index = 0
	return pool.size()


func mb_task_release_has(n: int) -> int:
	var pool := TaskPool.new()
	var tasks: Array = []
	for i in 768:
		tasks.append(pool.acquire("bench"))
	for task in tasks:
		pool.release(task)

	# Emulates the previous release: _free.has(task) scans the whole free list.
	for i in n:
		var task = pool.acquire("bench")
		pool._active.erase(task.id)
		if not pool._free.has(task):
			pool._free.push_back(task)
	return pool.size()


func mb_task_release_flag(n: int) -> int:
	var pool := TaskPool.new()
	var tasks: Array = []
	for i in 768:
		tasks.append(pool.acquire("bench"))
	for task in tasks:
		pool.release(task)

	for i in n:
		var task = pool.acquire("bench")
		pool.release(task)
	return pool.size()


func mb_task_path_string(n: int) -> int:
	var path := &"bench.bench_echo_int"
	var acc := 0
	for i in n:
		var text := String(path)
		acc += text.length()
	return acc


func mb_task_path_stringname(n: int) -> int:
	var path := &"bench.bench_echo_int"
	var acc := 0
	for i in n:
		var text: StringName = path
		acc += text.length()
	return acc


func _bench_tasks() -> void:
	tlog("-- task acquire/release with 768 active")
	measure("legacy: Array.find(null)", 20000, mb_task_old)
	measure("v1: dict + free list", 200000, mb_task_new)
	tlog("-- release with a full free list (768 tasks)")
	measure("before: free.has(task) scan", 2000, mb_task_release_has)
	measure("after: pooled flag", 20000, mb_task_release_flag)
	tlog("-- task path storage (per invoke)")
	measure("before: String(fn_path)", 500000, mb_task_path_string)
	measure("after: StringName direct", 500000, mb_task_path_stringname)


func _bench_finish(callback: Callable) -> void:
	if callback.is_valid():
		callback.call()


func mb_invoke_lambda_finish(n: int) -> int:
	var state := BenchState.new()
	var acc := 0
	for i in n:
		var callback := func() -> void:
			state.pending_incoming -= 1
		_bench_finish(callback)
		acc += 1
	return acc


func mb_invoke_stored_finish(n: int) -> int:
	var state := BenchState.new()
	var callback := func() -> void:
		state.pending_incoming -= 1
	var acc := 0
	for i in n:
		_bench_finish(callback)
		acc += 1
	return acc


func mb_invoke_direct(n: int) -> int:
	var state := BenchState.new()
	var owner = state
	for i in n:
		if owner != null:
			owner.pending_incoming -= 1
	return n


func _bench_invoke_callback() -> void:
	tlog("-- incoming INVOKE completion")
	measure("before: lambda + _finish()", 200000, mb_invoke_lambda_finish)
	measure("alternative: stored Callable", 200000, mb_invoke_stored_finish)
	measure("after: direct field + null check", 200000, mb_invoke_direct)


func _send_to_peer_legacy(peer_id: int, packet: Array) -> bool:
	if not _send_server._is_ready(peer_id):
		return false
	return _send_server._send_raw(peer_id, packet)


func mb_server_send_legacy(n: int) -> int:
	var acc := 0
	for i in n:
		acc += 1 if _send_to_peer_legacy(1, _send_packet) else 0
	return acc


func mb_server_send(n: int) -> int:
	var acc := 0
	for i in n:
		acc += 1 if _send_server._send_to_peer(1, _send_packet) else 0
	return acc


func _bench_server_send() -> void:
	tlog("-- server response send path")
	measure("before: _is_ready + _send_raw", 200000, mb_server_send_legacy)
	measure("after: inlined _send_to_peer", 200000, mb_server_send)


func bench_sync_noop() -> void:
	sink += 1


func bench_async_noop() -> void:
	if false:
		await process_frame
	sink += 1


func mb_call_sync(n: int) -> int:
	for i in n:
		bench_sync_noop()
	return sink


func mb_call_async(n: int) -> int:
	for i in n:
		bench_async_noop()
	return sink


func _bench_async_call() -> void:
	tlog("-- sync vs async call (EXEC path)")
	measure("sync function", 500000, mb_call_sync)
	measure("async function, no await taken", 500000, mb_call_async)


func mb_expire_scan(n: int) -> int:
	var pool := TaskPool.new()
	for i in 512:
		pool.acquire("bench")

	var now := Time.get_ticks_msec()
	var acc := 0
	for i in n:
		for task in pool._active.values():
			if task.deadline > 0 and now >= task.deadline:
				acc += 1
	return acc


func mb_expire_new(n: int) -> int:
	var pool := TaskPool.new()
	for i in 512:
		pool.acquire("bench")

	var now := Time.get_ticks_msec()
	var noop := func(_code, _message): pass
	for i in n:
		pool.expire(now, noop)
	return pool.size()


func mb_expire_inline(n: int) -> int:
	var pool := TaskPool.new()
	for i in 512:
		pool.acquire(&"bench")

	var now := Time.get_ticks_msec()
	var noop := func(_code, _message): pass
	var acc := 0
	for i in n:
		if pool._next_deadline != 0 and now >= pool._next_deadline:
			pool.expire(now, noop)
		acc += 1
	return acc


func _bench_expiry() -> void:
	tlog("-- poll() expiry check with 512 pending tasks and no deadlines")
	measure("v1 before skip: scan active", 5000, mb_expire_scan)
	measure("v1: next_deadline skip (method)", 1000000, mb_expire_new)
	measure("v1: next_deadline check (inline)", 1000000, mb_expire_inline)


func mb_serialize_old(n: int) -> int:
	var packet := [0, (&"bench.bench_echo_int").hash(), [1, "x", 2.5]]
	var acc := 0
	for i in n:
		acc += var_to_bytes(packet).size()
	return acc


func mb_serialize_new(n: int) -> int:
	var ids := Protocol.split_path(&"bench.bench_echo_int")
	var packet := [0, ids[0], ids[1], [1, "x", 2.5]]
	var acc := 0
	for i in n:
		acc += var_to_bytes(packet).size()
	return acc


func mb_tcp_encode_small(n: int) -> int:
	var packet := PackedByteArray()
	packet.resize(64)
	var acc := 0
	for i in n:
		acc += TcpFraming.encode(packet).size()
	return acc


func mb_tcp_parse_small(n: int) -> int:
	var packet := PackedByteArray()
	packet.resize(64)
	var framed := TcpFraming.encode(packet)
	var framing := TcpFraming.new()
	var acc := 0
	for i in n:
		framing.clear()
		framing.feed(framed)
		acc += framing.next_frame().size()
	return acc


func mb_tcp_encode_large(n: int) -> int:
	var packet := PackedByteArray()
	packet.resize(60000)
	var acc := 0
	for i in n:
		acc += TcpFraming.encode(packet).size()
	return acc


func mb_tcp_parse_large(n: int) -> int:
	var packet := PackedByteArray()
	packet.resize(60000)
	var framed := TcpFraming.encode(packet)
	var framing := TcpFraming.new()
	var acc := 0
	for i in n:
		framing.clear()
		framing.feed(framed)
		acc += framing.next_frame().size()
	return acc


func _bench_tcp_framing() -> void:
	tlog("-- TCP framing (encode + reassemble)")
	measure("tcp: encode 64 B", 500000, mb_tcp_encode_small)
	measure("tcp: parse 64 B", 500000, mb_tcp_parse_small)
	measure("tcp: encode 60 KB", 20000, mb_tcp_encode_large)
	measure("tcp: parse 60 KB", 20000, mb_tcp_parse_large)


func _bench_serialization() -> void:
	var ids := Protocol.split_path(&"bench.bench_echo_int")
	var old_packet := [0, (&"bench.bench_echo_int").hash(), [1, "x", 2.5]]
	var new_packet := [0, ids[0], ids[1], [1, "x", 2.5]]
	var old_size := var_to_bytes(old_packet).size()
	var new_size := var_to_bytes(new_packet).size()
	tlog("-- packet serialization (EXEC, 3 args)")
	tlog("payload size: legacy %d bytes, v1 %d bytes (+%d)" % [
		old_size,
		new_size,
		new_size - old_size,
	])
	measure("legacy: var_to_bytes", 100000, mb_serialize_old)
	measure("v1: var_to_bytes", 100000, mb_serialize_new)


# ---------------------------------------------------------------------------
# End-to-end ENet
# ---------------------------------------------------------------------------


func _bench_new(
	label: String,
	server_transport,
	client_transport,
	budget_ms := POLL_BUDGET_MS
) -> void:
	var budget_label := "off" if budget_ms <= 0.0 else "%.1f ms" % budget_ms
	tlog("-- %s loopback, Courier v1 (budget %s)" % [label, budget_label])

	var port := next_port()
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2
	server_options.max_pending_incoming = 1024
	server_options.poll_budget_ms = budget_ms

	var server := Courier.Server.new(server_transport, server_options)
	server.register(&"bench", [bench_echo_int])
	server.error.connect(func(code, message): fail("new server: %s %s" % [code, message]))
	if server.start() != OK:
		fail("new server failed to start")
		return

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	client_options.max_pending_invokes = 1024
	client_options.poll_budget_ms = budget_ms
	var client := Courier.Client.new(client_transport, client_options)
	client.error.connect(func(code, message): fail("new client: %s %s" % [code, message]))

	pump(timed_poll.bind(server))
	pump(timed_poll.bind(client))

	var connected := [false]
	client.connected.connect(func(): connected[0] = true)
	client.start()

	var ready := await wait_until(func(): return connected[0], 5000)
	if not ready:
		fail("new client did not connect")
		client.stop()
		server.stop()
		pumps.clear()
		await wait_frames(2)
		return

	reset_poll_stats()
	var started := Time.get_ticks_usec()
	var bad := 0
	for i in SEQUENTIAL_INVOKES:
		var result = await client.invoke(&"bench.bench_echo_int", [i], 5000)
		if result != i:
			bad += 1
	var elapsed := Time.get_ticks_usec() - started
	log_poll_stats("new sequential", budget_ms)
	tlog("sequential x%d: %.2f ms, %.1f us/invoke, %.0f invoke/s, bad=%d" % [
		SEQUENTIAL_INVOKES,
		float(elapsed) / 1000.0,
		float(elapsed) / SEQUENTIAL_INVOKES,
		float(SEQUENTIAL_INVOKES) * 1000000.0 / float(elapsed),
		bad,
	])
	if bad != 0:
		fail("new sequential benchmark had %d bad results" % bad)

	var remaining := [PARALLEL_INVOKES]
	var bad_parallel := [0]
	reset_poll_stats()
	started = Time.get_ticks_usec()
	for i in PARALLEL_INVOKES:
		_parallel_new(client, i, remaining, bad_parallel)
	var all_done := await wait_until(func(): return remaining[0] == 0, 10000)
	elapsed = Time.get_ticks_usec() - started
	log_poll_stats("new parallel", budget_ms)
	if all_done:
		tlog("parallel x%d: %.2f ms, %.0f invoke/s, bad=%d" % [
			PARALLEL_INVOKES,
			float(elapsed) / 1000.0,
			float(PARALLEL_INVOKES) * 1000000.0 / float(elapsed),
			bad_parallel[0],
		])
	else:
		fail("new parallel benchmark timed out (%d/%d)" % [
			remaining[0],
			PARALLEL_INVOKES,
		])
	if bad_parallel[0] != 0:
		fail("new parallel benchmark had %d bad results" % bad_parallel[0])

	await client.stop()
	await server.stop()
	pumps.clear()
	await wait_frames(2)


func _parallel_new(client, index: int, remaining: Array, bad: Array) -> void:
	var result = await client.invoke(&"bench.bench_echo_int", [index], 5000)
	if result != index:
		bad[0] += 1
	remaining[0] -= 1


## Control scenario: Godot's native @rpc. It has no invoke(), so each call is a
## request RPC plus a callback RPC carrying the token and the result.
func _bench_native_rpc() -> void:
	tlog("-- ENet loopback, Godot native @rpc (no budget)")

	var server_world := Node.new()
	server_world.name = "NativeServerWorld"
	root.add_child(server_world)
	var client_world := Node.new()
	client_world.name = "NativeClientWorld"
	root.add_child(client_world)

	set_multiplayer_poll_enabled(false)

	var server_mp := SceneMultiplayer.new()
	server_mp.root_path = NodePath("/root/NativeServerWorld")
	set_multiplayer(server_mp, NodePath("/root/NativeServerWorld"))
	var client_mp := SceneMultiplayer.new()
	client_mp.root_path = NodePath("/root/NativeClientWorld")
	set_multiplayer(client_mp, NodePath("/root/NativeClientWorld"))

	var server_node: Node = NativeRpc.new()
	server_node.name = "Bench"
	server_world.add_child(server_node)
	var client_node: Node = NativeRpc.new()
	client_node.name = "Bench"
	client_world.add_child(client_node)

	var port := next_port()
	var server_peer := ENetMultiplayerPeer.new()
	if server_peer.create_server(port, 2) != OK:
		fail("native rpc server failed to start")
		await _native_cleanup(server_mp, client_mp, server_peer, null, server_world, client_world)
		return
	server_mp.multiplayer_peer = server_peer

	var client_peer := ENetMultiplayerPeer.new()
	if client_peer.create_client("127.0.0.1", port) != OK:
		fail("native rpc client failed to start")
		await _native_cleanup(server_mp, client_mp, server_peer, client_peer, server_world, client_world)
		return
	client_mp.multiplayer_peer = client_peer

	pump(timed_native_poll.bind(server_mp))
	pump(timed_native_poll.bind(client_mp))

	var connected := await wait_until(
		func(): return client_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED,
		5000
	)
	if not connected:
		fail("native rpc client did not connect")
		await _native_cleanup(server_mp, client_mp, server_peer, client_peer, server_world, client_world)
		return

	reset_poll_stats()
	var started := Time.get_ticks_usec()
	var bad := 0
	for i in SEQUENTIAL_INVOKES:
		var result = await client_node.invoke(i)
		if result != i:
			bad += 1
	var elapsed := Time.get_ticks_usec() - started
	log_poll_stats("native sequential", 0.0)
	tlog("sequential x%d: %.2f ms, %.1f us/invoke, %.0f invoke/s, bad=%d" % [
		SEQUENTIAL_INVOKES,
		float(elapsed) / 1000.0,
		float(elapsed) / SEQUENTIAL_INVOKES,
		float(SEQUENTIAL_INVOKES) * 1000000.0 / float(elapsed),
		bad,
	])
	if bad != 0:
		fail("native sequential benchmark had %d bad results" % bad)

	var remaining := [PARALLEL_INVOKES]
	var bad_parallel := [0]
	reset_poll_stats()
	started = Time.get_ticks_usec()
	for i in PARALLEL_INVOKES:
		_native_parallel(client_node, i, remaining, bad_parallel)
	var all_done := await wait_until(func(): return remaining[0] == 0, 10000)
	elapsed = Time.get_ticks_usec() - started
	log_poll_stats("native parallel", 0.0)
	if all_done:
		tlog("parallel x%d: %.2f ms, %.0f invoke/s, bad=%d" % [
			PARALLEL_INVOKES,
			float(elapsed) / 1000.0,
			float(PARALLEL_INVOKES) * 1000000.0 / float(elapsed),
			bad_parallel[0],
		])
	else:
		fail("native parallel benchmark timed out (%d/%d)" % [
			remaining[0],
			PARALLEL_INVOKES,
		])
	if bad_parallel[0] != 0:
		fail("native parallel benchmark had %d bad results" % bad_parallel[0])

	await _native_cleanup(server_mp, client_mp, server_peer, client_peer, server_world, client_world)


func _native_parallel(client, index: int, remaining: Array, bad: Array) -> void:
	var result = await client.invoke(index)
	if result != index:
		bad[0] += 1
	remaining[0] -= 1


func _native_cleanup(
	server_mp,
	client_mp,
	server_peer,
	client_peer,
	server_world: Node,
	client_world: Node
) -> void:
	if client_peer != null:
		client_peer.close()
	if server_peer != null:
		server_peer.close()
	if client_mp != null:
		client_mp.multiplayer_peer = null
	if server_mp != null:
		server_mp.multiplayer_peer = null
	pumps.clear()
	server_world.queue_free()
	client_world.queue_free()
	set_multiplayer_poll_enabled(true)
	await wait_frames(2)


func _bench_enet_legacy() -> void:
	# Same prototype code, three polling disciplines:
	# - native: one ENet event per poll, one poll per frame;
	# - drained with Courier's budget: poll until idle or 2 ms;
	# - drained without budget: poll until idle.
	await _bench_legacy_variant("legacy, 1 event/poll", false, 0.0)
	await _bench_legacy_variant("legacy, drained budget 2.0 ms", true, POLL_BUDGET_MS)
	await _bench_legacy_variant("legacy, drained no budget", true, 0.0)


func _bench_legacy_variant(label: String, drain: bool, budget_ms: float) -> void:
	if not FileAccess.file_exists(LEGACY_PATH):
		tlog("-- ENet loopback, legacy prototype: fixture missing")
		return

	var Legacy = load(LEGACY_PATH)
	if Legacy == null:
		fail("could not load legacy fixture")
		return

	tlog("-- ENet loopback, %s" % label)
	var port := next_port()
	var legacy_server = Legacy.Server.new("127.0.0.1", port, 2, Legacy.EnetTransportServer.new())
	var funcs: Array[Callable] = [bench_echo_int]
	legacy_server.register(&"bench", funcs)
	if legacy_server.start() != OK:
		fail("legacy server failed to start")
		return

	var legacy_client = Legacy.Client.new("127.0.0.1", port, Legacy.EnetTransportClient.new())
	legacy_client.start()

	var work := [0]
	if drain:
		# The prototype has no "is there work?" flag, so count packets on the
		# transports it already exposes and poll until idle.
		legacy_client._transport.packet_received.connect(func(_buf): work[0] += 1)
		legacy_server._transport.packet_received.connect(func(_id, _buf): work[0] += 1)
		pump(timed_budget_poll.bind(legacy_server, work, budget_ms))
		pump(timed_budget_poll.bind(legacy_client, work, budget_ms))
	else:
		pump(timed_poll.bind(legacy_server))
		pump(timed_poll.bind(legacy_client))

	var connected := [false]
	legacy_client.connected.connect(func(): connected[0] = true)
	var ready := await wait_until(func(): return connected[0], 5000)
	if not ready:
		fail("legacy client did not connect")
		_legacy_cleanup(legacy_server, legacy_client)
		return

	reset_poll_stats()
	var started := Time.get_ticks_usec()
	var bad := 0
	for i in SEQUENTIAL_INVOKES:
		var result = await legacy_client.invoke(&"bench.bench_echo_int", [i])
		if result != i:
			bad += 1
	var elapsed := Time.get_ticks_usec() - started
	log_poll_stats("legacy sequential", budget_ms)
	tlog("sequential x%d: %.2f ms, %.1f us/invoke, %.0f invoke/s, bad=%d" % [
		SEQUENTIAL_INVOKES,
		float(elapsed) / 1000.0,
		float(elapsed) / SEQUENTIAL_INVOKES,
		float(SEQUENTIAL_INVOKES) * 1000000.0 / float(elapsed),
		bad,
	])
	if bad != 0:
		fail("legacy sequential benchmark had %d bad results" % bad)

	var remaining := [PARALLEL_INVOKES]
	var bad_parallel := [0]
	reset_poll_stats()
	started = Time.get_ticks_usec()
	for i in PARALLEL_INVOKES:
		_parallel_legacy(legacy_client, i, remaining, bad_parallel)
	var all_done := await wait_until(func(): return remaining[0] == 0, 10000)
	elapsed = Time.get_ticks_usec() - started
	log_poll_stats("legacy parallel", budget_ms)
	if all_done:
		tlog("parallel x%d: %.2f ms, %.0f invoke/s, bad=%d" % [
			PARALLEL_INVOKES,
			float(elapsed) / 1000.0,
			float(PARALLEL_INVOKES) * 1000000.0 / float(elapsed),
			bad_parallel[0],
		])
	else:
		fail("legacy parallel benchmark timed out (%d/%d)" % [
			remaining[0],
			PARALLEL_INVOKES,
		])
	if bad_parallel[0] != 0:
		fail("legacy parallel benchmark had %d bad results" % bad_parallel[0])

	_legacy_cleanup(legacy_server, legacy_client)


func _parallel_legacy(client, index: int, remaining: Array, bad: Array) -> void:
	var result = await client.invoke(&"bench.bench_echo_int", [index])
	if result != index:
		bad[0] += 1
	remaining[0] -= 1


func _legacy_cleanup(legacy_server, legacy_client) -> void:
	# The prototype's stop() can await a signal that already fired; destroy the
	# hosts directly. This fixture is dev-only and intentionally not reused.
	if legacy_client != null and legacy_client._transport != null:
		var client_host = legacy_client._transport._enet_host
		if client_host != null:
			client_host.destroy()
			legacy_client._transport._enet_host = null
	if legacy_server != null and legacy_server._transport != null:
		var server_host = legacy_server._transport._enet_host
		if server_host != null:
			server_host.destroy()
			legacy_server._transport._enet_host = null
	pumps.clear()
	await wait_frames(2)

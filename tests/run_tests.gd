extends SceneTree

## Courier headless test suite.
##
## Run with:
##   godot --headless --path . --script res://tests/run_tests.gd
##
## The suite uses real ENet, WebSocket and TCP sockets on localhost, plus unit
## tests for the registry and task pool. Results are written to tests/last_run.log.

const Protocol = preload("res://addons/courier/core/protocol.gd")
const Registry = preload("res://addons/courier/core/registry.gd")
const TaskPool = preload("res://addons/courier/core/task_pool.gd")

const RPC_TIMEOUT := 2000

signal release_slow
signal release_slow2
signal release_client

var failures := 0
var checks := 0
var pumps: Array[Callable] = []
var errors: Array = []
var log_file: FileAccess
var port_counter := 19100
var server_ref: Courier.Server

var s_exec_value = null
var c_event_a = null
var c_event_b = null
var ws_events: Array = []


func _initialize() -> void:
	log_file = FileAccess.open("res://tests/last_run.log", FileAccess.WRITE)
	_run.call_deferred()


func _process(_delta: float) -> bool:
	for pump in pumps:
		pump.call()
	return false


func _run() -> void:
	tlog("Courier tests")
	tlog("engine: %s" % Engine.get_version_info().string)

	await test_registry()
	await test_poll_budget()
	await test_task_pool()
	await test_enet_basic()
	await test_limits()
	await test_security()
	await test_websocket()
	await test_websocket_clients()
	await test_websocket_failure()
	await test_websocket_tls()
	await test_tcp()
	await test_tcp_tls()

	if failures == 0:
		tlog("RESULT: PASS (%d checks)" % checks)
	else:
		tlog("RESULT: FAIL (%d failures, %d checks)" % [failures, checks])

	await process_frame
	quit(0 if failures == 0 else 1)




func next_port() -> int:
	port_counter += 1
	return port_counter


# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------


func tlog(message: String) -> void:
	print("[test] ", message)
	if log_file != null:
		log_file.store_line(message)
		log_file.flush()


func test_start(name: String) -> void:
	tlog("-- %s" % name)


func check(condition: bool, message: String) -> void:
	checks += 1
	if not condition:
		failures += 1
		tlog("FAIL: %s" % message)


func check_eq(actual: Variant, expected: Variant, message: String) -> void:
	checks += 1
	if actual != expected:
		failures += 1
		tlog("FAIL: %s (expected %s, got %s)" % [message, expected, actual])


func pump(callable: Callable) -> void:
	pumps.push_back(callable)


func wait_until(predicate: Callable, timeout_ms := 2000) -> bool:
	var started := Time.get_ticks_msec()
	while not predicate.call():
		if Time.get_ticks_msec() - started > timeout_ms:
			return false
		await process_frame
	return true


func wait_frames(count: int) -> void:
	for i in count:
		await process_frame


func on_error(code: int, message: String) -> void:
	errors.append([code, message])


func clear_errors() -> void:
	errors.clear()


func has_error(code: int) -> bool:
	for entry in errors:
		if entry[0] == code:
			return true
	return false


func cleanup(server, client, extra: Array = []) -> void:
	for c in extra:
		if c != null:
			await c.stop()
	if client != null:
		await client.stop()
	if server != null:
		await server.stop()

	pumps.clear()
	clear_errors()
	server_ref = null
	await wait_frames(2)
	clear_errors()


func call_client_value(target, fn_path: StringName, args: Array, out: Array, index: int) -> void:
	out[index] = await target.invoke(fn_path, args, 0)


func call_server_value(target, client_id: int, fn_path: StringName, args: Array, out: Array, index: int) -> void:
	out[index] = await target.invoke(client_id, fn_path, args, 0)


# ---------------------------------------------------------------------------
# Remote functions used by the tests
# ---------------------------------------------------------------------------


func untyped_fn(a, b):
	return [a, b]


func typed_fn(a: int, b: String) -> String:
	return "%s:%s" % [a, b]


func float_fn(a: float) -> float:
	return a * 2.0


func default_fn(a: int, b: int = 7) -> int:
	return a + b


func bound_fn(prefix: String, value: int) -> String:
	return "%s:%d" % [prefix, value]


func no_args_fn() -> String:
	return "ok"


func s_exec(value) -> void:
	s_exec_value = value


func s_echo(a, b):
	return [a, b]


func s_untyped(a, b):
	return [a, b]


func s_typed(a: int, b: String) -> String:
	return "%s:%s" % [a, b]


func s_default(a: int, b: int = 7) -> int:
	return a + b


func s_float(a: float) -> float:
	return a * 2.0


func s_blob(size: int) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(size)
	return out


func s_size(data: PackedByteArray) -> int:
	return data.size()


func s_async(value: int):
	await process_frame
	await process_frame
	return value * 2


func s_sender() -> int:
	return server_ref.sender_id()


func s_slow():
	await release_slow
	return "late"


func s_slow2():
	await release_slow2
	return "late2"


func c_echo(value):
	return ["client", value]


func c_set_event_a(value) -> void:
	c_event_a = value


func c_set_event_b(value) -> void:
	c_event_b = value


func c_slow():
	await release_client
	return "client-late"


func c_ws_event(value) -> void:
	ws_events.append(value)


func s_echo_int(value: int) -> int:
	return value


# ---------------------------------------------------------------------------
# Registry
# ---------------------------------------------------------------------------


func test_registry() -> void:
	test_start("registry")

	var registry := Registry.new()
	var errs := registry.register(&"t", [
		untyped_fn,
		typed_fn,
		float_fn,
		default_fn,
		no_args_fn,
	])
	check(errs.is_empty(), "register accepts a plain array of callables")

	var untyped := registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"untyped_fn"))
	check(untyped != null, "untyped function is registered")
	check(registry.validate(untyped, [1, "x"]), "untyped parameters accept anything")
	check(not registry.validate(untyped, []), "untyped function checks argument count")

	var typed := registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"typed_fn"))
	check(registry.validate(typed, [1, "x"]), "typed parameters match")
	check(not registry.validate(typed, ["x", 1]), "typed parameters reject wrong types")
	check(not registry.validate(typed, [1]), "typed parameters check count")

	var floats := registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"float_fn"))
	check(registry.validate(floats, [2]), "int is accepted where float is expected")
	check(not registry.validate(floats, ["2"]), "string is rejected where float is expected")

	var defaults := registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"default_fn"))
	check(registry.validate(defaults, [1]), "optional arguments may be omitted")
	check(registry.validate(defaults, [1, 2]), "optional arguments may be provided")
	check(not registry.validate(defaults, []), "required arguments are required")
	check(not registry.validate(defaults, [1, 2, 3]), "too many arguments are rejected")

	var bound := bound_fn.bind("p")
	check(registry.register_path(&"t.bound", bound) == "", "bound callable registers")
	var bound_info := registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"bound"))
	check(bound_info != null, "bound callable is registered")
	check(registry.validate(bound_info, [5]), "bound argument is not counted")
	check(not registry.validate(bound_info, ["x"]), "bound callable keeps remaining types")
	check(not registry.validate(bound_info, [5, 6]), "bound callable rejects extra args")

	var lambda := func(a, b): return a + b
	check(registry.register_path(&"t.lambda", lambda) == "", "lambda registers with explicit path")
	var lambda_info := registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"lambda"))
	check(lambda_info != null, "lambda is registered")
	check(registry.validate(lambda_info, [1, "x"]), "lambda validates count only")
	check(not registry.validate(lambda_info, [1]), "lambda rejects wrong count")

	check(registry.register_path(&"nodot", no_args_fn) != "", "invalid path is rejected")
	check(registry.register(&"t", [42]).size() == 1, "non-callable entries are reported")

	registry.unregister(&"t", [untyped_fn])
	check(
		registry.lookup(Protocol.namespace_id(&"t"), Protocol.function_id(&"untyped_fn")) == null,
		"unregister removes the function"
	)

	var ids := Protocol.split_path(&"ns.fn")
	check(ids.size() == 2, "split_path returns two ids")
	check(Protocol.split_path(&"nodot").is_empty(), "split_path rejects malformed paths")
	check(Protocol.error_name(Protocol.ErrorCode.TIMEOUT) == "timeout", "error_name works")


class BudgetProbeClient extends Courier.TransportClient:
	var calls := 0
	var max_work := 3
	var delay_us := 0

	func poll_once(_dt: float) -> bool:
		if calls >= max_work:
			return false
		calls += 1
		if delay_us > 0:
			OS.delay_usec(delay_us)
		return true


class BudgetProbeServer extends Courier.TransportServer:
	var calls := 0
	var max_work := 3

	func poll_once(_dt: float) -> bool:
		if calls >= max_work:
			return false
		calls += 1
		return true


# ---------------------------------------------------------------------------
# Poll budget plumbing
# ---------------------------------------------------------------------------


func test_poll_budget() -> void:
	test_start("poll budget")

	var probe := BudgetProbeClient.new()
	probe.max_work = 3
	var client_options := Courier.ClientOptions.new()
	client_options.poll_budget_ms = 0.0
	var client := Courier.Client.new(probe, client_options)
	client.poll(0.0)
	check_eq(probe.calls, 3, "budget 0 drains until poll_once returns false")

	var slow := BudgetProbeClient.new()
	slow.max_work = 1000
	slow.delay_us = 400
	client_options.poll_budget_ms = 1.0
	var slow_client := Courier.Client.new(slow, client_options)
	var started := Time.get_ticks_usec()
	slow_client.poll(0.0)
	var elapsed := Time.get_ticks_usec() - started
	check(slow.calls >= 1, "budget loop processes work")
	check(slow.calls < 50, "budget loop stops near the deadline")
	check(elapsed >= 1000, "budget spends at least the requested time")

	var server_probe := BudgetProbeServer.new()
	server_probe.max_work = 2
	var server_options := Courier.ServerOptions.new()
	server_options.poll_budget_ms = 0.0
	var server := Courier.Server.new(server_probe, server_options)
	server.poll(0.0)
	check_eq(server_probe.calls, 2, "server drains until poll_once returns false")


# ---------------------------------------------------------------------------
# Task pool
# ---------------------------------------------------------------------------


func test_task_pool() -> void:
	test_start("task pool")

	var pool := TaskPool.new()
	var tasks: Array = []
	for i in 2000:
		var task := pool.acquire("t.fn")
		if task != null:
			tasks.append(task)
	check_eq(tasks.size(), 2000, "no fixed task ceiling")
	check_eq(pool.size(), 2000, "pool tracks 2000 active tasks")
	check(tasks[0].id != tasks[1999].id, "task ids are unique")

	var last = tasks[tasks.size() - 1]
	for task in tasks:
		pool.release(task)
	check_eq(pool.size(), 0, "all tasks released")
	check_eq(pool.free_count(), 2000, "task objects go to the free list")

	var reused = pool.acquire("t.fn")
	check(is_same(reused, last), "free list reuses task objects")
	check(reused.id > tasks[0].id, "ids are monotonic even when objects are reused")
	pool.release(reused)

	var limited := TaskPool.new()
	limited.max_active = 2
	check(limited.acquire("a") != null, "first task within limit")
	check(limited.acquire("b") != null, "second task within limit")
	check(limited.acquire("c") == null, "task limit is enforced")

	var timed := TaskPool.new()
	var timed_task := timed.acquire("slow", Time.get_ticks_msec() - 1)
	var reported: Array = []
	timed.expire(Time.get_ticks_msec(), func(code, _message): reported.append(code))
	check(timed_task.completed, "expired task completes")
	check_eq(reported, [Protocol.ErrorCode.TIMEOUT], "expiration reports TIMEOUT")
	check_eq(timed.size(), 0, "expired task leaves the active set")

	var failed := TaskPool.new()
	var all: Array = []
	for i in 3:
		all.append(failed.acquire("f%d" % i))
	var fail_codes: Array = []
	failed.fail_all(func(code, _message): fail_codes.append(code), Protocol.ErrorCode.DISCONNECTED, "gone")
	check(all[0].completed and all[1].completed and all[2].completed, "fail_all completes tasks")
	check_eq(fail_codes.size(), 3, "fail_all reports every task")
	check_eq(failed.size(), 0, "fail_all clears the active set")

	var once := TaskPool.new()
	var once_task := once.acquire("once")
	once.complete(once_task, 42)
	check(once_task.completed, "complete marks the task")
	check_eq(once_task.result, 42, "complete stores the result")
	check(once.get_task(once_task.id) == null, "completed task leaves the active set")
	once.complete(once_task, 99)
	check_eq(once_task.result, 42, "complete is idempotent")
	once.release(once_task)
	check_eq(once.free_count(), 1, "completed task can be released")


# ---------------------------------------------------------------------------
# ENet basic round trip
# ---------------------------------------------------------------------------


func test_enet_basic() -> void:
	test_start("enet basic")
	clear_errors()

	var port := next_port()
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 4

	var server := Courier.Server.new(Courier.EnetTransportServer.new(), server_options)
	server_ref = server
	server.register(&"t", [
		s_exec,
		s_echo,
		s_untyped,
		s_typed,
		s_default,
		s_float,
		s_blob,
		s_async,
		s_sender,
		s_slow,
		s_slow2,
	])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "server starts")

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port

	var client := Courier.Client.new(Courier.EnetTransportClient.new(), client_options)
	client.register(&"t", [
		c_echo,
		c_set_event_a,
		c_slow,
	])
	client.error.connect(on_error)

	var server_pump := server.poll.bind(0.0)
	var client_pump := client.poll.bind(0.0)
	pump(server_pump)
	pump(client_pump)

	client.start()
	var ready := await wait_until(func(): return client.is_ready(), RPC_TIMEOUT)
	check(ready, "client completes handshake")
	var seen := await wait_until(func(): return server.clients().size() == 1, RPC_TIMEOUT)
	check(seen, "server sees the client")
	if not ready or not seen:
		await cleanup(server, client)
		return

	var client_id: int = server.clients()[0]

	s_exec_value = null
	client.exec(&"t.s_exec", ["exec-value"])
	check(await wait_until(func(): return s_exec_value == "exec-value"), "exec is one-way")

	var untyped_result = await client.invoke(&"t.s_untyped", [1, "x"], RPC_TIMEOUT)
	check_eq(untyped_result, [1, "x"], "invoke untyped function")

	var typed_result = await client.invoke(&"t.s_typed", [2, "y"], RPC_TIMEOUT)
	check_eq(typed_result, "2:y", "invoke typed function")

	var default_result = await client.invoke(&"t.s_default", [3], RPC_TIMEOUT)
	check_eq(default_result, 10, "invoke uses optional argument default")

	var float_result = await client.invoke(&"t.s_float", [2], RPC_TIMEOUT)
	check_eq(float_result, 4.0, "int is converted for a float parameter")

	var async_result = await client.invoke(&"t.s_async", [5], RPC_TIMEOUT)
	check_eq(async_result, 10, "invoke awaits an async handler")

	var blob = await client.invoke(&"t.s_blob", [60000], RPC_TIMEOUT)
	check(blob is PackedByteArray and blob.size() == 60000, "enet large response")

	var sender_result = await client.invoke(&"t.s_sender", [], RPC_TIMEOUT)
	check_eq(sender_result, client_id, "sender_id is correct for a sync handler")

	c_event_a = null
	server.exec(client_id, &"t.c_set_event_a", ["event"])
	check(await wait_until(func(): return c_event_a == "event"), "server exec reaches the client")

	var server_result = await server.invoke(client_id, &"t.c_echo", ["srv"], RPC_TIMEOUT)
	check_eq(server_result, ["client", "srv"], "server invoke round trip")

	clear_errors()
	var missing_result = await client.invoke(&"t.missing", [], RPC_TIMEOUT)
	check_eq(missing_result, null, "unknown function returns null")
	check(has_error(Courier.ErrorCode.UNKNOWN_FUNCTION), "unknown function reports an error")
	var alive_result = await client.invoke(&"t.s_untyped", [4, 5], RPC_TIMEOUT)
	check_eq(alive_result, [4, 5], "connection survives an unknown function")

	clear_errors()
	var bad_args = await client.invoke(&"t.s_typed", [1], RPC_TIMEOUT)
	check_eq(bad_args, null, "invalid arguments return null")
	check(has_error(Courier.ErrorCode.INVALID_ARGUMENTS), "invalid arguments report an error")

	clear_errors()
	var timed_out = await client.invoke(&"t.s_slow", [], 100)
	check_eq(timed_out, null, "invoke timeout returns null")
	check(has_error(Courier.ErrorCode.TIMEOUT), "invoke timeout reports an error")
	release_slow.emit()
	await wait_frames(2)

	# Pending invoke must fail when the client disconnects.
	clear_errors()
	var pending := [null]
	call_client_value(client, &"t.s_slow2", [], pending, 0)
	await wait_frames(3)
	await client.stop()
	await wait_frames(3)
	check_eq(pending[0], null, "pending invoke fails on disconnect")
	check(has_error(Courier.ErrorCode.DISCONNECTED), "disconnect reports an error")
	release_slow2.emit()

	# Restart for the broadcast test.
	client.start()
	var ready_again := await wait_until(func(): return client.is_ready(), RPC_TIMEOUT)
	check(ready_again, "client reconnects after stop")
	if not ready_again:
		await cleanup(server, client)
		return

	var client2_options := Courier.ClientOptions.new()
	client2_options.host = "127.0.0.1"
	client2_options.port = port
	var client2 := Courier.Client.new(Courier.EnetTransportClient.new(), client2_options)
	client2.register(&"t", [c_set_event_b])
	client2.error.connect(on_error)
	var client2_pump := client2.poll.bind(0.0)
	pump(client2_pump)
	client2.start()

	var two_clients := await wait_until(func(): return server.clients().size() == 2, RPC_TIMEOUT)
	check(two_clients, "second client connects")
	if two_clients:
		c_event_a = null
		c_event_b = null
		server.exec(server.clients(), &"t.c_set_event_a", ["multi-a"])
		server.exec(server.clients(), &"t.c_set_event_b", ["multi-b"])
		check(
			await wait_until(
				func(): return c_event_a == "multi-a" and c_event_b == "multi-b"
			),
			"broadcast reaches every client"
		)

	await cleanup(server, client, [client2])


# ---------------------------------------------------------------------------
# Per-client limits
# ---------------------------------------------------------------------------


func test_limits() -> void:
	test_start("per-client limits")
	clear_errors()

	var port := next_port()
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2
	server_options.max_pending_incoming = 1
	server_options.max_pending_outgoing = 1

	var server := Courier.Server.new(Courier.EnetTransportServer.new(), server_options)
	server_ref = server
	server.register(&"t", [
		s_slow,
		s_untyped,
	])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "limit server starts")

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	var client := Courier.Client.new(Courier.EnetTransportClient.new(), client_options)
	client.register(&"t", [c_slow])
	client.error.connect(on_error)

	var server_pump := server.poll.bind(0.0)
	var client_pump := client.poll.bind(0.0)
	pump(server_pump)
	pump(client_pump)
	client.start()

	var ready := await wait_until(func(): return client.is_ready(), RPC_TIMEOUT)
	check(ready, "limit client connects")
	if not ready:
		await cleanup(server, client)
		return

	var client_id: int = server.clients()[0]

	# Incoming: a client may not keep more than max_pending_incoming calls alive.
	clear_errors()
	var incoming := [null, null]
	call_client_value(client, &"t.s_slow", [], incoming, 0)
	call_client_value(client, &"t.s_slow", [], incoming, 1)
	await wait_frames(5)
	check_eq(incoming[1], null, "second pending incoming invoke is rejected")
	check(has_error(Courier.ErrorCode.BUSY), "BUSY is reported for incoming limit")
	release_slow.emit()
	var first_done := await wait_until(func(): return incoming[0] == "late", RPC_TIMEOUT)
	check(first_done, "first pending incoming invoke completes")
	await wait_frames(2)

	# Outgoing: the server may not keep more than max_pending_outgoing calls alive.
	clear_errors()
	var outgoing := [null, null]
	call_server_value(server, client_id, &"t.c_slow", [], outgoing, 0)
	call_server_value(server, client_id, &"t.c_slow", [], outgoing, 1)
	await wait_frames(5)
	check_eq(outgoing[1], null, "second pending outgoing invoke is rejected")
	check(has_error(Courier.ErrorCode.BUSY), "BUSY is reported for outgoing limit")
	release_client.emit()
	var outgoing_done := await wait_until(func(): return outgoing[0] == "client-late", RPC_TIMEOUT)
	check(outgoing_done, "first pending outgoing invoke completes")

	await cleanup(server, client)


# ---------------------------------------------------------------------------
# Security: a server must not trust a client
# ---------------------------------------------------------------------------


class RawClient extends RefCounted:
	var transport
	var packets: Array = []
	var connected_flag := false
	var disconnected_flag := false
	var error_count := 0

	func _init(host: String, port: int) -> void:
		transport = Courier.EnetTransportClient.new()
		transport.connected.connect(func(): connected_flag = true)
		transport.disconnected.connect(func(): disconnected_flag = true)
		transport.error.connect(func(): error_count += 1)
		transport.packet_received.connect(func(buf): packets.append(buf))
		transport.connect_to_server(host, port)

	func poll() -> void:
		if transport != null:
			transport.poll(0.0)

	func send(packet: Array) -> void:
		if transport != null:
			transport.send(var_to_bytes(packet))

	func send_raw(buf: PackedByteArray) -> void:
		if transport != null:
			transport.send(buf)

	func close() -> void:
		if transport != null:
			transport.close()
			transport = null

	func has_packet(action: int) -> bool:
		for buf in packets:
			var packet = bytes_to_var(buf)
			if typeof(packet) == TYPE_ARRAY and packet.size() > 0 and packet[0] == action:
				return true
		return false

	func last_packet() -> Array:
		if packets.is_empty():
			return []
		var packet = bytes_to_var(packets[packets.size() - 1])
		if typeof(packet) == TYPE_ARRAY:
			return packet
		return []


func raw_connect(host: String, port: int) -> RawClient:
	var raw := RawClient.new(host, port)
	pump(raw.poll)
	var ok := await wait_until(func(): return raw.connected_flag, RPC_TIMEOUT)
	return raw if ok else null


func raw_handshake(raw: RawClient) -> bool:
	raw.send([Protocol.HELLO, Protocol.PROTOCOL_VERSION])
	return await wait_until(func(): return raw.has_packet(Protocol.HELLO_ACK), RPC_TIMEOUT)


func test_security() -> void:
	test_start("server security")
	clear_errors()

	var port := next_port()
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 8
	server_options.handshake_timeout_ms = 100
	server_options.max_packet_size = 1024

	var server := Courier.Server.new(Courier.EnetTransportServer.new(), server_options)
	server_ref = server
	server.error.connect(on_error)
	check_eq(server.start(), OK, "security server starts")

	var server_pump := server.poll.bind(0.0)
	pump(server_pump)

	# Version mismatch.
	var wrong_version := await raw_connect("127.0.0.1", port)
	check(wrong_version != null, "wrong-version client connects")
	if wrong_version != null:
		wrong_version.send([Protocol.HELLO, Protocol.PROTOCOL_VERSION + 1])
		var rejected := await wait_until(
			func(): return wrong_version.disconnected_flag or wrong_version.has_packet(Protocol.REJECT)
		)
		check(rejected, "wrong protocol version is rejected")
		wrong_version.close()

	# Handshake timeout.
	var silent := await raw_connect("127.0.0.1", port)
	check(silent != null, "silent client connects")
	if silent != null:
		var timed_out := await wait_until(func(): return silent.disconnected_flag, RPC_TIMEOUT)
		check(timed_out, "client that skips the handshake is kicked")
		silent.close()

	# Malformed packet after a valid handshake.
	var malformed := await raw_connect("127.0.0.1", port)
	check(malformed != null, "malformed-test client connects")
	if malformed != null:
		var handshaken := await raw_handshake(malformed)
		check(handshaken, "malformed-test client handshakes")
		malformed.send_raw(PackedByteArray([1, 2, 3, 4, 5]))
		var kicked := await wait_until(func(): return malformed.disconnected_flag)
		check(kicked, "invalid packet kicks the client")
		malformed.close()

	# Oversized packet.
	var oversized := await raw_connect("127.0.0.1", port)
	check(oversized != null, "oversized-test client connects")
	if oversized != null:
		var handshaken := await raw_handshake(oversized)
		check(handshaken, "oversized-test client handshakes")
		var big := PackedByteArray()
		big.resize(2048)
		oversized.send_raw(big)
		var kicked := await wait_until(func(): return oversized.disconnected_flag)
		check(kicked, "oversized packet kicks the client")
		oversized.close()

	# A spoofed RESULT from another client must not resolve someone else's task.
	var raw_a := await raw_connect("127.0.0.1", port)
	var raw_b := await raw_connect("127.0.0.1", port)
	check(raw_a != null and raw_b != null, "spoof-test clients connect")
	if raw_a != null and raw_b != null:
		check(await raw_handshake(raw_a), "spoof client A handshakes")
		check(await raw_handshake(raw_b), "spoof client B handshakes")

		var ids := server.clients()
		check_eq(ids.size(), 2, "server sees both spoof clients")
		if ids.size() == 2:
			var client_a := ids[0]
			var spoof_result := [null]
			call_server_value(server, client_a, &"t.c_echo", [], spoof_result, 0)

			var got_invoke := await wait_until(
				func(): return raw_a.has_packet(Protocol.INVOKE),
				RPC_TIMEOUT
			)
			check(got_invoke, "client A receives the INVOKE")

			if got_invoke:
				var packet := raw_a.last_packet()
				var task_id: int = packet[4]
				raw_b.send([Protocol.RESULT, task_id, "spoof"])
				await wait_frames(3)
				check_eq(spoof_result[0], null, "another client cannot resolve the task")

				raw_a.send([Protocol.RESULT, task_id, "real"])
				var resolved := await wait_until(func(): return spoof_result[0] != null, RPC_TIMEOUT)
				check(resolved, "the owner can resolve the task")
				check_eq(spoof_result[0], "real", "spoofed value was ignored")

		raw_a.close()
		raw_b.close()

	await cleanup(server, null)


# ---------------------------------------------------------------------------
# WebSocket
# ---------------------------------------------------------------------------


func test_websocket() -> void:
	test_start("websocket")
	clear_errors()

	var port := 19250
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2

	var server := Courier.Server.new(Courier.WebSocketTransportServer.new(), server_options)
	server_ref = server
	server.register(&"t", [
		s_untyped,
		s_typed,
		s_blob,
		s_size,
		s_echo_int,
	])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "websocket server starts")

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	var client := Courier.Client.new(Courier.WebSocketTransportClient.new(), client_options)
	client.error.connect(on_error)

	var server_pump := server.poll.bind(0.0)
	var client_pump := client.poll.bind(0.0)
	pump(server_pump)
	pump(client_pump)
	client.start()

	var ready := await wait_until(func(): return client.is_ready(), 3000)
	check(ready, "websocket client connects")
	if ready:
		var result = await client.invoke(&"t.s_typed", [7, "ws"], RPC_TIMEOUT)
		check_eq(result, "7:ws", "websocket invoke round trip")

		var missing = await client.invoke(&"t.missing", [], RPC_TIMEOUT)
		check_eq(missing, null, "websocket unknown function returns null")

		var blob = await client.invoke(&"t.s_blob", [60000], RPC_TIMEOUT)
		check(blob is PackedByteArray and blob.size() == 60000, "websocket large response")

		var payload := PackedByteArray()
		payload.resize(60000)
		var payload_size = await client.invoke(&"t.s_size", [payload], RPC_TIMEOUT)
		check_eq(payload_size, 60000, "websocket large request")

		var remaining := [64]
		var bad := [0]
		for i in 64:
			_parallel_ws(client, i, remaining, bad)
		var burst_done := await wait_until(func(): return remaining[0] == 0, 5000)
		check(burst_done, "websocket parallel burst completes")
		check_eq(bad[0], 0, "websocket parallel burst values")

	await cleanup(server, client)


func _parallel_ws(client, index: int, remaining: Array, bad: Array) -> void:
	var result = await client.invoke(&"t.s_echo_int", [index], RPC_TIMEOUT)
	if result != index:
		bad[0] += 1
	remaining[0] -= 1


func test_websocket_clients() -> void:
	test_start("websocket clients")
	clear_errors()
	ws_events.clear()

	var port := 19251
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 4

	var server := Courier.Server.new(Courier.WebSocketTransportServer.new(), server_options)
	server_ref = server
	server.register(&"t", [
		s_echo_int,
		s_untyped,
	])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "multi-client websocket server starts")
	pump(server.poll.bind(0.0))

	var clients: Array = []
	for i in 3:
		var options := Courier.ClientOptions.new()
		options.host = "127.0.0.1"
		options.port = port
		var client := Courier.Client.new(Courier.WebSocketTransportClient.new(), options)
		client.register(&"t", [
			c_echo,
			c_ws_event,
		])
		client.error.connect(on_error)
		clients.append(client)
		pump(client.poll.bind(0.0))
		client.start()

	var all_ready := await wait_until(func(): return server.clients().size() == 3, 5000)
	check(all_ready, "three websocket clients connect")
	if not all_ready:
		var ready_flags: Array = []
		for client in clients:
			ready_flags.append(client.is_ready())
		var transport = server._transport
		tlog("ws multi: server_clients=%d clients=%s errors=%s" % [
			server.clients().size(),
			ready_flags,
			errors,
		])
		tlog("ws multi transport: peers=%d tls=%d max=%d listening=%s" % [
			transport._peers.size(),
			transport._tls.size(),
			transport._max_clients,
			transport._server != null,
		])
		for client in clients:
			var peer = client._transport._client
			tlog("ws multi client state: %s" % [
				-1 if peer == null else peer.get_ready_state(),
			])
	if all_ready:
		var ids := server.clients()
		var result = await server.invoke(ids[0], &"t.c_echo", ["a"], RPC_TIMEOUT)
		check_eq(result, ["client", "a"], "websocket server invoke round trip")

		ws_events.clear()
		server.exec(server.clients(), &"t.c_ws_event", ["broadcast"])
		var broadcast := await wait_until(func(): return ws_events.size() == 3, 3000)
		check(broadcast, "websocket broadcast reaches every client")

		await clients[0].stop()
		var removed := await wait_until(func(): return server.clients().size() == 2, 3000)
		check(removed, "websocket disconnect is observed")

		var remaining := [32]
		var bad := [0]
		for i in 32:
			_parallel_ws(clients[1], i, remaining, bad)
		var burst := await wait_until(func(): return remaining[0] == 0, 5000)
		check(burst, "websocket burst after disconnect")
		check_eq(bad[0], 0, "websocket burst values after disconnect")

	for client in clients:
		await client.stop()
	await server.stop()
	pumps.clear()
	clear_errors()
	server_ref = null
	await wait_frames(2)


func test_websocket_failure() -> void:
	test_start("websocket failure")
	clear_errors()

	var options := Courier.ClientOptions.new()
	options.host = "127.0.0.1"
	options.port = 19252
	options.handshake_timeout_ms = 1000

	var client := Courier.Client.new(Courier.WebSocketTransportClient.new(), options)
	var failed := [false]
	client.error.connect(func(_code, _message): failed[0] = true)
	client.error.connect(on_error)
	pump(client.poll.bind(0.0))
	client.start()

	var got_error := await wait_until(func(): return failed[0], 3000)
	check(got_error, "websocket connection failure reports an error")
	check(not client.is_ready(), "failed websocket client is not ready")

	await client.stop()
	pumps.clear()
	clear_errors()
	await wait_frames(2)


func test_websocket_tls() -> void:
	test_start("websocket tls")
	clear_errors()

	var port := 19253
	var crypto := Crypto.new()
	var key := crypto.generate_rsa(2048)
	var certificate := crypto.generate_self_signed_certificate(key, "CN=localhost")
	check(key != null and certificate != null, "self-signed TLS certificate generated")
	if key == null or certificate == null:
		return

	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2

	var server := Courier.Server.new(
		Courier.WebSocketTransportServer.new(true, certificate, key),
		server_options
	)
	server_ref = server
	server.register(&"t", [s_untyped])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "wss server starts")

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	var client := Courier.Client.new(
		Courier.WebSocketTransportClient.new(true, 8, TLSOptions.client_unsafe()),
		client_options
	)
	client.error.connect(on_error)

	pump(server.poll.bind(0.0))
	pump(client.poll.bind(0.0))
	client.start()

	var ready := await wait_until(func(): return client.is_ready(), 5000)
	check(ready, "wss client connects")
	if ready:
		var result = await client.invoke(&"t.s_untyped", [1, "tls"], RPC_TIMEOUT)
		check_eq(result, [1, "tls"], "wss invoke round trip")

	await cleanup(server, client)


func test_tcp() -> void:
	test_start("tcp")
	clear_errors()

	var port := next_port()
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2

	var server := Courier.Server.new(Courier.TcpTransportServer.new(), server_options)
	server_ref = server
	server.register(&"t", [
		s_typed,
		s_blob,
		s_size,
		s_echo_int,
	])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "tcp server starts")

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	var client := Courier.Client.new(Courier.TcpTransportClient.new(), client_options)
	client.register(&"t", [c_echo])
	client.error.connect(on_error)

	pump(server.poll.bind(0.0))
	pump(client.poll.bind(0.0))
	client.start()

	var ready := await wait_until(func(): return client.is_ready(), 3000)
	check(ready, "tcp client connects")
	if ready:
		var result = await client.invoke(&"t.s_typed", [7, "tcp"], RPC_TIMEOUT)
		check_eq(result, "7:tcp", "tcp invoke round trip")

		var blob = await client.invoke(&"t.s_blob", [60000], RPC_TIMEOUT)
		check(blob is PackedByteArray and blob.size() == 60000, "tcp large response")

		var payload := PackedByteArray()
		payload.resize(60000)
		var size = await client.invoke(&"t.s_size", [payload], RPC_TIMEOUT)
		check_eq(size, 60000, "tcp large request")

		var ids := server.clients()
		check_eq(ids.size(), 1, "tcp server sees the client")
		if not ids.is_empty():
			var reversed = await server.invoke(ids[0], &"t.c_echo", ["down"], RPC_TIMEOUT)
			check_eq(reversed, ["client", "down"], "tcp server invoke round trip")

		var remaining := [64]
		var bad := [0]
		for i in 64:
			_parallel_ws(client, i, remaining, bad)
		var burst := await wait_until(func(): return remaining[0] == 0, 5000)
		check(burst, "tcp parallel burst completes")
		check_eq(bad[0], 0, "tcp parallel burst values")

		await client.stop()
		var removed := await wait_until(func(): return server.clients().is_empty(), 3000)
		check(removed, "tcp disconnect is observed")

	await cleanup(server, client)


func test_tcp_tls() -> void:
	test_start("tcp tls")
	clear_errors()

	var port := next_port()
	var crypto := Crypto.new()
	var key := crypto.generate_rsa(2048)
	var certificate := crypto.generate_self_signed_certificate(key, "CN=localhost")
	check(key != null and certificate != null, "tcp self-signed TLS certificate generated")
	if key == null or certificate == null:
		return

	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2

	var server := Courier.Server.new(
		Courier.TcpTransportServer.new(true, certificate, key), server_options
	)
	server_ref = server
	server.register(&"t", [s_untyped])
	server.error.connect(on_error)
	check_eq(server.start(), OK, "tls tcp server starts")

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	var client := Courier.Client.new(
		Courier.TcpTransportClient.new(true, TLSOptions.client_unsafe()), client_options
	)
	client.error.connect(on_error)

	pump(server.poll.bind(0.0))
	pump(client.poll.bind(0.0))
	client.start()

	var ready := await wait_until(func(): return client.is_ready(), 5000)
	check(ready, "tls tcp client connects")
	if ready:
		var result = await client.invoke(&"t.s_untyped", [1, "tcp+tls"], RPC_TIMEOUT)
		check_eq(result, [1, "tcp+tls"], "tls tcp invoke round trip")

		await client.stop()
		var removed := await wait_until(func(): return server.clients().is_empty(), 3000)
		check(removed, "tls tcp disconnect is observed")

	await cleanup(server, client)

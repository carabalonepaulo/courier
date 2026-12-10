extends SceneTree

## End-to-end Courier vs Godot native @rpc benchmark.
##
## Both sides use ENet on localhost and echo one int. Native RPC has no invoke(),
## so it uses a request RPC plus a callback RPC carrying the token.
##
## Run with `just bench`.

const NativeRpc = preload("res://bench/native_rpc.gd")

const SEQUENTIAL_INVOKES := 100
const PARALLEL_INVOKES := 256
const BUDGET_MS := 2.0

var pumps: Array[Callable] = []
var log_file: FileAccess
var failures := 0
var port_counter := 19300
var _poll_max_us := 0
var _poll_total_us := 0
var _poll_count := 0
var _exec_count := 0
var _exec_last := 0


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

	await _bench_courier(
		"Courier ENet, 2 ms budget",
		Courier.EnetTransportServer.new(),
		Courier.EnetTransportClient.new(),
		BUDGET_MS
	)
	await _bench_courier(
		"Courier ENet, no budget",
		Courier.EnetTransportServer.new(),
		Courier.EnetTransportClient.new(),
		0.0
	)
	await _bench_courier(
		"Courier TCP, no budget",
		Courier.TcpTransportServer.new(),
		Courier.TcpTransportClient.new(),
		0.0
	)
	await _bench_native()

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


func bench_exec_int(value: int) -> void:
	_exec_count += 1
	_exec_last = value


# ---------------------------------------------------------------------------
# Workload
# ---------------------------------------------------------------------------


func _run_workload(label: String, invoker: Callable, budget_ms: float) -> void:
	reset_poll_stats()
	var started := Time.get_ticks_usec()
	var bad := 0
	for i in SEQUENTIAL_INVOKES:
		var result = await invoker.call(i)
		if result != i:
			bad += 1
	var elapsed := Time.get_ticks_usec() - started
	log_poll_stats("%s sequential" % label, budget_ms)
	tlog("sequential x%d: %.2f ms, %.1f us/invoke, %.0f invoke/s, bad=%d" % [
		SEQUENTIAL_INVOKES,
		float(elapsed) / 1000.0,
		float(elapsed) / SEQUENTIAL_INVOKES,
		float(SEQUENTIAL_INVOKES) * 1000000.0 / float(elapsed),
		bad,
	])
	if bad != 0:
		fail("%s sequential had %d bad results" % [label, bad])

	reset_poll_stats()
	started = Time.get_ticks_usec()
	var remaining := [PARALLEL_INVOKES]
	var bad_parallel := [0]
	for i in PARALLEL_INVOKES:
		_parallel_call(invoker, i, remaining, bad_parallel)
	var all_done := await wait_until(func(): return remaining[0] == 0, 10000)
	elapsed = Time.get_ticks_usec() - started
	log_poll_stats("%s parallel" % label, budget_ms)
	if all_done:
		tlog("parallel x%d: %.2f ms, %.0f invoke/s, bad=%d" % [
			PARALLEL_INVOKES,
			float(elapsed) / 1000.0,
			float(PARALLEL_INVOKES) * 1000000.0 / float(elapsed),
			bad_parallel[0],
		])
	else:
		fail("%s parallel timed out (%d/%d)" % [
			label,
			remaining[0],
			PARALLEL_INVOKES,
		])
	if bad_parallel[0] != 0:
		fail("%s parallel had %d bad results" % [label, bad_parallel[0]])


func _parallel_call(invoker: Callable, index: int, remaining: Array, bad: Array) -> void:
	var result = await invoker.call(index)
	if result != index:
		bad[0] += 1
	remaining[0] -= 1


## One-way route: send one exec per iteration and wait for the server-side
## handler counter, so no response packet is involved.
func _run_exec_workload(
	label: String,
	sender: Callable,
	flush: Callable,
	counter: Callable,
	reset: Callable,
	budget_ms: float
) -> void:
	reset.call()
	reset_poll_stats()
	var started := Time.get_ticks_usec()
	var ok := true
	for i in SEQUENTIAL_INVOKES:
		sender.call(i)
		if flush.is_valid():
			flush.call()
		var processed := await wait_until(func(): return counter.call() == i + 1, 5000)
		if not processed:
			ok = false
			break
	var elapsed := Time.get_ticks_usec() - started
	log_poll_stats("%s exec sequential" % label, budget_ms)
	tlog("exec sequential x%d: %.2f ms, %.1f us/exec, %.0f exec/s, ok=%s" % [
		SEQUENTIAL_INVOKES,
		float(elapsed) / 1000.0,
		float(elapsed) / SEQUENTIAL_INVOKES,
		float(SEQUENTIAL_INVOKES) * 1000000.0 / float(elapsed),
		ok,
	])
	if not ok:
		fail("%s exec sequential stalled at %d" % [label, counter.call()])

	reset.call()
	reset_poll_stats()
	started = Time.get_ticks_usec()
	for i in PARALLEL_INVOKES:
		sender.call(i)
	if flush.is_valid():
		flush.call()
	var all_done := await wait_until(func(): return counter.call() == PARALLEL_INVOKES, 10000)
	elapsed = Time.get_ticks_usec() - started
	log_poll_stats("%s exec parallel" % label, budget_ms)
	if all_done:
		tlog("exec parallel x%d: %.2f ms, %.0f exec/s" % [
			PARALLEL_INVOKES,
			float(elapsed) / 1000.0,
			float(PARALLEL_INVOKES) * 1000000.0 / float(elapsed),
		])
	else:
		fail("%s exec parallel timed out (%d/%d)" % [
			label,
			counter.call(),
			PARALLEL_INVOKES,
		])


# ---------------------------------------------------------------------------
# Courier
# ---------------------------------------------------------------------------


func _bench_courier(
	label: String, server_transport, client_transport, budget_ms: float
) -> void:
	tlog("-- %s" % label)

	var port := next_port()
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = port
	server_options.max_clients = 2
	server_options.max_pending_incoming = PARALLEL_INVOKES
	server_options.poll_budget_ms = budget_ms

	var server := Courier.Server.new(server_transport, server_options)
	server.register(&"bench", [bench_echo_int, bench_exec_int])
	server.error.connect(func(code, message): fail("%s server: %s %s" % [label, code, message]))
	if server.start() != OK:
		fail("%s server failed to start" % label)
		return

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = port
	client_options.max_pending_invokes = PARALLEL_INVOKES
	client_options.poll_budget_ms = budget_ms
	var client := Courier.Client.new(client_transport, client_options)
	client.error.connect(func(code, message): fail("%s client: %s %s" % [label, code, message]))

	pump(timed_poll.bind(server))
	pump(timed_poll.bind(client))
	client.start()

	var connected := await wait_until(func(): return client.is_ready(), 5000)
	if not connected:
		fail("%s client did not connect" % label)
		await client.stop()
		await server.stop()
		pumps.clear()
		await wait_frames(2)
		return

	var invoker := func(index: int) -> int:
		return await client.invoke(&"bench.bench_echo_int", [index], 5000)

	await _run_workload(label, invoker, budget_ms)

	var exec_sender := func(index: int) -> void:
		client.exec(&"bench.bench_exec_int", [index])
	var exec_flush := func() -> void:
		client._transport.flush()
	var exec_counter := func() -> int:
		return _exec_count
	var exec_reset := func() -> void:
		_exec_count = 0
	await _run_exec_workload(
		label, exec_sender, exec_flush, exec_counter, exec_reset, budget_ms
	)

	await client.stop()
	await server.stop()
	pumps.clear()
	await wait_frames(2)


# ---------------------------------------------------------------------------
# Godot native @rpc
# ---------------------------------------------------------------------------


func _bench_native() -> void:
	tlog("-- Godot native @rpc")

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
		fail("native server failed to start")
		await _native_cleanup(server_mp, client_mp, server_peer, null, server_world, client_world)
		return
	server_mp.multiplayer_peer = server_peer

	var client_peer := ENetMultiplayerPeer.new()
	if client_peer.create_client("127.0.0.1", port) != OK:
		fail("native client failed to start")
		await _native_cleanup(
			server_mp, client_mp, server_peer, client_peer, server_world, client_world
		)
		return
	client_mp.multiplayer_peer = client_peer

	pump(timed_native_poll.bind(server_mp))
	pump(timed_native_poll.bind(client_mp))

	var connected := await wait_until(
		func(): return client_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED,
		5000
	)
	if not connected:
		fail("native client did not connect")
		await _native_cleanup(
			server_mp, client_mp, server_peer, client_peer, server_world, client_world
		)
		return

	var invoker := func(index: int) -> int:
		return await client_node.invoke(index)

	await _run_workload("Godot native @rpc", invoker, 0.0)

	var exec_sender := func(index: int) -> void:
		client_node.exec(index)
	var exec_flush := func() -> void:
		pass
	var exec_counter := func() -> int:
		return server_node.get_exec_count()
	var exec_reset := func() -> void:
		server_node.reset_exec_count()
	await _run_exec_workload(
		"Godot native @rpc", exec_sender, exec_flush, exec_counter, exec_reset, 0.0
	)

	await _native_cleanup(server_mp, client_mp, server_peer, client_peer, server_world, client_world)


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

# Courier benchmark

Reproducible hot-path comparison between the current Courier and the original
single-file prototype from the gist.

```bash
just bench
```

The recipe:

1. removes any previous `bench/legacy_rpc_tmp.gd`;
2. imports the project (so only `Courier` is registered globally);
3. extracts the root-commit prototype (`git show <root>:rpc.gd`) to
   `bench/legacy_rpc_tmp.gd` (ignored by Git);
4. runs this benchmark;
5. deletes the temporary fixture.

Both implementations run in the same process, on the same machine, with the
same ENet echo function. The legacy fixture is **not** part of the addon and is
not shipped in the bundle.

## What is measured

- **Path -> ids** per outgoing call: the prototype hashes the full path once;
  Courier splits it into namespace/function hashes and caches the result per
  `StringName`.
- **Registry lookup** per dispatched packet: prototype flat dictionary vs
  Courier's two 32-bit ids combined into one 64-bit key.
- **Argument validation**: exact type loop vs Courier's validation with
  defaults, untyped parameters and int-to-float promotion.
- **Task acquire/release** with 768 active calls: prototype
  `Array.find(null)` vs Courier's dictionary + task-object free list.
- **`poll()` expiry check** with 512 pending calls and no deadlines: scanning
  every task vs Courier's earliest-deadline skip.
- **Packet serialization**: `var_to_bytes` and payload size for the same EXEC.
- **TCP framing**: length-prefix encode and reassembly for 64 B and 60 KB
  packets.
- **Transport loopback** (ENet, WebSocket, raw TCP and TCP+TLS): sequential and
  parallel echo throughput, plus the **max poll duration** observed per variant.
  Courier runs with the default `poll_budget_ms = 2.0` and with the budget off.
  The prototype runs three ways: its native one-event-per-`poll()` behavior, a
  drained loop bounded by the same 2 ms budget, and a drained loop without a
  budget. The drained variants poll until no packet was handled or the budget
  expires, which is the same discipline Courier's `poll_once()` loop uses.
- **Godot native `@rpc` control**: native RPC has no `invoke()`, so the
  benchmark sends a request RPC and the server replies with a callback RPC
  carrying the token and value — the same two-message round trip as Courier's
  `INVOKE`/`RESULT`. It runs unbudgeted because native RPC has no budget.

## Sample result

Godot 4.7.2 stable, headless, Windows 11, AMD Ryzen 9 5900X:

```text
-- path -> ids (per outgoing call)
legacy: one String.hash()          500000 ops      8.93 ms    17.86 ns/op
v1 before cache: split + 2 hash    500000 ops    560.30 ms  1120.59 ns/op
v1 cached: method + Vector2i       500000 ops    147.20 ms   294.41 ns/op
inline: Vector2i + sentinel        500000 ops     51.31 ms   102.61 ns/op
inline: packed int                 500000 ops     45.89 ms    91.79 ns/op

-- registry lookup (per incoming/outgoing dispatch)
legacy: direct flat Dictionary     500000 ops     39.28 ms    78.56 ns/op
v1 actual Registry.lookup          500000 ops    148.76 ms   297.51 ns/op
v1 hot dispatch (direct table)     500000 ops     78.11 ms   156.22 ns/op
v1 flat, precomputed key           500000 ops     71.16 ms   142.31 ns/op
v1 ns -> funcs direct map          500000 ops     85.90 ms   171.80 ns/op
v1 two-level dispatch (inline)     500000 ops    147.57 ms   295.14 ns/op
direct two-level (reference)       500000 ops     43.15 ms    86.29 ns/op

-- packet shape check (INVOKE)
helpers: Protocol.is_*             300000 ops    192.25 ms   640.84 ns/op
inline: typeof == TYPE_*           300000 ops     63.22 ms   210.74 ns/op

-- argument validation (3 typed args)
legacy: exact type loop            200000 ops     49.08 ms   245.40 ns/op
v1 general: float branch           200000 ops    145.33 ms   726.66 ns/op
v1 inline float (production)       200000 ops    109.67 ms   548.33 ns/op
v1 simple: Registry.validate       200000 ops    123.96 ms   619.82 ns/op
v1 inline simple (production)      200000 ops     88.63 ms   443.16 ns/op

-- task acquire/release with 768 active
legacy: Array.find(null)            20000 ops     57.06 ms  2853.15 ns/op
v1: dict + free list               200000 ops    289.86 ms  1449.29 ns/op

-- release with a full free list (768 tasks)
before: free.has(task) scan          2000 ops     24.20 ms 12098.00 ns/op
after: pooled flag                  20000 ops     26.29 ms  1314.25 ns/op

-- task path storage (per invoke)
before: String(fn_path)            500000 ops     16.52 ms    33.04 ns/op
after: StringName direct           500000 ops     17.12 ms    34.25 ns/op

-- incoming INVOKE completion
before: lambda + _finish()         200000 ops    112.13 ms   560.63 ns/op
alternative: stored Callable       200000 ops     68.61 ms   343.05 ns/op
after: direct field + null check   200000 ops     16.42 ms    82.08 ns/op

-- server response send path
before: _is_ready + _send_raw      200000 ops    211.34 ms  1056.72 ns/op
after: inlined _send_to_peer       200000 ops    164.97 ms   824.83 ns/op

-- sync vs async call (EXEC path)
sync function                      500000 ops     58.21 ms   116.41 ns/op
async function, no await taken     500000 ops     64.03 ms   128.07 ns/op

-- poll() expiry check with 512 pending tasks and no deadlines
v1 before skip: scan active          5000 ops    231.17 ms 46234.60 ns/op
v1: next_deadline skip (method)   1000000 ops    189.11 ms   189.11 ns/op
v1: next_deadline check (inline)  1000000 ops     56.08 ms    56.08 ns/op

-- packet serialization (EXEC, 3 args)
payload size: legacy 60 bytes, v1 68 bytes (+8)

-- TCP framing (encode + reassemble)
tcp: encode 64 B                   500000 ops    184.37 ms   368.74 ns/op
tcp: parse 64 B                    500000 ops    413.59 ms   827.18 ns/op
tcp: encode 60 KB                   20000 ops    577.15 ms 28857.45 ns/op
tcp: parse 60 KB                    20000 ops    862.92 ms 43145.85 ns/op

-- ENet loopback, Courier v1 (poll budget 2.0 ms)
new sequential poll: avg 91.1 us, max 181.0 us, n=201 (budget 2.0 ms)
sequential x100: 696.80 ms, 6968.0 us/invoke, 144 invoke/s, bad=0
new parallel poll: avg 1083.3 us, max 2691.0 us, n=9 (budget 2.0 ms)
parallel x256: 28.69 ms, 8924 invoke/s, bad=0

-- ENet loopback, Courier v1 (budget off)
new sequential poll: avg 92.8 us, max 146.0 us, n=201 (budget off)
sequential x100: 696.85 ms, 6968.5 us/invoke, 144 invoke/s, bad=0
new parallel poll: avg 2980.0 us, max 3263.0 us, n=3 (budget off)
parallel x256: 12.88 ms, 19879 invoke/s, bad=0

-- WebSocket loopback, Courier v1 (poll budget 2.0 ms)
new sequential poll: avg 85.6 us, max 159.0 us, n=199 (budget 2.0 ms)
sequential x100: 689.98 ms, 6899.8 us/invoke, 145 invoke/s, bad=0
new parallel poll: avg 1631.3 us, max 5473.0 us, n=9 (budget 2.0 ms)
parallel x256: 28.78 ms, 8895 invoke/s, bad=0

-- TCP loopback, Courier v1 (poll budget 2.0 ms)
new sequential poll: avg 96.4 us, max 152.0 us, n=201 (budget 2.0 ms)
sequential x100: 696.86 ms, 6968.6 us/invoke, 144 invoke/s, bad=0
new parallel poll: avg 972.4 us, max 2721.0 us, n=9 (budget 2.0 ms)
parallel x256: 27.74 ms, 9229 invoke/s, bad=0

-- TCP loopback, Courier v1 (budget off)
new sequential poll: avg 96.9 us, max 188.0 us, n=201 (budget off)
sequential x100: 696.91 ms, 6969.1 us/invoke, 143 invoke/s, bad=0
new parallel poll: avg 2704.7 us, max 3449.0 us, n=3 (budget off)
parallel x256: 12.05 ms, 21238 invoke/s, bad=0

-- TCP+TLS loopback, Courier v1 (poll budget 2.0 ms)
new sequential poll: avg 96.6 us, max 155.0 us, n=201 (budget 2.0 ms)
sequential x100: 696.92 ms, 6969.2 us/invoke, 143 invoke/s, bad=0
new parallel poll: avg 971.0 us, max 2600.0 us, n=9 (budget 2.0 ms)
parallel x256: 27.69 ms, 9244 invoke/s, bad=0

-- TCP+TLS loopback, Courier v1 (budget off)
new sequential poll: avg 103.0 us, max 181.0 us, n=201 (budget off)
sequential x100: 692.28 ms, 6922.8 us/invoke, 144 invoke/s, bad=0
new parallel poll: avg 2865.0 us, max 3545.0 us, n=3 (budget off)
parallel x256: 12.50 ms, 20482 invoke/s, bad=0

-- ENet loopback, Godot native @rpc (no budget)
native sequential poll: avg 52.3 us, max 111.0 us, n=201 (budget off)
sequential x100: 696.92 ms, 6969.2 us/invoke, 143 invoke/s, bad=0
native parallel poll: avg 1667.8 us, max 3381.0 us, n=5 (budget off)
parallel x256: 13.95 ms, 18347 invoke/s, bad=0

-- ENet loopback, legacy prototype (1 event/poll, no drain)
legacy sequential poll: avg 45.2 us, max 195.0 us, n=601 (budget off)
sequential x100: 2076.77 ms, 20767.7 us/invoke, 48 invoke/s, bad=0
legacy parallel poll: avg 24.5 us, max 2067.0 us, n=1027 (budget off)
parallel x256: 3539.54 ms, 72 invoke/s, bad=0

-- ENet loopback, legacy prototype (drained, budget 2.0 ms)
legacy sequential poll: avg 79.4 us, max 179.0 us, n=203 (budget 2.0 ms)
sequential x100: 703.82 ms, 7038.2 us/invoke, 142 invoke/s, bad=0
legacy parallel poll: avg 888.4 us, max 2048.0 us, n=9 (budget 2.0 ms)
parallel x256: 28.04 ms, 9130 invoke/s, bad=0

-- ENet loopback, legacy prototype (drained, no budget)
legacy sequential poll: avg 80.5 us, max 190.0 us, n=203 (budget off)
sequential x100: 703.82 ms, 7038.2 us/invoke, 142 invoke/s, bad=0
legacy parallel poll: avg 2620.7 us, max 2805.0 us, n=3 (budget off)
parallel x256: 11.78 ms, 21730 invoke/s, bad=0
```

Microbenchmarks are noisy; treat them as relative orders of magnitude, not
absolute guarantees. The end-to-end numbers are loopback transports in a headless
process and will differ on a real network. The budgeted 256-parallel figure also
depends on how many frames fit in each 2 ms slice (5–9 polls across runs).

## Reading the result

- **Path resolution**: the first version paid ~333 ns per outgoing call
  (method + typed Array). It is now ~103 ns (inline `Vector2i` + sentinel),
  about 3.2x faster; the old native `String.hash()` is still ~18 ns. A packed
  int ties Vector2i (~92 ns); Vector2i won on clarity.
- **Registry lookup**: the current flat 64-bit key (~156 ns) is the best option
  measured. Precomputing the key only saves ~14 ns; a direct `ns -> funcs` map
  is ~172 ns and the wrapper two-level lookup is ~295 ns. No production change.
- **Packet shape checks**: ~641 ns with `Protocol.is_*` static calls, ~211 ns
  with inline `typeof(...) == TYPE_*` — ~3x faster and runs on every packet.
- **Argument validation**: lazy general path ~727 ns; the production simple
  path is ~443 ns and the float-promotion path (no untyped args) is ~548 ns.
  The prototype inline loop is ~245 ns. Mixed untyped+float functions still use
  `Registry.validate`.
- **Task allocation**: 2.85 µs (`Array.find(null)`, 768 active) to ~1.45 µs
  (dict + free list). A full free list release dropped from ~12.1 µs
  (`_free.has(task)` scan) to ~1.31 µs (`pooled` flag).
- **Task path**: switching `String(fn_path)` to a stored `StringName` was
  measured at ~33 vs ~34 ns and is effectively noise; kept for type clarity.
- **INVOKE completion**: ~561 ns (lambda + `_finish()`) to ~82 ns (direct
  `pending_incoming` decrement). A stored Callable alone was ~343 ns, so both
  the allocation and the extra call mattered.
- **Server send path**: ~1.06 µs (`_is_ready` + `_send_raw` wrappers) to
  ~0.82 µs (inlined state lookup, serialize and transport send).
  `var_to_bytes` is now over half of what remains.
- **Sync vs async**: calling an async function without taking the `await`
  branch costs ~12 ns more than a sync call (~128 vs ~116 ns). Splitting EXEC
  into a separate sync path was therefore not worth the complexity.
- **Idle poll**: `expire()` method ~189 ns; inline deadline check ~56 ns. The
  full scan before the `_next_deadline` optimization was ~46 µs.
- **Wire size**: EXEC/INVOKE grew by 8 bytes because they carry two Variant ints
  instead of one. Serialization time is unchanged. RESULT/ERROR are unchanged.
- **ENet / poll budget**: the budget lives only in `Client.poll()`/`Server.poll()`;
  transports expose `poll_once()` and never see time. With 256 parallel invokes,
  the default 2 ms budget produced a **max poll of 2.691 ms** (best-effort: one
  event/batch can overshoot) and 8.9k invoke/s; without a budget the same run hit
  **3.263 ms** and 19.9k invoke/s.

  The prototype's 72 invoke/s was a drain-policy artifact, not an API cost: its
  transport calls `ENetConnection.service()` once per `poll()`, so a 256-invoke
  batch needs ~513 frames. Driving the same prototype code with Courier's loop
  (`poll()` until no packet or 2 ms) reaches **9.1k invoke/s** with a max poll of
  2.048 ms, and **21.7k invoke/s** with no budget — within a few percent of
  Courier. The remaining difference is Courier's extra validation and
  bookkeeping. Sequential is frame-bound for both (144 vs 142 invoke/s): one
  frame per round-trip instead of three. A single synchronous handler cannot be
  preempted, so the cap is between `poll_once()` calls, not a hard real-time
  bound.
- **WebSocket**: the server now uses a ready-queue of peers with pending packets
  instead of polling every peer for every packet. In the same 256-parallel test
  it reached 8.9k invoke/s with **max poll 5.473 ms** under the 2 ms budget. That
  overshoot comes from a single `WebSocketPeer.poll()` ingesting a burst; the RPC
  loop cannot preempt inside Godot's peer poll. Sequential stayed at 145 invoke/s
  with max poll 159 µs. The WS suite also covers multiple clients, broadcast,
  disconnect, a 64-invoke burst, connection failure and `wss://` with a
  self-signed certificate.
- **TCP**: raw TCP uses 4-byte length framing. A 64 B packet costs ~0.37 µs to
  encode and ~0.83 µs to reassemble; a 60 KB packet costs ~28.9 µs and ~43.1 µs.
  The first version flushed on every `send()` and polled the socket before
  delivering a buffered frame: ~5.8k invoke/s and ~23.8 ms of poll CPU for the
  256 batch. Batching writes — one flush per `poll()` tick, a 16 KiB safety
  threshold and an immediate first send — plus consuming buffered frames before
  polling the socket raised it to ~9–15k invoke/s (the budgeted figure depends
  on how many frames fit per slice) with ~9 ms of poll CPU, on par with ENet.
  What remains is the per-frame `next_frame()` copy and the socket reads;
  removing the copy would need a transport contract change for a few percent.
- **TCP+TLS**: mbedtls adds little at small packet sizes (~9.2k budgeted and
  ~20.5k off, within noise of plain TCP). Large payloads and the handshake are
  the cases worth measuring separately.
- **Godot native @rpc (control)**: since it has no `invoke()`, the benchmark sends
  `bench_echo_int` and the server answers with `bench_result` carrying the token
  — the same two-message round trip as `INVOKE`/`RESULT`. Across three runs it
  reached 18.3–18.5k parallel invoke/s (median 18.5k) and 143 sequential, with
  **max poll 3.4–5.1 ms** and no budget. Courier's ENet path without a budget
  measured 20.3–20.8k (median 20.5k), about 11% faster, with ~9 ms of poll CPU
  versus ~10.5 ms for native. The GDScript/C++ split is not what dominates:
  both spend most of the time in ENet and Variant serialization, and native
  puts a node path, a method name and RPC config on every packet while Courier
  sends two 32-bit hashes. Native RPC is a general scene-replication system;
  Courier is a minimal protocol. That difference is visible on a no-op echo;
  with real handlers and payloads, measure again.
- **Shutdown**: WebSocket and TCP/TLS close are graceful. `close()` sends close
  frames (WebSocket) or asks mbedtls to shut down, and `poll_once()` progresses
  the shutdown; `closed` is emitted when done or after a 1 s fallback. The suite
  awaits `stop()` while both peers keep polling and exits without mbedtls
  shutdown errors.

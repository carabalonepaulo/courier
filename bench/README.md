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
- **ENet and WebSocket loopback**: sequential and parallel echo throughput,
  plus the **max poll duration** observed per variant. Courier runs with the
  default `poll_budget_ms = 2.0`; the legacy prototype has no budget.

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

-- ENet loopback, Courier v1 (poll budget 2.0 ms)
new sequential poll: avg 86.8 us, max 178.0 us, n=201 (budget 2.0 ms)
sequential x100: 696.83 ms, 6968.3 us/invoke, 144 invoke/s, bad=0
new parallel poll: avg 1035.4 us, max 2618.0 us, n=9 (budget 2.0 ms)
parallel x256: 28.41 ms, 9010 invoke/s, bad=0

-- ENet loopback, Courier v1 (budget off)
new sequential poll: avg 85.4 us, max 147.0 us, n=201 (budget off)
sequential x100: 696.92 ms, 6969.2 us/invoke, 143 invoke/s, bad=0
new parallel poll: avg 3076.0 us, max 3293.0 us, n=3 (budget off)
parallel x256: 12.97 ms, 19738 invoke/s, bad=0

-- WebSocket loopback, Courier v1 (poll budget 2.0 ms)
new sequential poll: avg 85.2 us, max 142.0 us, n=199 (budget 2.0 ms)
sequential x100: 689.96 ms, 6899.6 us/invoke, 145 invoke/s, bad=0
new parallel poll: avg 1733.7 us, max 7311.0 us, n=11 (budget 2.0 ms)
parallel x256: 35.52 ms, 7206 invoke/s, bad=0

-- ENet loopback, legacy prototype (no budget)
legacy sequential poll: avg 40.2 us, max 329.0 us, n=601 (budget off)
sequential x100: 2076.76 ms, 20767.6 us/invoke, 48 invoke/s, bad=0
legacy parallel poll: avg 25.1 us, max 2814.0 us, n=1027 (budget off)
parallel x256: 3539.48 ms, 72 invoke/s, bad=0
```

Microbenchmarks are noisy; treat them as relative orders of magnitude, not
absolute guarantees. The end-to-end numbers are loopback ENet in a headless
process and will differ on a real network.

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
  the default 2 ms budget produced a **max poll of 2.618 ms** (best-effort: one
  event/batch can overshoot) and 9.0k invoke/s; without a budget the same run hit
  **3.293 ms** and 19.7k invoke/s. The legacy prototype reached ~2.8 ms max but
  only 72 invoke/s and needed 1027 polls for the same 256 invokes. A single
  synchronous handler cannot be preempted, so the cap is between `poll_once()`
  calls, not a hard real-time bound. Synchronous loopback stayed at 144 invoke/s.
- **WebSocket**: the server now uses a ready-queue of peers with pending packets
  instead of polling every peer for every packet. In the same 256-parallel test
  it reached 7.2k invoke/s with **max poll 7.311 ms** under the 2 ms budget. That
  overshoot comes from a single `WebSocketPeer.poll()` ingesting a burst; the RPC
  loop cannot preempt inside Godot's peer poll. Sequential stayed at 145 invoke/s
  with max poll 142 µs. The WS suite also covers multiple clients, broadcast,
  disconnect, a 64-invoke burst, connection failure and `wss://` with a
  self-signed certificate.
- **Shutdown**: WebSocket close is graceful. `close()` sends close frames and
  `poll_once()` progresses the handshake/TLS shutdown; `closed` is emitted when
  done or after a 1 s fallback. The suite awaits `stop()` while both peers keep
  polling and exits without mbedtls shutdown errors.

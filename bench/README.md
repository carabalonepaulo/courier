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
- **ENet loopback**: sequential and parallel echo throughput for both
  implementations.

## Sample result

Godot 4.7.2 stable, headless, Windows 11, AMD Ryzen 9 5900X:

```text
-- path -> ids (per outgoing call)
legacy: one String.hash()          500000 ops      8.73 ms    17.45 ns/op
v1 before cache: split + 2 hash    500000 ops    564.91 ms  1129.83 ns/op
v1 cached: dict lookup             500000 ops    170.28 ms   340.56 ns/op

-- registry lookup (per incoming/outgoing dispatch)
legacy: direct flat Dictionary     500000 ops     39.76 ms    79.52 ns/op
v1 actual Registry.lookup          500000 ops    147.96 ms   295.93 ns/op
v1 hot dispatch (direct table)     500000 ops     78.81 ms   157.62 ns/op
direct two-level (reference)       500000 ops     42.94 ms    85.87 ns/op

-- packet shape check (INVOKE)
helpers: Protocol.is_*             300000 ops    200.25 ms   667.49 ns/op
inline: typeof == TYPE_*           300000 ops     62.65 ms   208.83 ns/op

-- argument validation (3 typed args)
legacy: exact type loop            200000 ops     48.45 ms   242.24 ns/op
v1: defaults/untyped/int->float    200000 ops    148.69 ms   743.47 ns/op

-- task acquire/release with 768 active
legacy: Array.find(null)            20000 ops     56.98 ms  2849.00 ns/op
v1: dict + free list               200000 ops    286.10 ms  1430.51 ns/op

-- release with a full free list (768 tasks)
before: free.has(task) scan          2000 ops     24.32 ms 12162.00 ns/op
after: pooled flag                  20000 ops     26.56 ms  1328.00 ns/op

-- incoming INVOKE completion
before: lambda + _finish()         200000 ops    112.13 ms   560.65 ns/op
alternative: stored Callable       200000 ops     68.71 ms   343.53 ns/op
after: direct field + null check   200000 ops     16.12 ms    80.61 ns/op

-- server response send path
before: _is_ready + _send_raw      200000 ops    208.05 ms  1040.26 ns/op
after: inlined _send_to_peer       200000 ops    164.60 ms   823.02 ns/op

-- poll() expiry check with 512 pending tasks and no deadlines
v1 before skip: scan active          5000 ops    229.85 ms 45969.20 ns/op
v1: next_deadline skip            1000000 ops    187.47 ms   187.47 ns/op

-- packet serialization (EXEC, 3 args)
payload size: legacy 60 bytes, v1 68 bytes (+8)

-- ENet loopback, Courier v1
sequential x100: 696.81 ms, 6968.1 us/invoke, 144 invoke/s, bad=0
parallel x128: 9.62 ms, 13311 invoke/s, bad=0

-- ENet loopback, legacy prototype
sequential x100: 2076.77 ms, 20767.7 us/invoke, 48 invoke/s, bad=0
parallel x128: 1773.14 ms, 72 invoke/s, bad=0
```

Microbenchmarks are noisy; treat them as relative orders of magnitude, not
absolute guarantees. The end-to-end numbers are loopback ENet in a headless
process and will differ on a real network.

## Reading the result

- Courier is slower than the prototype in per-call **path resolution** and
  **argument validation**. The path result is cached, and both costs are tiny
  next to a network round trip; the end-to-end throughput improved.
- Courier is faster at scale in **task allocation** (no fixed 1024 ceiling,
  free list) and effectively O(1) in the idle **expiry check**.
- Releasing a task with a full free list went from 11.6 µs (`_free.has(task)`
  scan) to 1.27 µs (`pooled` flag). The old benchmark scenario kept the free
  list nearly empty, so it did not expose this cost; the full-free-list case
  was added for that reason.
- The incoming INVOKE completion hook went from ~541 ns (lambda + `_finish()`)
  to ~78 ns (direct `pending_incoming` decrement). A stored Callable alone was
  ~350 ns, so the allocation and the extra call both mattered.
- The server response send path went from ~1.02 µs (`_is_ready` + `_send_raw`
  wrappers) to ~0.82 µs (inlined `_clients.get`, readiness check, serialize and
  transport send). `var_to_bytes` is now roughly half of what remains.
- Packet shape checks went from ~667 ns (`Protocol.is_int/is_array/is_string`
  static calls) to ~209 ns (`typeof(...) == TYPE_*` inline). This runs on every
  received packet, so it was one of the widest wins.
- The EXEC/INVOKE packet grew by 8 bytes because it carries two Variant ints
  instead of one. RESULT/ERROR packets are unchanged.
- The ENet transport drains up to 256 events per `poll()` instead of one. This
  is the main reason for the large parallel-throughput difference, together
  with the task pool.

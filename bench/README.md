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
legacy: one String.hash()          500000 ops      9.23 ms    18.45 ns/op
v1 before cache: split + 2 hash    500000 ops    573.19 ms  1146.39 ns/op
v1 cached: dict lookup             500000 ops    167.59 ms   335.17 ns/op

-- registry lookup (per incoming/outgoing dispatch)
legacy: direct flat Dictionary     500000 ops     41.03 ms    82.07 ns/op
v1 actual Registry.lookup          500000 ops    153.09 ms   306.17 ns/op
v1 hot dispatch (direct table)     500000 ops     80.23 ms   160.45 ns/op
direct two-level (reference)       500000 ops     43.31 ms    86.63 ns/op

-- packet shape check (INVOKE)
helpers: Protocol.is_*             300000 ops    192.31 ms   641.05 ns/op
inline: typeof == TYPE_*           300000 ops     65.10 ms   216.99 ns/op

-- argument validation (3 typed args)
legacy: exact type loop            200000 ops     49.98 ms   249.90 ns/op
v1 general: float branch           200000 ops    151.66 ms   758.29 ns/op
v1 simple: Registry.validate       200000 ops    126.76 ms   633.79 ns/op
v1 simple: inline dispatch         200000 ops     89.03 ms   445.14 ns/op

-- task acquire/release with 768 active
legacy: Array.find(null)            20000 ops     57.58 ms  2879.05 ns/op
v1: dict + free list               200000 ops    293.45 ms  1467.23 ns/op

-- release with a full free list (768 tasks)
before: free.has(task) scan          2000 ops     24.96 ms 12479.00 ns/op
after: pooled flag                  20000 ops     26.82 ms  1341.20 ns/op

-- incoming INVOKE completion
before: lambda + _finish()         200000 ops    113.96 ms   569.80 ns/op
alternative: stored Callable       200000 ops     68.37 ms   341.87 ns/op
after: direct field + null check   200000 ops     16.02 ms    80.09 ns/op

-- server response send path
before: _is_ready + _send_raw      200000 ops    212.89 ms  1064.44 ns/op
after: inlined _send_to_peer       200000 ops    167.79 ms   838.98 ns/op

-- poll() expiry check with 512 pending tasks and no deadlines
v1 before skip: scan active          5000 ops    232.23 ms 46445.40 ns/op
v1: next_deadline skip            1000000 ops    190.92 ms   190.92 ns/op

-- packet serialization (EXEC, 3 args)
payload size: legacy 60 bytes, v1 68 bytes (+8)

-- ENet loopback, Courier v1
sequential x100: 696.76 ms, 6967.6 us/invoke, 144 invoke/s, bad=0
parallel x128: 9.51 ms, 13464 invoke/s, bad=0

-- ENet loopback, legacy prototype
sequential x100: 2076.77 ms, 20767.7 us/invoke, 48 invoke/s, bad=0
parallel x128: 1773.19 ms, 72 invoke/s, bad=0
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
- Argument validation for fully typed functions went from ~743 ns to ~445 ns
  through an inlined `simple` fast path in the dispatch. `Registry.validate`
  alone is ~634 ns; the general path (float promotion/untyped) is still ~758 ns
  because it keeps the extra branches.
- The EXEC/INVOKE packet grew by 8 bytes because it carries two Variant ints
  instead of one. RESULT/ERROR packets are unchanged.
- The ENet transport drains up to 256 events per `poll()` instead of one. This
  is the main reason for the large parallel-throughput difference, together
  with the task pool.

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
legacy: one String.hash()          500000 ops      8.91 ms    17.82 ns/op
v1 before cache: split + 2 hash    500000 ops    566.91 ms  1133.81 ns/op
v1 cached: dict lookup             500000 ops    163.22 ms   326.43 ns/op

-- registry lookup (per incoming/outgoing dispatch)
legacy: direct flat Dictionary     500000 ops     40.33 ms    80.65 ns/op
v1 actual Registry.lookup          500000 ops    150.26 ms   300.51 ns/op
v1 hot dispatch (direct table)     500000 ops     78.42 ms   156.84 ns/op
direct two-level (reference)       500000 ops     43.06 ms    86.13 ns/op

-- argument validation (3 typed args)
legacy: exact type loop            200000 ops     49.42 ms   247.10 ns/op
v1: defaults/untyped/int->float    200000 ops    155.53 ms   777.65 ns/op

-- task acquire/release with 768 active
legacy: Array.find(null)            20000 ops     57.38 ms  2868.95 ns/op
v1: dict + free list               200000 ops    300.14 ms  1500.70 ns/op

-- release with a full free list (768 tasks)
before: free.has(task) scan          2000 ops     24.41 ms 12207.00 ns/op
after: pooled flag                  20000 ops     27.45 ms  1372.70 ns/op

-- poll() expiry check with 512 pending tasks and no deadlines
v1 before skip: scan active          5000 ops    236.60 ms 47319.80 ns/op
v1: next_deadline skip            1000000 ops    188.26 ms   188.26 ns/op

-- packet serialization (EXEC, 3 args)
payload size: legacy 60 bytes, v1 68 bytes (+8)

-- ENet loopback, Courier v1
sequential x100: 696.76 ms, 6967.6 us/invoke, 144 invoke/s, bad=0
parallel x128: 10.14 ms, 12625 invoke/s, bad=0

-- ENet loopback, legacy prototype
sequential x100: 2076.74 ms, 20767.4 us/invoke, 48 invoke/s, bad=0
parallel x128: 1773.15 ms, 72 invoke/s, bad=0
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
- Releasing a task with a full free list went from 12.2 µs (`_free.has(task)`
  scan) to 1.37 µs (`pooled` flag). The old benchmark scenario kept the free
  list nearly empty, so it did not expose this cost; the full-free-list case
  was added for that reason.
- The EXEC/INVOKE packet grew by 8 bytes because it carries two Variant ints
  instead of one. RESULT/ERROR packets are unchanged.
- The ENet transport drains up to 256 events per `poll()` instead of one. This
  is the main reason for the large parallel-throughput difference, together
  with the task pool.

# Courier benchmark

End-to-end comparison between Courier and Godot's native `@rpc`, both over ENet
on localhost. The workload echoes one `int`:

- **`invoke`**: request + result (round trip);
- **`exec`**: one-way request only.

Native RPC has no `invoke()`, so the benchmark sends a request RPC and the
server answers with a callback RPC carrying the token — the same two-message
round trip as Courier's `INVOKE`/`RESULT`. For `exec`, native sends a one-way
`rpc_id`; both sides observe completion through a server-side counter.

## Running

```bash
just bench
```

The recipe imports the project and runs `bench/bench.gd`; `GODOT` must point to
Godot 4.7+ if `godot` is not in `PATH`. Results are written to
`bench/last_run.log` (ignored by Git).

## What is measured

- **Courier + ENet**, with the default 2 ms budget and with the budget off;
- **Courier + TCP**, budget off (the remaining transports are covered by tests);
- **Godot native `@rpc`**, which has no budget.

Each scenario runs 100 sequential and 256 parallel calls, for both `invoke` and
`exec`, and reports throughput plus poll stats (`avg`, `max`, `n`). After an
`exec` burst the benchmark flushes the Courier transport explicitly, so the
single-process pump order does not add a frame.

## Sample result

Godot 4.7.2, headless, Windows 11, Ryzen 9 5900X:

```text
-- Courier ENet, 2 ms budget
sequential x100: 144 invoke/s
parallel x256: 16447 invoke/s, max poll 3.106 ms
exec parallel x256: 30139 exec/s
-- Courier ENet, no budget
parallel x256: 20961 invoke/s, max poll 3.064 ms
exec parallel x256: 29806 exec/s
-- Courier TCP, no budget
parallel x256: 21704 invoke/s, max poll 2.865 ms
exec parallel x256: 29599 exec/s
-- Godot native @rpc
parallel x256: 18485 invoke/s, max poll 4.156 ms
exec parallel x256: 32529 exec/s
```

Sequential is frame-bound for every variant (~143–146/s). The budgeted `invoke`
figure varies between runs (about 9k–16k) depending on how many frames fit in
each 2 ms slice; the max poll is the meaningful limit there.

## Reading the result

- **`invoke`**: unbudgeted Courier and native are in the same class (~21k vs
  ~18.5k invoke/s here). Both spend most of the time in ENet and Variant
  serialization. Native RPC also carries a node path and method name per packet,
  while Courier sends two 32-bit hashes — a protocol difference, not a
  GDScript-vs-C++ result.
- **`exec`**: removing the result packet roughly doubles the burst throughput
  (~30k vs ~16k `invoke/s`). Courier and native stay in the same class
  (~30k vs ~32.5k exec/s); sequential is one frame per exec for both (~145/s).
- **Budget**: the 2 ms budget deliberately trades throughput for frame-time
  control. Native RPC has no equivalent; its max poll was 4.2 ms here.
- These are loopback numbers for a one-int echo. Real networks, larger payloads
  and real handlers will move the absolute numbers.

# Courier

[![Godot](https://img.shields.io/badge/Godot-4.7%2B-478cbf)](https://godotengine.org)

Scene-tree-free, transport-agnostic RPC for Godot, written in pure GDScript.
Courier is made of `RefCounted` objects: no nodes, no node paths, no `@rpc`, no
editor plugin. Poll it from wherever your game loop lives.

## Provenance

Courier is an **AI-assisted port** of the original hand-written
[`rpc.gd` library](https://gist.github.com/carabalonepaulo/5e81b290eb978d5e577ce4baf41961cf)
by carabalonepaulo. The first commit in this repository is that single-file
prototype; the addon is the rewritten, hardened version.

The full user guide, API reference, transport docs and security notes live in
[`addons/courier/README.md`](addons/courier/README.md).

## Performance

On a synthetic loopback benchmark (256 parallel invokes, Godot 4.7.2), Courier
sustains about the same throughput as Godot's native `@rpc`, while offering a
poll budget, validation and timeouts that native RPC does not:

| | sequential | parallel x256 |
| --- | --- | --- |
| Courier + ENet, no budget | 144 invoke/s | ~20.5k invoke/s |
| Courier + ENet, 2 ms budget | 144 invoke/s | ~9k invoke/s |
| Courier + TCP, no budget | 144 invoke/s | ~21k invoke/s |
| Godot native `@rpc` | 143 invoke/s | ~18.5k invoke/s |

Native `@rpc` has no `invoke()`, so the benchmark adds a callback RPC carrying
the result — the same round trip as `INVOKE`/`RESULT`. It also has no poll
budget: its max poll was 3.4–5.1 ms, versus ~2.7 ms for Courier's best-effort
2 ms budget. These are loopback numbers for an `int` echo; real networks and
payloads will differ. The same benchmark also covers one-way `exec` (~30k
exec/s for Courier vs ~32.5k for native). See
[`bench/README.md`](bench/README.md) for methodology and the native comparison.

## License

MIT. See [LICENSE](LICENSE).

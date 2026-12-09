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

## License

MIT. See [LICENSE](LICENSE).

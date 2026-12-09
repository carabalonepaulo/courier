# Courier

[![Godot](https://img.shields.io/badge/Godot-4.7%2B-478cbf)](https://godotengine.org)

Scene-tree-free, transport-agnostic RPC for Godot, written in pure GDScript.
Courier is made of `RefCounted` objects: no nodes, no node paths, no `@rpc`, no
editor plugin. Poll it from wherever your game loop lives.

The full user guide, API reference, transport docs and security notes live in
[`addons/courier/README.md`](addons/courier/README.md).

## What is in this repository

```text
addons/courier/     the addon (runtime, examples, README, LICENSE)
tests/              headless test suite (not part of the addon bundle)
tools/build.gd      builds dist/courier-<version>.zip
justfile            development commands
project.godot       development project
```

The addon source is already laid out exactly as it ships, so the bundle is simply
`addons/courier/` zipped with its parent `addons/` directory.

## Development

Requires Godot **4.7+** and [just](https://github.com/casey/just). If your Godot
binary is not named `godot` in `PATH`, set the `GODOT` environment variable:

```powershell
$env:GODOT = "C:\path\to\Godot_v4.7.2-stable_win64.exe"
just test
```

```bash
export GODOT=/path/to/godot
just test
```

Recipes:

| Command | Description |
| --- | --- |
| `just import` | Generate `.godot/` and register the `Courier` global class. |
| `just test` | Run the headless suite (ENet, WebSocket, limits, security). |
| `just build` | Build `dist/courier-<version>.zip` for the Asset Library. |
| `just bench` | Compare the hot path with the original gist prototype. |
| `just check` | Run tests and build the zip. |
| `just clean` | Remove `.godot/` and `dist/`. |

The first commit in this repository is the original single-file prototype from
the gist; the current code is the v1 rewrite.

Godot's generated `.uid` sidecars are ignored by Git and excluded from the
bundle.

## Performance

`just bench` compares Courier's hot path with the original prototype using the
same process and the same ENet echo function. See
[`bench/README.md`](bench/README.md) for the methodology and a sample result.

## License

MIT. See [LICENSE](LICENSE).

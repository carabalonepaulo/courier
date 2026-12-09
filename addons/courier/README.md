# Courier

Scene-tree-free, transport-agnostic RPC for **Godot 4.7+**, written in pure GDScript.

Courier is a small library made of `RefCounted` objects. It never touches the scene
tree, node paths, or Godot's built-in `@rpc` system. You call `poll()` whenever you
want, so it works equally well in a normal game, a dedicated server, a tool script,
or a headless test.

```gdscript
extends Node

## Self-contained Courier demo: a server and a client in the same scene.
##
## Create a Node, attach this script, and run the project. The client connects
## to the server over ENet and invokes "game.ping" once the handshake finishes.

var server: Courier.Server
var client: Courier.Client


func _ready() -> void:
	var server_options := Courier.ServerOptions.new()
	server_options.host = "127.0.0.1"
	server_options.port = 9000

	server = Courier.Server.new(Courier.EnetTransportServer.new(), server_options)
	server.register(&"game", [ping])
	if server.start() != OK:
		push_error("courier: could not start the server")
		server = null
		return

	var client_options := Courier.ClientOptions.new()
	client_options.host = "127.0.0.1"
	client_options.port = 9000

	client = Courier.Client.new(Courier.EnetTransportClient.new(), client_options)
	client.connected.connect(_on_connected)
	client.start()


func _process(delta: float) -> void:
	if server != null:
		server.poll(delta)
	if client != null:
		client.poll(delta)


func _exit_tree() -> void:
	if client != null:
		client.stop()
	if server != null:
		server.stop()


## Remote function, exposed as "game.ping".
func ping() -> String:
	return "pong"


func _on_connected() -> void:
	print("pong: ", await client.invoke(&"game.ping"))
```

Save this as `demo.gd`, attach it to a `Node`, and run the project. The same
script ships as [`examples/quickstart.gd`](examples/quickstart.gd). For a
two-process setup, see [`examples/server_example.gd`](examples/server_example.gd)
and [`examples/client_example.gd`](examples/client_example.gd).

## Features

- **No scene tree.** `Courier.Client` and `Courier.Server` are `RefCounted`;
  call `poll()` from `_process`, a dedicated loop, or a test.
- **One-way `exec` and round-trip `invoke`**, both directions, concurrent.
- **Namespaces** instead of node paths: `register(&"player", [jump])` exposes
  `"player.jump"`. Typed arguments, optional params, bound callables, lambdas.
- **ENet, WebSocket and raw TCP (TLS)** transports included; custom transports
  supported.
- **Validated server**: handshake version, packet size/shape, function existence,
  argument count/types, task ownership, per-client limits and timeouts.
- **No fixed task ceiling**: per-peer pools, monotonic ids, no id reuse.

## Installation

Copy `addons/courier/` into your project (or install it from the Asset Library).
There is no editor plugin to enable, and the only global class is `Courier`.

Keep the folder named exactly `courier`: the internal scripts preload
`res://addons/courier/...`. Requires Godot **4.7+**.

## API

The full reference lives in the `##` doc comments in `addons/courier/` — open
`core/client.gd`, `core/server.gd`, the options or a transport. This is the short
version.

### Options

`Courier.ClientOptions` and `Courier.ServerOptions` carry host, port, pending
limits, handshake timeout, poll budget and `max_packet_size`. Mutate a fresh
instance before constructing the peer; every default is also exposed on
`Courier.Defaults`.

Defaults: `port 9000`, 256 pending calls, 5 s handshake, 2 ms poll budget,
64 KiB packets.

### Client

```gdscript
var client := Courier.Client.new(transport, options)  # options optional
client.start()
client.poll(delta)
client.stop()

client.exec(&"game.event", ["one-way"])
var value = await client.invoke(&"game.ping", [], 2000)
```

- `exec` is one-way; `invoke` awaits the result. `timeout_ms = 0` waits until a
  result arrives or the connection ends. Both fail with `null`/no-op.
- `poll(delta)` spends at most `poll_budget_ms` processing packets and defers the
  rest. A single handler is not preempted.
- `connected` fires **after the handshake**; `is_ready()` returns that same state
  for polling code.
- `stop()` is awaitable for WebSocket/TLS close (1 s force-close fallback).
- Signals: `connected`, `disconnected`, `error(code, message)`.

### Server

```gdscript
var server := Courier.Server.new(transport, options)  # options optional
server.start()  # returns Error
server.poll(delta)
server.stop()

server.exec(client_id, &"game.event", ["one-way"])
server.exec([id_a, id_b], &"game.event", [])
var value = await server.invoke(client_id, &"game.ping", [], 2000)
```

- `exec(target, ...)` accepts an id, an `Array` of ids, or a `Callable` filter.
- `clients()` returns handshaken ids. `sender_id()` is only valid **before the
  first `await`** in a handler; capture it on the first line.
- `poll(delta)` and `stop()` behave like the client's.
- Signals: `client_connected(id)`, `client_disconnected(id)`,
  `error(code, message)`.

### Registering handlers

```gdscript
server.register(&"player", [jump, shoot])
server.register_path(&"math.add", func(a, b): return a + b)
var bound_greet := greet.bind("hello")
server.register_path(&"chat.greet", bound_greet)
```

Untyped parameters accept anything, optional parameters may be omitted, and an
`int` is accepted where a `float` is expected. Anonymous lambdas need
`register_path`. `register`/`register_path` return readable errors.

### Errors

```gdscript
client.error.connect(func(code: int, message: String) -> void:
	print(Courier.error_name(code), ": ", message)
)
```

Codes: `PROTOCOL`, `VERSION_MISMATCH`, `UNKNOWN_FUNCTION`, `INVALID_ARGUMENTS`,
`TIMEOUT`, `DISCONNECTED`, `UNKNOWN_TASK`, `BUSY`, `INTERNAL`. `invoke` returns
`null` on every failure; a late result after a timeout is ignored.

## Transports

### ENet

```gdscript
Courier.EnetTransportClient.new()
Courier.EnetTransportServer.new()
```

UDP with ENet reliable ordering. Good default for games.

### TCP

```gdscript
Courier.TcpTransportClient.new()                        # tcp://
Courier.TcpTransportClient.new(true)                    # tls:// (verified)
Courier.TcpTransportClient.new(true, TLSOptions.client_unsafe())
Courier.TcpTransportServer.new()                        # tcp://
Courier.TcpTransportServer.new(true, cert, key)         # tls://
```

Raw TCP with 4-byte length framing. Use it for a persistent stream without
WebSocket framing or when only TCP is available. Plain TCP is unencrypted;
`secure = true` requires a certificate and key on the server.

### WebSocket

```gdscript
Courier.WebSocketTransportClient.new()                 # ws://
Courier.WebSocketTransportClient.new(true)             # wss:// (verified)
Courier.WebSocketTransportClient.new(true, 8, TLSOptions.client_unsafe())
Courier.WebSocketTransportServer.new()                 # ws://
Courier.WebSocketTransportServer.new(true, cert, key)  # wss://
```

TCP-based; useful for browsers, tools and UDP-blocked networks. The transports
use 64 KiB buffers and queue outbound frames when the peer buffer is full. A
single `WebSocketPeer.poll()` can exceed `poll_budget_ms`; the budget is checked
between `poll_once()` calls. `stop()` closes gracefully (close frames plus TLS
shutdown, 1 s fallback).

### Custom transports

Subclass `Courier.TransportClient` or `Courier.TransportServer`. They emit the
connection/packet signals and expose `poll_once()` (one unit of work, returns
whether it did anything), `send`, `flush()` and `close()`. `Client.poll()`/
`Server.poll()` call `poll_once()` in a loop, own the time budget, and call
`flush()` once at the end of each poll so queued sends leave in the same tick.
The exact contract is documented on the two base classes.

## Security

Courier assumes the server must not trust clients: the handshake is versioned,
malformed/oversized packets kick the client, function ids and argument
count/types are checked, results only resolve tasks of the client that received
the `INVOKE`, and pending calls/timeouts are limited per client.

It does **not** provide encryption or authentication. On untrusted networks use
`wss://` with a valid certificate, add authentication on top of the handshake,
and validate the **content** of every argument inside your handlers — type
checks only guarantee the shape. `var_to_bytes`/`bytes_to_var` cannot
instantiate objects or resources, but treat every client value as hostile.

## Limitations

- Single-threaded; poll from the thread that owns the peer.
- One transport per peer; no automatic reconnect.
- The poll budget is best-effort; a single synchronous handler cannot be
  preempted.
- `sender_id()` is only reliable before the first `await`.
- No object/resource serialization, encryption or authentication.
- Handlers already running are not cancelled when a client disconnects.

## License

MIT. See [LICENSE](LICENSE).

# Courier

Scene-tree-free, transport-agnostic RPC for **Godot 4.7+**, written in pure GDScript.

Courier is a small library made of `RefCounted` objects. It never touches the scene
tree, node paths, or Godot's built-in `@rpc` system. You call `poll()` whenever you
want, so it works equally well in a normal game, a dedicated server, a tool script,
or a headless test.

```gdscript
# server
var options := Courier.ServerOptions.new()
options.host = "0.0.0.0"
options.port = 9000

var server := Courier.Server.new(Courier.EnetTransportServer.new(), options)
server.register(&"game", [Callable(self, "ping")])
server.start()

# client
var client_options := Courier.ClientOptions.new()
client_options.host = "127.0.0.1"
client_options.port = 9000

var client := Courier.Client.new(Courier.EnetTransportClient.new(), client_options)
client.connected.connect(_on_connected)
client.start()

func _process(delta: float) -> void:
	server.poll(delta)
	client.poll(delta)

func _on_connected() -> void:
	print(await client.invoke(&"game.ping"))

func ping() -> String:
	return "pong"
```

## Features

- **No scene tree requirement.** `Courier.Client` and `Courier.Server` are plain
  `RefCounted` objects; call `poll()` from `_process`, a dedicated loop, or a test.
- **One-way `exec` and round-trip `invoke`**, both usable in both directions.
- **Namespaces** instead of node paths: `register(&"player", [player.jump])`
  exposes `"player.jump"`.
- **ENet and WebSocket** transports included. WebSocket supports TLS.
- **Strict server validation**: handshake version, packet size, packet shape,
  function existence, argument count/types, task ownership, handshake timeout,
  and per-client pending-call limits.
- **No fixed task ceiling**: each peer has a task pool with a free list of task
  objects; ids are monotonic and never reused.
- **Optional arguments, untyped parameters, bound callables and lambdas**
  (`register_path`).
- **Async handlers** are supported. Handlers that `await` keep the connection
  alive and the result is sent when they finish.

## Installation

Copy the `addons/courier/` folder into your Godot project (or install it from the
Asset Library). There is **no editor plugin** to enable. The only global class is
`Courier`; everything else lives under `addons/courier/`.

Keep the folder named exactly `courier`: the internal scripts preload
`res://addons/courier/...`, so renaming the directory breaks the preloads.

Requires Godot **4.7** (the project uses typed dictionaries).

## API

### Options

Configuration is passed as an options object with defaults in
`Courier.Defaults`. Mutate a fresh instance before constructing the peer.

`Courier.ClientOptions`:

| Property | Default | Meaning |
| --- | --- | --- |
| `host` | `127.0.0.1` | Address passed to the transport. |
| `port` | `9000` | Port passed to the transport. |
| `max_pending_invokes` | `256` | Max concurrent outgoing `invoke`s; `0` = unlimited. |
| `handshake_timeout_ms` | `5000` | Abort when the server does not answer the handshake; `0` disables. |
| `poll_budget_ms` | `2.0` | Max time spent processing packets per `poll()`; `0` disables. |
| `max_packet_size` | `8388608` | Reject larger packets before decoding. |

`Courier.ServerOptions`:

| Property | Default | Meaning |
| --- | --- | --- |
| `host` | `0.0.0.0` | Address to bind. |
| `port` | `9000` | Port to bind. |
| `max_clients` | `8` | Transport connection limit. |
| `max_pending_outgoing` | `256` | Max concurrent `server.invoke(...)` per client; `0` = unlimited. |
| `max_pending_incoming` | `256` | Max concurrent client `invoke`s per client; `0` = unlimited. |
| `handshake_timeout_ms` | `5000` | Kick clients that skip the handshake; `0` disables. |
| `poll_budget_ms` | `2.0` | Max time spent processing packets per `poll()`; `0` disables. |
| `max_packet_size` | `8388608` | Reject packets larger than this before decoding. |

All defaults are exposed as `Courier.Defaults` (for example
`Courier.Defaults.MAX_PENDING`).

### Client

```gdscript
var client := Courier.Client.new(transport, options)  # options optional
client.start()
client.poll(delta)
client.stop()

client.exec(&"game.event", ["one-way"])
var value = await client.invoke(&"game.ping", [], 2000) # 2000 ms timeout
client.is_ready() # true after the handshake
```

- `exec(path, args)` is one-way; no result, no task.
- `invoke(path, args, timeout_ms)` waits for a result. `timeout_ms = 0` waits
  until a result arrives or the connection ends. Returns `null` on error,
  timeout, or disconnect.
- `register(namespace, callables)` / `register_path(path, callable)` /
  `unregister(...)`.
- `poll(delta)` spends at most `options.poll_budget_ms` on packet processing.
  Remaining packets are deferred to the next poll; a single handler is not
  preempted.
- `stop()` is awaitable. WebSocket transports finish the close handshake/TLS
  shutdown while the main loop keeps polling; they force-close after 1 second.
- Signals: `connected`, `disconnected`, `error(code, message)`.

### Server

```gdscript
var server := Courier.Server.new(transport, options)  # options optional
server.start() # returns Error
server.poll(delta)
server.stop()

server.exec(client_id, &"game.event", ["one-way"])
server.exec([id_a, id_b], &"game.event", [])
server.exec(func(id): return id != 3, &"game.event", [])
var value = await server.invoke(client_id, &"game.ping", [], 2000)
```

- `exec(target, path, args)` accepts an id, an `Array` of ids, or a `Callable`
  filter. It is one-way in both directions; only `invoke` returns a value.
- `invoke(client_id, path, args, timeout_ms)` calls one client and awaits its
  result.
- `clients()` returns ids that completed the handshake.
- `poll(delta)` spends at most `options.poll_budget_ms` on packet processing.
  Remaining packets and per-client housekeeping are deferred; a single handler is
  not preempted.
- `stop()` is awaitable. WebSocket transports finish the close handshake/TLS
  shutdown while the main loop keeps polling; they force-close after 1 second.
- `sender_id()` returns the client id while a handler is running **synchronously**.
- Signals: `client_connected(id)`, `client_disconnected(id)`, `error(code, message)`.

### Registering handlers

```gdscript
server.register(&"player", [
	Callable(self, "jump"),
	Callable(self, "shoot"),
])

# Explicit path (needed for anonymous lambdas):
server.register_path(&"math.add", func(a, b): return a + b)

# Bound arguments are supported and excluded from validation:
var greet := Callable(self, "greet").bind("hello")
server.register_path(&"chat.greet", greet)

func jump() -> void: ...
func shoot(target: String, damage: int) -> int: ...
func greet(prefix: String, name: String) -> String: ...
```

- Untyped parameters accept any value.
- Optional parameters may be omitted; the validation knows the minimum and
  maximum argument counts.
- An `int` is accepted where a `float` parameter is expected.
- Custom transports and custom callables are supported; see below.

### Errors

Connect to the peer's `error` signal:

```gdscript
client.error.connect(func(code: int, message: String) -> void:
	print(Courier.error_name(code), ": ", message)
)
```

Codes live in `Courier.ErrorCode`:

`PROTOCOL`, `VERSION_MISMATCH`, `UNKNOWN_FUNCTION`, `INVALID_ARGUMENTS`,
`TIMEOUT`, `DISCONNECTED`, `UNKNOWN_TASK`, `BUSY`, `INTERNAL`.

`invoke` returns `null` for every failure; use the signal when you need the
reason. A late result after a timeout is ignored.

### `sender_id` and async handlers

`sender_id()` is only guaranteed during the synchronous part of a handler:

```gdscript
func whoami() -> int:
	return server.sender_id()      # safe
```

If a handler `await`s, another packet may overwrite the value. Capture it on the
first line:

```gdscript
func slow() -> void:
	var peer := server.sender_id()
	await get_tree().create_timer(1.0).timeout
	server.exec(peer, &"game.done", [])
```

## Transports

### ENet

```gdscript
Courier.EnetTransportClient.new()
Courier.EnetTransportServer.new()
```

UDP with ENet's reliable ordered channels. Good default for games.

### WebSocket

```gdscript
Courier.WebSocketTransportClient.new()                  # ws://
Courier.WebSocketTransportClient.new(true)              # wss:// (default verification)
Courier.WebSocketTransportClient.new(true, 8, TLSOptions.client_unsafe())
Courier.WebSocketTransportServer.new()                  # ws://
Courier.WebSocketTransportServer.new(true, cert, key)   # wss://
```

TCP-based; useful for browsers, tools, and networks where UDP is blocked.

The third client argument is an optional `TLSOptions` (for custom CAs or
`client_unsafe()` in tests). WebSocket transports use 8 MiB buffers, queue
outbound frames when the peer buffer is full (up to 2× `max_packet_size` per
peer), and the server reads at most one packet per `poll_once()` using a ready
queue. A large burst can still make one `WebSocketPeer.poll()` exceed
`poll_budget_ms`; the budget is checked between `poll_once()` calls, not inside
Godot's peer poll.

WebSocket shutdown is graceful: `stop()` sends close frames and keeps polling
until the close handshake/TLS shutdown completes, with a 1-second force-close
fallback. Await it while the main loop is still running.

### Custom transports

Subclass `Courier.TransportClient` or `Courier.TransportServer` and implement the
contract:

```gdscript
class MyClientTransport extends Courier.TransportClient:
	func connect_to_server(host: String, port: int) -> void: ...
	func poll(dt: float) -> void: ...          # raw convenience, optional
	func poll_once(dt: float) -> bool: ...     # one packet/event; true if it did work
	func send(buf: PackedByteArray) -> void: ...
	func close() -> void: ...
```

`Client.poll()`/`Server.poll()` call `poll_once()` repeatedly and own the time
budget; transports never receive a deadline. Return `true` when the call
processed one unit (one event, packet or tick) and `false` when there is no work.

The base `poll_once` calls `poll(dt)` once and returns `false`, so custom
transports written for the old one-method contract keep working — but they do
not enforce the budget until they override `poll_once`.

`close()` should start a graceful shutdown and emit `closed` when it finishes.
Custom transports that need the main loop/TLS close frames should progress the
shutdown from `poll_once` and emit `closed` after a timeout at the latest.
`Client.stop()`/`Server.stop()` await that signal.

Client transports emit `connected`, `disconnected`, `packet_received(PackedByteArray)`,
`error`, and `closed`. Server transports emit `client_connected(id)`,
`client_disconnected(id)`, `packet_received(id, PackedByteArray)`, `error`, and
`closed`. One complete RPC frame per `packet_received` emission.

Call `super.close()` (or `_notify_closed()`) from your custom `close()` so the
`closed` signal is emitted exactly once.

## Protocol

Packets are Variant arrays serialized with `var_to_bytes()`:

```text
EXEC      [EXEC, ns_id, fn_id, args]
INVOKE    [INVOKE, ns_id, fn_id, args, task_id]
RESULT    [RESULT, task_id, value]
ERROR     [ERROR, task_id, code, message]
HELLO     [HELLO, protocol_version]
HELLO_ACK [HELLO_ACK, protocol_version]
REJECT    [REJECT, protocol_version, reason]
```

`ns_id` and `fn_id` are Godot's 32-bit `String.hash()` values for the namespace
and method names. `EXEC` is one-way; `INVOKE` is resolved by `RESULT` or `ERROR`.
The handshake runs once per connection, before any `EXEC`/`INVOKE`.

## Security model

Courier assumes **the server must not trust clients**:

- clients must complete a versioned handshake before sending calls;
- malformed packets and oversized frames kick the client;
- function ids, argument counts and argument types are checked before calling;
- `RESULT`/`ERROR` packets are resolved only in the task pool of the client that
  received the `INVOKE`, so one client cannot resolve another client's call;
- per-client pending-call limits and a handshake timeout are enforced.

Courier does **not** provide encryption or authentication. On untrusted networks:

- use the WebSocket transport with TLS (`wss://`) and a valid certificate;
- do not use plain ENet or plain WebSocket for secrets;
- add authentication on top of the handshake in your own transport or by
  rejecting connections before registering them;
- validate the **content** of every argument inside your handlers. Type
  validation only guarantees the shape (e.g. a `String` is a string), not that it
  is a safe path, a valid id, or a reasonable number.

`var_to_bytes()`/`bytes_to_var()` cannot instantiate objects or resources during
decoding, and Courier only sends Variants. Still, treat every client-provided
value as hostile.

## Limitations

- Single-threaded; `poll()` must be called from the thread that owns the peer.
- One transport per client/server. Compose multiple peers yourself if needed.
- `exec` is one-way; use `invoke` when you need a result.
- No automatic reconnect; call `start()` again after a disconnect.
- The poll budget is best-effort: it is checked between packets/events. A single
  synchronous handler can exceed it because GDScript cannot preempt it.
- `sender_id()` is only reliable before the first `await` in a handler.
- No object/resource serialization; send data, not nodes.
- No authentication or encryption built in.
- Courier cannot catch a runtime error raised inside your handler; GDScript has
  no exceptions. Fix the handler.
- Disconnecting a client does not cancel handlers that are already running on
  the server; they finish (and their result/error send is dropped).

## Development

The repository is a Godot project used for development. The addon source is
already the final layout:

```text
addons/courier/     runtime, examples, README, LICENSE
tests/              headless test suite (not shipped)
tools/build.gd      builds dist/courier-<version>.zip
justfile            dev commands
```

Commands (requires [just](https://github.com/casey/just) and Godot 4.7 in `PATH`,
or set `GODOT`):

```bash
just import   # generate .godot and register the global class
just test     # run the headless suite (ENet, WebSocket, security, limits)
just build    # build dist/courier-1.0.0.zip
just check    # test + build
```

The test suite covers registration/validation, the task pool/free list, ENet and
WebSocket round trips, async handlers, timeouts, disconnects, per-client limits,
handshake/version failures, malformed and oversized packets, and cross-client
task spoofing.

## License

MIT. See [LICENSE](LICENSE).

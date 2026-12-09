extends Node

## Minimal Courier server example. Attach this script to a Node in your scene.
## It exposes "chat.say" and "chat.whoami" to every connected client.

var server: Courier.Server


func _ready() -> void:
	var options := Courier.ServerOptions.new()
	options.host = "0.0.0.0"
	options.port = 9000
	options.max_clients = 16

	server = Courier.Server.new(Courier.EnetTransportServer.new(), options)
	server.register(&"chat", [Callable(self, "say"), Callable(self, "whoami")])

	server.client_connected.connect(_on_client_connected)
	server.client_disconnected.connect(_on_client_disconnected)
	server.error.connect(_on_error)

	var err := server.start()
	if err != OK:
		push_error("Courier server failed to start: %s" % error_string(err))


func _process(delta: float) -> void:
	server.poll(delta)


func _exit_tree() -> void:
	server.stop()


# Remote functions -----------------------------------------------------------

func say(text: String) -> String:
	var peer := server.sender_id()
	print("[server] client %d says: %s" % [peer, text])
	return "received %d bytes" % text.length()


func whoami() -> int:
	return server.sender_id()


# Signals --------------------------------------------------------------------

func _on_client_connected(id: int) -> void:
	print("[server] client %d connected" % id)


func _on_client_disconnected(id: int) -> void:
	print("[server] client %d disconnected" % id)


func _on_error(code: int, message: String) -> void:
	push_warning("[server] %s (%d): %s" % [Courier.error_name(code), code, message])

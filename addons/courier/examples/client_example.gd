extends Node

## Minimal Courier client example. Attach this script to a Node, run the server
## example first, then run the project.

var client: Courier.Client


func _ready() -> void:
	var options := Courier.ClientOptions.new()
	options.host = "127.0.0.1"
	options.port = 9000

	client = Courier.Client.new(Courier.EnetTransportClient.new(), options)
	client.register(&"chat", [Callable(self, "on_message")])

	client.connected.connect(_on_connected)
	client.disconnected.connect(_on_disconnected)
	client.error.connect(_on_error)
	client.start()


func _process(delta: float) -> void:
	client.poll(delta)


func _exit_tree() -> void:
	client.stop()


# Remote functions -----------------------------------------------------------

func on_message(text: String) -> void:
	print("[client] server says: %s" % text)


# Signals --------------------------------------------------------------------

func _on_connected() -> void:
	var reply = await client.invoke(&"chat.say", ["hello from Courier"])
	print("[client] invoke reply: %s" % reply)

	var peer_id = await client.invoke(&"chat.whoami", [])
	print("[client] server sees me as client %s" % peer_id)


func _on_disconnected() -> void:
	print("[client] disconnected")


func _on_error(code: int, message: String) -> void:
	push_warning("[client] %s (%d): %s" % [Courier.error_name(code), code, message])

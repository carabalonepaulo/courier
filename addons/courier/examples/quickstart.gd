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

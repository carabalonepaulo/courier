extends "res://addons/courier/transport/transport_client.gd"

## ENet (UDP, reliable ordered) client transport.
## ENet is connection-oriented on top of UDP and works well for games.

var _enet_host: ENetConnection
var _peer: ENetPacketPeer


func connect_to_server(host: String, port: int) -> void:
	_closed = false
	_peer = null
	if _enet_host != null:
		_enet_host.destroy()
		_enet_host = null

	_enet_host = ENetConnection.new()

	var err := _enet_host.create_host(1)
	if err != OK:
		_enet_host = null
		error.emit()
		_notify_closed()
		return

	_peer = _enet_host.connect_to_host(host, port)
	if _peer == null:
		_enet_host.destroy()
		_enet_host = null
		error.emit()
		_notify_closed()


func poll(dt: float) -> void:
	for i in MAX_POLL_STEPS:
		if not poll_once(dt):
			break


func poll_once(_dt: float) -> bool:
	if _enet_host == null:
		return false

	var ev := _enet_host.service(0)
	if ev[0] == ENetConnection.EventType.EVENT_NONE:
		return false

	match ev[0]:
		ENetConnection.EventType.EVENT_ERROR:
			error.emit()

		ENetConnection.EventType.EVENT_CONNECT:
			_peer = ev[1] as ENetPacketPeer
			connected.emit()

		ENetConnection.EventType.EVENT_DISCONNECT:
			_peer = null
			disconnected.emit()

		ENetConnection.EventType.EVENT_RECEIVE:
			var peer := ev[1] as ENetPacketPeer
			if peer != null:
				packet_received.emit(peer.get_packet())

	return true


func send(buf: PackedByteArray) -> void:
	if _peer == null:
		return
	if _peer.get_state() != ENetPacketPeer.STATE_CONNECTED:
		return
	_peer.send(0, buf, ENetPacketPeer.FLAG_RELIABLE)


## Sends queued ENet packets immediately. Peer.poll() calls this once per tick;
## the benchmark uses it to release an exec burst in the same frame.
func flush() -> void:
	if _enet_host != null:
		_enet_host.flush()


func close() -> void:
	if _peer != null:
		_peer.peer_disconnect_now()
		_peer = null
	if _enet_host != null:
		_enet_host.destroy()
		_enet_host = null
	_notify_closed()

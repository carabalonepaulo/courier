extends "res://addons/courier/transport/transport_server.gd"

## ENet (UDP, reliable ordered) server transport.

const MAX_EVENTS_PER_POLL := 256

var _enet_host: ENetConnection
var _peers: Dictionary[int, ENetPacketPeer] = {}
var _next_id := 0


func open(host: String, port: int, max_clients: int) -> Error:
	_closed = false
	_peers.clear()
	_next_id = 0

	if _enet_host != null:
		_enet_host.flush()
		_enet_host.destroy()
		_enet_host = null

	_enet_host = ENetConnection.new()
	var err := _enet_host.create_host_bound(host, port, max_clients)
	if err != OK:
		_enet_host = null
	return err


func poll(dt: float) -> void:
	poll_budgeted(dt, 0)


func poll_budgeted(_dt: float, deadline_us := 0) -> void:
	if _enet_host == null:
		return

	for i in MAX_EVENTS_PER_POLL:
		if deadline_us > 0 and Time.get_ticks_usec() >= deadline_us:
			return
		var ev := _enet_host.service(0)
		if ev[0] == ENetConnection.EventType.EVENT_NONE:
			break

		match ev[0]:
			ENetConnection.EventType.EVENT_ERROR:
				error.emit()

			ENetConnection.EventType.EVENT_CONNECT:
				var peer := ev[1] as ENetPacketPeer
				if peer == null:
					continue

				var id := _next_id
				_next_id += 1
				peer.set_meta(&"conn_id", id)
				_peers[id] = peer
				client_connected.emit(id)

			ENetConnection.EventType.EVENT_DISCONNECT:
				var peer := ev[1] as ENetPacketPeer
				if peer == null:
					continue

				var id: int = peer.get_meta(&"conn_id", -1)
				if id < 0:
					continue

				_peers.erase(id)
				client_disconnected.emit(id)

			ENetConnection.EventType.EVENT_RECEIVE:
				var peer := ev[1] as ENetPacketPeer
				if peer == null:
					continue

				var id: int = peer.get_meta(&"conn_id", -1)
				if id < 0 or not _peers.has(id):
					continue

				packet_received.emit(id, peer.get_packet())


func send_to(target: Variant, buf: PackedByteArray) -> void:
	match typeof(target):
		TYPE_INT:
			var peer := _peers.get(target) as ENetPacketPeer
			if peer != null:
				peer.send(0, buf, ENetPacketPeer.FLAG_RELIABLE)

		TYPE_ARRAY:
			for id in target:
				var peer := _peers.get(id) as ENetPacketPeer
				if peer != null:
					peer.send(0, buf, ENetPacketPeer.FLAG_RELIABLE)

		TYPE_CALLABLE:
			for id in _peers:
				if target.call(id):
					(_peers[id] as ENetPacketPeer).send(0, buf, ENetPacketPeer.FLAG_RELIABLE)


func kick(id: int) -> void:
	var peer := _peers.get(id) as ENetPacketPeer
	if peer == null:
		return
	peer.peer_disconnect_later()


func close() -> void:
	_peers.clear()
	if _enet_host != null:
		_enet_host.flush()
		_enet_host.destroy()
		_enet_host = null
	_notify_closed()

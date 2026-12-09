class_name Rpc
extends RefCounted


enum { EXEC, INVOKE, RESULT }


const VERBOSE := false
const MAX_TASKS := 1024
const EXEC_PACKET_TY: Array[Variant.Type] = [TYPE_INT, TYPE_INT, TYPE_ARRAY]
const INVOKE_PACKET_TY: Array[Variant.Type] = [TYPE_INT, TYPE_INT, TYPE_ARRAY, TYPE_INT]


var _lookup: Dictionary[int, Array]
var _tasks: Array


func _init():
    _lookup = {}
    _tasks = []
    _tasks.resize(MAX_TASKS)


func register(name: StringName, remote_funcs: Array[Callable]):
    for fn in remote_funcs:
        var fn_name := fn.get_method()
        if fn_name == '<anonymous lambda>':
            if VERBOSE: push_error("[rpc] anonymous functions can't be registered")
            continue

        var id := ('%s.%s' % [name, fn_name]).hash()
        if _lookup.has(id):
            var existing := _lookup[id][0] as Callable
            var args := [name, fn_name, name, existing.get_method()]
            if VERBOSE: push_error("[rpc] RPC ID conflict: Function [%s.%s] shares the same ID as [%s.%s]." % args)
            continue

        if VERBOSE: print('[rpc] %s.%s registered with id %d' % [name, fn_name, id])
        _lookup[id] = [fn, _get_args_ty(fn.get_object(), fn_name)]


func unregister(name: StringName, remote_funcs: Array[Callable]):
    for fn in remote_funcs:
        var id := ('%s.%s' % [name, fn.get_method()]).hash()
        _lookup.erase(id)


@warning_ignore('unused_parameter')
func poll(dt: float, timeout_ms := 0) -> void:
    pass


func _get_args_ty(obj: Object, fn_name: StringName) -> Array[Variant.Type]:
    var args: Array[Variant.Type] = []
    for method in obj.get_method_list():
        if method.name == fn_name:
            for arg in method.args:
                args.push_back(arg.type)
    return args


class Task extends RefCounted:
    @warning_ignore('unused_signal')
    signal done(value: Variant)


class Client extends Rpc:
    signal connected
    signal disconnected
    signal error


    var _host: String
    var _port: int
    var _transport: TransportClient


    func _init(host: String, port: int, transport: TransportClient):
        super()

        _host = host
        _port = port
        _transport = transport
        _transport.connected.connect(connected.emit)
        _transport.disconnected.connect(disconnected.emit)
        _transport.packet_received.connect(_handle_packet)


    func start() -> void:
        _transport.connect_to_server(_host, _port)


    func stop() -> void:
        _transport.close()
        await _transport.closed


    func poll(dt: float, timeout_ms := 0) -> void:
        var st := Time.get_ticks_msec()
        _transport.poll(dt)
        while Time.get_ticks_msec() - st < timeout_ms:
            _transport.poll(dt)


    func exec(fn_path: StringName, args := []) -> void:
        _send([EXEC, fn_path.hash(), args])


    func invoke(fn_path: StringName, args := []) -> Variant:
        var task_id := _tasks.find(null)
        assert(task_id != -1)

        var task := Task.new()
        _tasks[task_id] = task

        _send([INVOKE, fn_path.hash(), args, task_id])

        var result = await task.done
        _tasks[task_id] = null
        return result


    func _send(packet: Array) -> void:
        _transport.send(var_to_bytes(packet))


    func _handle_packet(packet_buf: PackedByteArray) -> void:
        var packet := bytes_to_var(packet_buf) as Array
        assert(packet != null)

        # [action, hash, ...]
        match packet[0]:
            EXEC:            # [action, hash, args]
                _lookup[packet[1]][0].callv(packet[2])
            INVOKE:          # [action, hash, args, task_id]
                _send([RESULT, await _lookup[packet[1]][0].callv(packet[2]), packet[3]])
            RESULT:          # [action, value, task_id]
                _tasks[packet[2]].done.emit(packet[1])


class Server extends Rpc:
    signal error
    signal client_connected(id: int)
    signal client_disconnected(id: int)


    var _host: String
    var _port: int
    var _max_clients: int
    var _transport: TransportServer
    var _sender_id: int


    func _init(host: String, port: int, max_clients: int, transport: TransportServer):
        super()

        _host = host
        _port = port
        _max_clients = max_clients
        _transport = transport
        _transport.client_connected.connect(client_connected.emit)
        _transport.client_disconnected.connect(client_disconnected.emit)
        _transport.packet_received.connect(_handle_packet)


    func start() -> Error:
        return _transport.open(_host, _port, _max_clients)


    func stop() -> void:
        _transport.close()
        await _transport.closed


    func poll(dt: float, timeout_ms := 0) -> void:
        var st := Time.get_ticks_msec()
        _transport.poll(dt)
        while Time.get_ticks_msec() - st < timeout_ms:
            _transport.poll(dt)


    func exec(target: Variant, fn_path: StringName, args := []) -> void:
        _send(target, [EXEC, fn_path.hash(), args])


    func invoke(target: Variant, fn_path: StringName, args := []) -> Variant:
        var task_id := _tasks.find(null)
        assert(task_id != -1)

        var task := Task.new()
        _tasks[task_id] = task

        _send(target, [INVOKE, fn_path.hash(), args, task_id])

        var result = await task.done
        _tasks[task_id] = null
        return result


    func sender_id() -> int:
        return _sender_id


    func _kick(client_id: int, reason := '') -> void:
        _transport.kick(client_id)
        if reason != '' && VERBOSE:
            push_warning('[rpc] client %d kicked: %s' % [client_id, reason])


    func _send(target: Variant, packet: Array) -> void:
        _transport.send_to(target, var_to_bytes(packet))


    func _validate_args(args_ty: Array[Variant.Type], args: Array) -> bool:
        if args.size() != args_ty.size():
            return false

        for i in args.size():
            if typeof(args[i]) != args_ty[i]:
                return false

        return true


    func _handle_packet(client_id: int, packet_buf: PackedByteArray) -> void:
        _sender_id = client_id

        var packet_value = bytes_to_var(packet_buf)
        if packet_value == null:
            _kick(client_id, 'invalid packet')
            return

        var packet := packet_value as Array
        if packet.size() < 3:
            _kick(client_id, 'invalid packet')
            return

        # [action, hash, ...]
        match packet[0]:
            EXEC:            # [action, hash, args]
                if !_validate_args(EXEC_PACKET_TY, packet):
                    _kick(client_id, 'invalid packet')
                    return

                var value = _lookup.get(packet[1])
                if value == null:
                    _kick(client_id, 'attempt to exec invalid function %d' % packet[1])
                    return

                if _validate_args(value[1], packet[2]):
                    value[0].callv(packet[2])
                    return

                _kick(client_id, 'invalid args')
            INVOKE:          # [action, hash, args, task_id]
                if !_validate_args(INVOKE_PACKET_TY, packet):
                    _kick(client_id, 'invalid packet')
                    return

                var value = _lookup.get(packet[1])
                if value == null:
                    _kick(client_id, 'attempt to invoke invalid function %d' % packet[1])
                    return

                if _validate_args(value[1], packet[2]):
                    _send(client_id, [RESULT, await value[0].callv(packet[2]), packet[3]])
                    return

                _kick(client_id, 'invalid args')
            RESULT:          # [action, value, task_id]
                if typeof(packet[0]) != TYPE_INT || typeof(packet[2]) != TYPE_INT:
                    _kick(client_id, 'invalid packet')
                    return

                if _tasks[packet[2]] == null:
                    _kick(client_id, 'invalid task')
                    return
                _tasks[packet[2]].done.emit(packet[1])
            _:
                _kick(client_id, 'invalid action %d' % packet[0])


class TransportClient extends RefCounted:
    signal connected
    signal disconnected
    signal packet_received
    signal error
    signal closed


    func connect_to_server(_host: String, _port: int) -> void:
        pass


    func poll(_dt: float) -> void:
        pass


    func send(_buf: PackedByteArray) -> void:
        pass


    func close() -> void:
        pass


class TransportServer extends RefCounted:
    signal client_connected(int)
    signal client_disconnected(int)
    signal packet_received(int, PackedByteArray)
    signal error
    signal closed


    func open(_host: String, _port: int, _max_clients: int) -> Error:
        return OK


    func poll(_dt: float) -> void:
        pass


    func send_to(_target: Variant, _buf: PackedByteArray) -> void:
        pass


    func kick(_id: int) -> void:
        pass


    func close() -> void:
        pass


class EnetTransportClient extends TransportClient:
    var _enet_host: ENetConnection
    var _peer: ENetPacketPeer


    func connect_to_server(host: String, port: int) -> void:
        _enet_host = ENetConnection.new()
        _enet_host.create_host(1)
        _peer = _enet_host.connect_to_host(host, port)


    func close() -> void:
        _peer.peer_disconnect_later()
        await disconnected
        _enet_host.destroy()
        _enet_host = null
        closed.emit()


    func send(buf: PackedByteArray) -> void:
        _peer.send(0, buf, ENetPacketPeer.FLAG_RELIABLE)


    func poll(_dt: float) -> void:
        if _enet_host == null: return
        var ev := _enet_host.service()
        match ev[0]:
            ENetConnection.EventType.EVENT_ERROR:
                error.emit()
            ENetConnection.EventType.EVENT_CONNECT:
                _peer = ev[1]
                connected.emit()
            ENetConnection.EventType.EVENT_DISCONNECT:
                _peer = null
                disconnected.emit()
            ENetConnection.EventType.EVENT_RECEIVE:
                packet_received.emit(_peer.get_packet())


class EnetTransportServer extends TransportServer:
    var _enet_host: ENetConnection
    var _peers: Dictionary[int, ENetPacketPeer]
    var _sender_id: int
    var _next_id: int


    func open(_host: String, _port: int, _max_clients: int) -> Error:
        _enet_host = ENetConnection.new()
        return _enet_host.create_host_bound(_host, _port, _max_clients)


    func poll(_dt: float) -> void:
        if _enet_host == null: return
        var ev := _enet_host.service()
        match ev[0]:
            ENetConnection.EventType.EVENT_ERROR:
                error.emit()
            ENetConnection.EventType.EVENT_CONNECT:
                var peer := ev[1] as ENetPacketPeer
                var id := _next_id
                peer.set_meta('conn_id', id)
                _peers[id] = peer
                _next_id += 1
                client_connected.emit(id)
            ENetConnection.EventType.EVENT_DISCONNECT:
                var peer := ev[1] as ENetPacketPeer
                var id := peer.get_meta('conn_id') as int
                _peers.erase(id)
                client_disconnected.emit(id)
            ENetConnection.EventType.EVENT_RECEIVE:
                var peer := ev[1] as ENetPacketPeer
                var packet := peer.get_packet()
                _sender_id = peer.get_meta('conn_id') as int
                packet_received.emit(_sender_id, packet)


    func send_to(target: Variant, buf: PackedByteArray) -> void:
        match typeof(target):
            TYPE_INT:
                var peer := _peers.get(target) as ENetPacketPeer
                if peer != null:
                    peer.send(0, buf, ENetPacketPeer.FLAG_RELIABLE)
            TYPE_CALLABLE:
                for id in _peers:
                    if target.call(id):
                        _peers[id].send(0, buf, ENetPacketPeer.FLAG_RELIABLE)
            TYPE_ARRAY:
                for id in target:
                    var peer := _peers.get(id) as ENetPacketPeer
                    if peer != null:
                        peer.send(0, buf, ENetPacketPeer.FLAG_RELIABLE)


    func kick(id: int) -> void:
        var peer = _peers.get(id)
        if peer == null: return
        peer.peer_disconnect()


    func close() -> void:
        _enet_host.flush()
        _enet_host.destroy()
        _enet_host = null
        closed.emit()


class WebSocketTransportClient extends TransportClient:
    const MAX_PACKETRS_PER_TICK := 8


    var _secure: bool
    var _client: WebSocketPeer
    var _connected: bool
    var _max_packets_per_tick: int


    func _init(secure: bool, max_packets_per_tick: int = MAX_PACKETRS_PER_TICK):
        _secure = secure
        _max_packets_per_tick = max_packets_per_tick


    func connect_to_server(host: String, port: int) -> void:
        var sock := WebSocketPeer.new()
        var err := sock.connect_to_url('ws%s://%s:%d' % ['s' if _secure else '', host, port])
        if err == OK:
            _client = sock
            _connected = false
        else:
            push_error('unable to connect: %s' % host)
        return


    func poll(_dt: float) -> void:
        if _client == null: return
        _client.poll()

        var state := _client.get_ready_state()
        match state:
            WebSocketPeer.STATE_OPEN:
                if _connected == false:
                    _connected = true
                    connected.emit()

                for i in min(_max_packets_per_tick, _client.get_available_packet_count()):
                    var packet := _client.get_packet()
                    packet_received.emit(packet)

            WebSocketPeer.STATE_CLOSED:
                if _connected:
                    _connected = false
                    disconnected.emit()


    func send(buf: PackedByteArray) -> void:
        _client.send(buf)


    func close() -> void:
        _client.close()
        await disconnected
        closed.emit()


class WebSocketTransportServer extends TransportServer:
    const MAX_PACKETRS_PER_TICK := 8

    var _secure: bool
    var _tls_options: TLSOptions

    var _server: TCPServer
    var _peers: Dictionary[int, WebSocketPeer]
    var _tls: Dictionary[int, StreamPeerTLS]
    var _connected: Dictionary[int, bool]

    var _max_clients: int
    var _next_id: int
    var _closing: bool
    var _max_packets_per_tick: int


    func _init(
        secure: bool = false,
        certificate: X509Certificate = null,
        private_key: CryptoKey = null,
        max_packets_per_tick: int = MAX_PACKETRS_PER_TICK,
    ) -> void:
        _secure = secure
        _max_packets_per_tick = max_packets_per_tick

        if _secure:
            assert(certificate != null)
            assert(private_key != null)

            _tls_options = TLSOptions.server(private_key, certificate)


    func open(_host: String, port: int, max_clients: int) -> Error:
        var server := TCPServer.new()
        var err := server.listen(port)

        if err == OK:
            _server = server
            _peers = {}
            _tls = {}
            _connected = {}
            _max_clients = max_clients
            _next_id = 0
            _closing = false

        return err


    func poll(_dt: float) -> void:
        if _server == null:
            return

        _try_accept()

        for peer_id in _tls.keys():
            var tls := _tls[peer_id] as StreamPeerTLS

            tls.poll()

            match tls.get_status():
                StreamPeerTLS.STATUS_CONNECTED:
                    var ws := WebSocketPeer.new()
                    var err := ws.accept_stream(tls)

                    if err != OK:
                        _close_peer(peer_id)
                        continue

                    _peers[peer_id] = ws
                    _tls.erase(peer_id)

                StreamPeerTLS.STATUS_ERROR, \
                StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH, \
                StreamPeerTLS.STATUS_DISCONNECTED:
                    _close_peer(peer_id)


        for peer_id in _peers.keys():
            var peer := _peers[peer_id] as WebSocketPeer

            peer.poll()

            match peer.get_ready_state():
                WebSocketPeer.STATE_OPEN:
                    if !_connected.has(peer_id):
                        _connected[peer_id] = true
                        client_connected.emit(peer_id)

                    for i in min(
                        _max_packets_per_tick,
                        peer.get_available_packet_count(),
                    ):
                        var packet := peer.get_packet()
                        packet_received.emit(peer_id, packet)

                WebSocketPeer.STATE_CLOSED:
                    _disconnect_peer(peer_id)


    func send_to(target: Variant, buf: PackedByteArray) -> void:
        match typeof(target):
            TYPE_INT:
                var peer := _peers.get(target) as WebSocketPeer

                if peer != null:
                    peer.send(buf)

            TYPE_CALLABLE:
                for id in _peers:
                    if target.call(id):
                        _peers[id].send(buf)

            TYPE_ARRAY:
                for id in target:
                    var peer := _peers.get(id) as WebSocketPeer

                    if peer != null:
                        peer.send(buf)


    func kick(id: int) -> void:
        var peer := _peers.get(id) as WebSocketPeer

        if peer != null:
            peer.close()
            return

        if _tls.has(id):
            _close_peer(id)


    func close() -> void:
        if _server == null:
            return

        _closing = true
        _server.stop()

        for id in _peers:
            _peers[id].close()

        for id in _tls:
            _close_peer(id)

        if _peers.is_empty() && _tls.is_empty():
            _server = null
            closed.emit()


    func _try_accept() -> void:
        if !_server.is_connection_available():
            return

        var stream := _server.take_connection()

        if _peers.size() + _tls.size() >= _max_clients || _closing:
            stream.disconnect_from_host()
            return

        _next_id += 1
        var peer_id := _next_id

        if _secure:
            var tls := StreamPeerTLS.new()
            var err := tls.accept_stream(stream, _tls_options)

            if err != OK:
                stream.disconnect_from_host()
                return

            _tls[peer_id] = tls
        else:
            var ws := WebSocketPeer.new()
            var err := ws.accept_stream(stream)

            if err != OK:
                stream.disconnect_from_host()
                return

            _peers[peer_id] = ws


    func _disconnect_peer(id: int) -> void:
        _peers.erase(id)
        _tls.erase(id)
        _connected.erase(id)

        client_disconnected.emit(id)

        if _closing && _peers.is_empty() && _tls.is_empty():
            _server = null
            closed.emit()


    func _close_peer(id: int) -> void:
        var tls := _tls.get(id) as StreamPeerTLS

        if tls != null:
            tls.disconnect_from_stream()

        _tls.erase(id)
        _peers.erase(id)
        _connected.erase(id)

        if _closing && _peers.is_empty() && _tls.is_empty():
            _server = null
            closed.emit()

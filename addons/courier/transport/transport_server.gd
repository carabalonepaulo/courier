extends RefCounted

## Base class for server transports. Subclass it in your own file to plug a
## custom transport into Courier.Server.

signal client_connected(id: int)
signal client_disconnected(id: int)
signal packet_received(id: int, packet: PackedByteArray)
signal error
signal closed

var _closed := false


func is_closed() -> bool:
	return _closed


func open(_host: String, _port: int, _max_clients: int) -> Error:
	return OK


const Protocol = preload("res://addons/courier/core/protocol.gd")
const MAX_POLL_STEPS := Protocol.MAX_POLL_STEPS


func poll(_dt: float) -> void:
	pass


## Processes one unit of work (one event, packet or tick) and returns true when
## it did something. Client/Server.poll() calls this repeatedly and owns the time
## budget; transports never receive a deadline.
##
## The default implementation keeps old custom transports working: it calls
## [method poll] once and returns false, so the RPC loop stops immediately.
func poll_once(dt: float) -> bool:
	poll(dt)
	return false


## Releases frames queued during the last poll. Client/Server.poll() calls this
## once per poll, after draining [method poll_once], so a send burst costs one
## write instead of one per packet. The default is a no-op.
func flush() -> void:
	pass


## [param target] may be an int, an Array of ints, or a Callable filter.
func send_to(_target: Variant, _buf: PackedByteArray) -> void:
	pass


func kick(_id: int) -> void:
	pass


func close() -> void:
	_notify_closed()


func _notify_closed() -> void:
	if _closed:
		return
	_closed = true
	closed.emit()

extends RefCounted

## Base class for client transports. Subclass it in your own file to plug a
## custom transport into Courier.Client.
##
## A transport is responsible for four things:
## - emit [signal connected] when the link is up;
## - emit [signal disconnected] when the link drops;
## - emit [signal packet_received] with exactly one complete frame per call;
## - send/close when asked.

signal connected
signal disconnected
signal packet_received(packet: PackedByteArray)
signal error
signal closed

var _closed := false


func is_closed() -> bool:
	return _closed


func connect_to_server(_host: String, _port: int) -> void:
	pass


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


func send(_buf: PackedByteArray) -> void:
	pass


func close() -> void:
	_notify_closed()


func _notify_closed() -> void:
	if _closed:
		return
	_closed = true
	closed.emit()

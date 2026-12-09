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


func poll(_dt: float) -> void:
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

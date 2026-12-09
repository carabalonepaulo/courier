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


func poll(_dt: float) -> void:
	pass


## Deadline-aware poll used by Courier. [param deadline_us] is an absolute
## [method Time.get_ticks_usec] value, or 0 for no limit. Custom transports that
## do not override this fall back to [method poll] without a budget.
func poll_budgeted(dt: float, _deadline_us := 0) -> void:
	poll(dt)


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

extends "res://addons/courier/transport/transport_client.gd"

## Raw TCP client transport.
##
## [param secure] enables TLS (tls://). [param tls_client_options] overrides
## certificate verification (custom CAs, or TLSOptions.client_unsafe() in tests).
## Packets are length-prefixed by [code]tcp_framing.gd[/code].

const Framing = preload("res://addons/courier/transport/tcp_framing.gd")
const CLOSE_TIMEOUT_MS := 1000
const MAX_PENDING_BYTES := Protocol.MAX_PACKET_SIZE * 2
const FLUSH_THRESHOLD := 16 * 1024

var _secure := false
var _tls_options: TLSOptions
var _host := ""
var _tcp: StreamPeerTCP
var _tls: StreamPeerTLS
var _stream: StreamPeer
var _framing := Framing.new()
var _outbox := PackedByteArray()
var _sent_since_poll := false
var _connected := false
var _closing := false
var _close_started := 0


func _init(secure := false, tls_client_options: TLSOptions = null):
	_secure = secure
	_tls_options = tls_client_options


func connect_to_server(host: String, port: int) -> void:
	_reset()
	_closed = false
	_host = host

	var tcp := StreamPeerTCP.new()
	var err := tcp.connect_to_host(host, port)
	if err != OK:
		error.emit()
		_notify_closed()
		return
	_tcp = tcp


func poll(dt: float) -> void:
	for i in MAX_POLL_STEPS:
		if not poll_once(dt):
			break


func poll_once(_dt: float) -> bool:
	if _closing:
		return _poll_closing()
	if _tcp == null:
		return false

	# Deliver buffered frames before touching the socket again.
	var buffered := _framing.next_frame()
	if _framing.invalid:
		error.emit()
		_finish(false)
		return false
	if not buffered.is_empty():
		packet_received.emit(buffered)
		if _outbox.size() >= FLUSH_THRESHOLD:
			_flush()
		return true

	if _secure:
		_tcp.poll()
		if _tls == null:
			var tls := StreamPeerTLS.new()
			if tls.connect_to_stream(_tcp, _host, _tls_options) != OK:
				error.emit()
				_finish(false)
				return false
			_tls = tls
			return true

		_tls.poll()
		match _tls.get_status():
			StreamPeerTLS.STATUS_HANDSHAKING:
				return true
			StreamPeerTLS.STATUS_CONNECTED:
				_stream = _tls
			_:
				_handle_lost()
				return false
	else:
		_tcp.poll()
		match _tcp.get_status():
			StreamPeerTCP.STATUS_CONNECTING:
				return false
			StreamPeerTCP.STATUS_CONNECTED:
				_stream = _tcp
			_:
				_handle_lost()
				return false

	if _stream == null:
		return true

	if not _connected:
		_connected = true
		connected.emit()
		return true

	var available := _stream.get_available_bytes()
	if available > 0:
		var result := _stream.get_partial_data(available)
		if result[0] != OK:
			_handle_lost()
			return false
		var data: PackedByteArray = result[1]
		if not data.is_empty():
			_framing.feed(data)
			var frame := _framing.next_frame()
			if _framing.invalid:
				error.emit()
				_finish(false)
				return false
			if not frame.is_empty():
				packet_received.emit(frame)
				if _outbox.size() >= FLUSH_THRESHOLD:
					_flush()
			return true

	return _flush()


func send(buf: PackedByteArray) -> void:
	if _closing or _stream == null:
		return

	var framed := Framing.encode(buf)
	if _outbox.size() + framed.size() > MAX_PENDING_BYTES:
		error.emit()
		return

	_outbox.append_array(framed)
	if not _sent_since_poll or _outbox.size() >= FLUSH_THRESHOLD:
		_flush()
	_sent_since_poll = true


## Releases everything queued during this poll in one write. Called once by
## Client.poll() at the end of the tick; the next send may flush immediately.
func flush() -> void:
	_sent_since_poll = false
	if _closing or _stream == null:
		return
	_flush()


func close() -> void:
	if _closing:
		return

	_closing = true
	_close_started = Time.get_ticks_msec()

	if _tls != null and _connected:
		_tls.disconnect_from_stream()
		return

	_finish(false)


func _flush() -> bool:
	if _stream == null or _outbox.is_empty():
		return false

	var result := _stream.put_partial_data(_outbox)
	if result[0] != OK:
		if result[0] == ERR_BUSY:
			return false
		error.emit()
		_finish(false)
		return false

	var sent: int = result[1]
	if sent <= 0:
		return false
	if sent >= _outbox.size():
		_outbox.clear()
	else:
		_outbox = _outbox.slice(sent)
	return true


func _poll_closing() -> bool:
	if _tls != null:
		var status: int = _tls.get_status()
		if status == StreamPeerTLS.STATUS_CONNECTED or status == StreamPeerTLS.STATUS_HANDSHAKING:
			_tls.poll()
			status = _tls.get_status()
		if (
			status == StreamPeerTLS.STATUS_DISCONNECTED
			or status == StreamPeerTLS.STATUS_ERROR
			or status == StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH
			or Time.get_ticks_msec() - _close_started >= CLOSE_TIMEOUT_MS
		):
			_finish(false)
			return false
		return true

	_finish(false)
	return false


func _handle_lost() -> void:
	if _connected:
		_finish(true)
	else:
		error.emit()
		_finish(false)


func _finish(notify_disconnect: bool) -> void:
	var was_connected := _connected
	_connected = false
	_closing = false
	_stream = null

	if _tls != null:
		_tls.disconnect_from_stream()
		_tls = null
	if _tcp != null:
		_tcp.disconnect_from_host()
		_tcp = null

	_framing.clear()
	_outbox.clear()
	_sent_since_poll = false

	if notify_disconnect and was_connected:
		disconnected.emit()
	_notify_closed()


func _reset() -> void:
	if _tls != null:
		_tls.disconnect_from_stream()
	if _tcp != null:
		_tcp.disconnect_from_host()

	_connected = false
	_closing = false
	_close_started = 0
	_stream = null
	_tls = null
	_tcp = null
	_framing.clear()
	_outbox.clear()
	_sent_since_poll = false

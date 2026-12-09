extends RefCounted

## Length-prefixed framing for the raw TCP transport.
##
## Each Courier packet travels as a 4-byte big-endian length followed by that
## many bytes. [method next_frame] returns one complete packet at a time and sets
## [member invalid] when the header is zero or larger than
## [constant Protocol.MAX_PACKET_SIZE].

const Protocol = preload("res://addons/courier/core/protocol.gd")
const HEADER := 4

## Set by [method next_frame] when the peer sent an invalid length header.
var invalid := false

var _buffer := PackedByteArray()
var _offset := 0


static func encode(packet: PackedByteArray) -> PackedByteArray:
	var framed := PackedByteArray()
	framed.resize(HEADER)
	framed.encode_u32(0, packet.size())
	framed.append_array(packet)
	return framed


func clear() -> void:
	_buffer.clear()
	_offset = 0
	invalid = false


func feed(data: PackedByteArray) -> void:
	if data.is_empty():
		return
	if _offset > 0:
		_buffer = _buffer.slice(_offset)
		_offset = 0
	_buffer.append_array(data)


## Returns the next complete packet, or an empty array when more bytes are
## needed. Check [member invalid] after an empty result.
func next_frame() -> PackedByteArray:
	invalid = false
	if _buffer.size() - _offset < HEADER:
		return PackedByteArray()

	var size := _buffer.decode_u32(_offset)
	if size == 0 or size > Protocol.MAX_PACKET_SIZE:
		invalid = true
		return PackedByteArray()

	var start := _offset + HEADER
	if _buffer.size() - start < size:
		return PackedByteArray()

	var frame := _buffer.slice(start, start + size)
	_offset = start + size
	if _offset >= _buffer.size():
		_buffer.clear()
		_offset = 0
	return frame

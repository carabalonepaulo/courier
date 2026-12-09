extends RefCounted

## Wire protocol constants and helpers shared by both peers.

## Bump this whenever the packet layout changes.
const PROTOCOL_VERSION := 1

## Packets larger than this are rejected by the server before deserialization.
const MAX_PACKET_SIZE := 8 * 1024 * 1024

## Safety cap for a single poll when the budget is disabled or a transport keeps
## reporting work. The time budget is enforced by Client/Server.poll().
const MAX_POLL_STEPS := 4096

## Packet actions. EXEC is a one-way call. INVOKE waits for RESULT or ERROR.
enum {
	EXEC,
	INVOKE,
	RESULT,
	ERROR,
	HELLO,
	HELLO_ACK,
	REJECT,
}

## Error codes carried by [code]ERROR[/code] packets and by the peer error signal.
enum ErrorCode {
	PROTOCOL,          ## Malformed or unexpected packet.
	VERSION_MISMATCH,  ## Peer uses a different PROTOCOL_VERSION.
	UNKNOWN_FUNCTION,  ## Requested ns_name/function is not registered.
	INVALID_ARGUMENTS, ## Argument count or type does not match the function.
	TIMEOUT,           ## invoke() exceeded its timeout.
	DISCONNECTED,      ## Connection or peer is gone.
	UNKNOWN_TASK,      ## Result for a task that is not pending.
	BUSY,              ## Per-client pending-call limit reached.
	INTERNAL,          ## Transport or implementation error.
}

const ERROR_NAMES := [
	"protocol",
	"version_mismatch",
	"unknown_function",
	"invalid_arguments",
	"timeout",
	"disconnected",
	"unknown_task",
	"busy",
	"internal",
]


static func namespace_id(ns_name: StringName) -> int:
	return String(ns_name).hash()


static func function_id(method: StringName) -> int:
	return String(method).hash()


## Splits a full remote path ("ns_name.method") into [ns_id, fn_id].
## Returns an empty array when the path is malformed.
static func split_path(fn_path: StringName) -> Array[int]:
	var path := String(fn_path)
	var dot := path.rfind(".")
	if dot <= 0 or dot >= path.length() - 1:
		return []

	var ids: Array[int] = [
		namespace_id(path.substr(0, dot)),
		function_id(path.substr(dot + 1)),
	]
	return ids


static func is_int(value: Variant) -> bool:
	return typeof(value) == TYPE_INT


static func is_array(value: Variant) -> bool:
	return typeof(value) == TYPE_ARRAY


static func is_string(value: Variant) -> bool:
	return typeof(value) == TYPE_STRING


static func error_name(code: int) -> String:
	if code >= 0 and code < ERROR_NAMES.size():
		return ERROR_NAMES[code]
	return "error_%d" % code

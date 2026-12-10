extends Node

## Native Godot @rpc endpoint used as a control in the benchmark. The same
## script runs on both peers, like a normal networked scene: invoke() sends
## bench_echo_int with a token, and the peer answers with bench_result.

class Task extends RefCounted:
	signal done

	var value: Variant

var _pending: Dictionary[int, Task] = {}
var _next_token := 0
var _exec_count := 0
var _exec_last := 0


func exec(value: int) -> void:
	rpc_id(1, "bench_exec_int", value)


func get_exec_count() -> int:
	return _exec_count


func reset_exec_count() -> void:
	_exec_count = 0
	_exec_last = 0


func invoke(value: int) -> int:
	var task := Task.new()
	var token := _next_token
	_next_token += 1
	_pending[token] = task
	rpc_id(1, "bench_echo_int", value, token)
	await task.done
	return task.value


@rpc("any_peer", "call_remote", "reliable")
func bench_echo_int(value: int, token: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	rpc_id(sender, "bench_result", token, value)


@rpc("any_peer", "call_remote", "reliable")
func bench_exec_int(value: int) -> void:
	_exec_count += 1
	_exec_last = value


@rpc("any_peer", "call_remote", "reliable")
func bench_result(token: int, value: int) -> void:
	var task: Task = _pending.get(token)
	if task == null:
		return
	task.value = value
	task.done.emit()

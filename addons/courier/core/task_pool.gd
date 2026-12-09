extends RefCounted

## Per-peer pool of pending invokes with a free list of Task objects.
##
## There is no fixed ceiling: [member max_active] limits concurrent pending
## calls (0 means unlimited), while completed Task instances are reused.

const Task = preload("res://addons/courier/core/task.gd")
const Protocol = preload("res://addons/courier/core/protocol.gd")

var max_active := 0

var _active: Dictionary[int, Task] = {}
var _free: Array[Task] = []
var _next_id := 1


## Allocates a task or returns null when [member max_active] is reached.
func acquire(path: String, deadline := 0) -> Task:
	if max_active > 0 and _active.size() >= max_active:
		return null

	var task: Task
	if _free.is_empty():
		task = Task.new()
	else:
		task = _free.pop_back()
		task.reset()

	task.id = _next_id
	_next_id += 1
	if _next_id >= 0x7FFFFFFF:
		_next_id = 1
	task.path = path
	task.deadline = deadline
	_active[task.id] = task
	return task


## Returns the task object to the free list. Normally called by the coroutine
## awaiting [signal Task.done] after it resumes.
func release(task: Task) -> void:
	if task == null:
		return

	_active.erase(task.id)
	if not _free.has(task):
		_free.push_back(task)


## Completes a pending task exactly once.
func complete(task: Task, value: Variant) -> void:
	if task == null or task.completed:
		return

	_active.erase(task.id)
	task.complete(value)


func get_task(id: int) -> Task:
	return _active.get(id)


func size() -> int:
	return _active.size()


func free_count() -> int:
	return _free.size()


## Expires tasks whose deadline has passed. [param report] receives
## (code, message) for each expired task.
func expire(now: int, report: Callable) -> void:
	for id in _active.keys():
		var task: Task = _active[id]
		if task.deadline <= 0 or now < task.deadline:
			continue

		_active.erase(id)
		if report.is_valid():
			report.call(Protocol.ErrorCode.TIMEOUT, "invoke timed out: %s" % task.path)
		task.complete(null)


## Fails every pending task (disconnect, stop, restart).
func fail_all(report: Callable, code: int, reason: String) -> void:
	for id in _active.keys():
		var task: Task = _active[id]
		_active.erase(id)
		if report.is_valid():
			report.call(code, "%s: %s" % [reason, task.path])
		task.complete(null)


## Drops every pending task without emitting errors. Used only on shutdown.
func clear() -> void:
	for id in _active.keys():
		var task: Task = _active[id]
		_active.erase(id)
		task.complete(null)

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
var _next_deadline := 0


## Allocates a task or returns null when [member max_active] is reached.
func acquire(path: StringName, deadline := 0) -> Task:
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
	if deadline > 0 and (_next_deadline == 0 or deadline < _next_deadline):
		_next_deadline = deadline
	return task


## Returns the task object to the free list. Normally called by the coroutine
## awaiting [signal Task.done] after it resumes.
func release(task: Task) -> void:
	if task == null or task.pooled:
		return

	task.pooled = true
	_active.erase(task.id)
	_free.push_back(task)


## Completes a pending task exactly once.
func complete(task: Task, value: Variant) -> void:
	if task == null or task.completed:
		return

	_active.erase(task.id)
	task.complete(value)


func get_task(id: int) -> Task:
	return _active.get(id)


## Removes and returns a pending task, or null if the id is unknown/late.
func take(id: int) -> Task:
	var task: Task = _active.get(id)
	if task == null:
		return null
	_active.erase(id)
	return task


func size() -> int:
	return _active.size()


func free_count() -> int:
	return _free.size()


## Expires tasks whose deadline has passed. [param report] receives
## (code, message) for each expired task.
func expire(now: int, report: Callable) -> void:
	# _next_deadline is a lower bound: it can be in the past after the earliest
	# task completes early, but never later than the earliest pending deadline.
	if _active.is_empty():
		_next_deadline = 0
		return
	if _next_deadline == 0 or now < _next_deadline:
		return

	var next := 0
	for id in _active.keys():
		var task = _active.get(id)
		if task == null or task.deadline <= 0:
			continue

		if now >= task.deadline:
			_active.erase(id)
			if report.is_valid():
				report.call(Protocol.ErrorCode.TIMEOUT, "invoke timed out: %s" % task.path)
			task.complete(null)
		elif next == 0 or task.deadline < next:
			next = task.deadline

	_next_deadline = next


## Fails every pending task (disconnect, stop, restart).
func fail_all(report: Callable, code: int, reason: String) -> void:
	_next_deadline = 0
	for id in _active.keys():
		var task = _active.get(id)
		if task == null:
			continue
		_active.erase(id)
		if report.is_valid():
			report.call(code, "%s: %s" % [reason, task.path])
		task.complete(null)


## Drops every pending task without emitting errors. Used only on shutdown.
func clear() -> void:
	_next_deadline = 0
	for id in _active.keys():
		var task = _active.get(id)
		if task == null:
			continue
		_active.erase(id)
		task.complete(null)

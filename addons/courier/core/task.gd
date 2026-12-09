extends RefCounted

## A single pending invoke. Task objects are pooled by TaskPool; ids are never
## reused, so a late RESULT can never resolve a newer call.

signal done(value: Variant)

var id := 0
var path: StringName = &""
var deadline := 0
var completed := false
var pooled := false
var result: Variant = null


func complete(value: Variant) -> void:
	if completed:
		return
	completed = true
	result = value
	done.emit(value)


func reset() -> void:
	id = 0
	path = &""
	deadline = 0
	completed = false
	pooled = false
	result = null

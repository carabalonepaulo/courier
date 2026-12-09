extends RefCounted

## Namespace/function registry with cached callable metadata.
##
## The wire only carries 32-bit ids, so registration stores the human names to
## detect hash collisions instead of silently calling the wrong function.

const Protocol = preload("res://addons/courier/core/protocol.gd")


class MethodInfo extends RefCounted:
	var callable: Callable
	var ns_name := ""
	var method := ""
	var path := ""
	var args_ty: Array[int] = []
	var min_args := 0
	var max_args := 0
	var vararg := false
	var simple := true
	var has_untyped := false
	var has_float := false


var _namespaces: Dictionary[int, Dictionary] = {}
## Flat (ns_id, fn_id) -> MethodInfo table. Hot dispatch reads this directly.
var functions: Dictionary[int, MethodInfo] = {}


## Registers every callable in [param remote_funcs] under [param ns_name].
## Returns one human-readable error per rejected entry; an empty array means
## everything was registered.
func register(ns_name: StringName, remote_funcs: Array) -> Array[String]:
	var errors: Array[String] = []

	for entry in remote_funcs:
		if not entry is Callable:
			errors.push_back("register(%s): entry is not a Callable" % ns_name)
			continue

		var fn := entry as Callable
		var method := fn.get_method()
		if method == &"<anonymous lambda>":
			errors.push_back(
				"register(%s): anonymous lambdas need register_path(fn_path, callable)" % ns_name
			)
			continue

		var error := _register(ns_name, method, fn)
		if error != "":
			errors.push_back(error)

	return errors


## Registers one callable under the exact path "namespace.method". Use this for
## anonymous lambdas or when the method name is not the desired remote name.
func register_path(fn_path: StringName, fn: Callable) -> String:
	var path := String(fn_path)
	var dot := path.rfind(".")
	if dot <= 0 or dot >= path.length() - 1:
		return "register_path('%s'): expected 'namespace.method'" % path

	return _register(
		StringName(path.substr(0, dot)),
		StringName(path.substr(dot + 1)),
		fn
	)


func unregister(ns_name: StringName, remote_funcs: Array) -> void:
	for entry in remote_funcs:
		if not entry is Callable:
			continue
		unregister_path("%s.%s" % [ns_name, (entry as Callable).get_method()])


func unregister_path(fn_path: StringName) -> void:
	var path := String(fn_path)
	var dot := path.rfind(".")
	if dot <= 0 or dot >= path.length() - 1:
		return

	var ns_id := Protocol.namespace_id(StringName(path.substr(0, dot)))
	var fn_id := Protocol.function_id(StringName(path.substr(dot + 1)))
	var ns = _namespaces.get(ns_id)
	if ns == null:
		return

	var funcs: Dictionary = ns["funcs"]
	funcs.erase(fn_id)
	functions.erase(_key(ns_id, fn_id))
	if funcs.is_empty():
		_namespaces.erase(ns_id)


func lookup(ns_id: int, fn_id: int) -> MethodInfo:
	return functions.get((ns_id << 32) | (fn_id & 0xFFFFFFFF))


func clear() -> void:
	_namespaces.clear()
	functions.clear()


static func _key(ns_id: int, fn_id: int) -> int:
	return (ns_id << 32) | (fn_id & 0xFFFFFFFF)


## True when [param args] is acceptable for [param info]. Untyped parameters
## accept any value; ints are accepted where a float is expected.
func validate(info: MethodInfo, args: Array) -> bool:
	var count := args.size()
	if count < info.min_args:
		return false
	if info.max_args >= 0 and count > info.max_args:
		return false

	var types := info.args_ty
	if info.simple:
		# Fully typed, no untyped parameters and no float promotion.
		for i in count:
			if typeof(args[i]) != types[i]:
				return false
		return true

	var checked := mini(count, types.size())
	if not info.has_untyped:
		# Float promotion only (or a vararg with fully typed fixed args).
		for i in checked:
			var expected: int = types[i]
			var actual := typeof(args[i])
			if actual == expected:
				continue
			if expected == TYPE_FLOAT and actual == TYPE_INT:
				continue
			return false
		return true

	if not info.has_float:
		# Untyped wildcard only.
		for i in checked:
			var expected: int = types[i]
			if expected == TYPE_NIL:
				continue
			if typeof(args[i]) != expected:
				return false
		return true

	for i in checked:
		var expected: int = types[i]
		if expected == TYPE_NIL:
			continue

		var actual := typeof(args[i])
		if actual == expected:
			continue
		if expected == TYPE_FLOAT and actual == TYPE_INT:
			continue

		return false

	return true


func _register(ns_name: StringName, method: StringName, fn: Callable) -> String:
	var ns_text := String(ns_name)
	var method_name := String(method)
	var ns_id := Protocol.namespace_id(ns_name)
	var fn_id := Protocol.function_id(method)

	var ns = _namespaces.get(ns_id)
	if ns == null:
		ns = {"name": ns_text, "funcs": {}}
		_namespaces[ns_id] = ns
	elif ns["name"] != ns_text:
		return "namespace id collision: '%s' and '%s' (%d)" % [ns["name"], ns_text, ns_id]

	var funcs: Dictionary = ns["funcs"]
	var existing = funcs.get(fn_id)
	if existing != null and existing.method != method_name:
		return "function id collision in '%s': '%s' and '%s' (%d)" % [
			ns_text,
			existing.method,
			method_name,
			fn_id,
		]

	var info := _make_method_info(fn, ns_text, method_name)
	funcs[fn_id] = info
	functions[_key(ns_id, fn_id)] = info
	return ""


func _make_method_info(fn: Callable, ns_text: String, method_name: String) -> MethodInfo:
	var info := MethodInfo.new()
	info.callable = fn
	info.ns_name = ns_text
	info.method = method_name
	info.path = "%s.%s" % [ns_text, method_name]

	var actual_method := fn.get_method()
	var obj := fn.get_object()
	var bound := fn.get_bound_arguments_count()

	# Normal object methods give us exact argument types, optional argument
	# counts and the vararg flag.
	if obj != null and actual_method != &"<anonymous lambda>":
		for entry in obj.get_method_list():
			if String(entry["name"]) != String(actual_method):
				continue

			var total: int = entry["args"].size()
			var defaults: int = entry["default_args"].size()
			var max_args := maxi(0, total - bound)
			info.vararg = (int(entry["flags"]) & METHOD_FLAG_VARARG) != 0
			info.max_args = -1 if info.vararg else max_args
			info.min_args = clampi(total - defaults - bound, 0, max_args)
			info.simple = not info.vararg

			for i in range(bound, total):
				var arg_type := int(entry["args"][i]["type"])
				info.args_ty.push_back(arg_type)
				if arg_type == TYPE_NIL:
					info.has_untyped = true
					info.simple = false
				elif arg_type == TYPE_FLOAT:
					info.has_float = true
					info.simple = false
			return info

	# Lambdas and other callables without introspectable metadata: validate the
	# argument count only. get_argument_count() already excludes bound arguments.
	var count := fn.get_argument_count()
	info.vararg = false
	info.simple = false
	info.has_untyped = true
	info.min_args = count
	info.max_args = count
	for i in count:
		info.args_ty.push_back(TYPE_NIL)
	return info

extends SceneTree

## Builds dist/courier-<version>.zip with the addon tree at its root:
## addons/courier/...
##
## Run with:
##   godot --headless --path . --script res://tools/build.gd

const CourierLib = preload("res://addons/courier/courier.gd")

const ADDON_DIR := "res://addons/courier"
const DIST_DIR := "res://dist"


func _initialize() -> void:
	var err := _build()
	quit(0 if err == OK else 1)


func _build() -> Error:
	var version: String = CourierLib.VERSION
	var zip_res := "%s/courier-%s.zip" % [DIST_DIR, version]
	var zip_abs := ProjectSettings.globalize_path(zip_res)
	var dist_abs := ProjectSettings.globalize_path(DIST_DIR)

	var dir_err := DirAccess.make_dir_recursive_absolute(dist_abs)
	if dir_err != OK and dir_err != ERR_ALREADY_EXISTS:
		push_error("could not create dist directory: %s" % error_string(dir_err))
		return dir_err

	if FileAccess.file_exists(zip_res):
		DirAccess.remove_absolute(zip_abs)

	var files: Array[String] = []
	_collect(ADDON_DIR, files)
	files.sort()

	if files.is_empty():
		push_error("no files found in %s" % ADDON_DIR)
		return ERR_FILE_NOT_FOUND

	var packer := ZIPPacker.new()
	var open_err := packer.open(zip_abs)
	if open_err != OK:
		push_error("could not open zip: %s" % error_string(open_err))
		return open_err

	for path in files:
		var entry := path.trim_prefix("res://")
		var start_err := packer.start_file(entry)
		if start_err != OK:
			push_error("could not start %s: %s" % [entry, error_string(start_err)])
			packer.close()
			return start_err

		var data := FileAccess.get_file_as_bytes(path)
		var write_err := packer.write_file(data)
		if write_err != OK:
			push_error("could not write %s: %s" % [entry, error_string(write_err)])
			packer.close()
			return write_err

		var close_err := packer.close_file()
		if close_err != OK:
			push_error("could not finish %s: %s" % [entry, error_string(close_err)])
			packer.close()
			return close_err

	packer.close()

	print("built %s (%d files, %.1f KiB)" % [
		zip_res,
		files.size(),
		FileAccess.get_file_as_bytes(zip_res).size() / 1024.0,
	])
	return OK


func _collect(dir_path: String, out: Array[String]) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return

	for file in dir.get_files():
		# Godot generates .uid sidecars; they are not part of the bundle.
		if file.ends_with(".uid"):
			continue
		out.push_back(dir_path.path_join(file))

	for sub in dir.get_directories():
		_collect(dir_path.path_join(sub), out)

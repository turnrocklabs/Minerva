class_name StreamDeckPluginInstaller
extends RefCounted

## Installs the Stream Deck plugin folder that scripts/build-streamdeck-plugin.py
## builds into the Stream Deck app's plugins directory (macOS, Windows) or
## OpenDeck's (Linux), replacing any earlier install.
##
## A packaged build carries the folder beside its executable, or in
## Contents/Resources on macOS (staged by the Build Project workflow); a source
## run uses plugins/elgato/build from build-extensions --streamdeck-only.

const PLUGIN_FOLDER := "com.minerva.streamdeck.sdPlugin"
const STAGING_FOLDER := "." + PLUGIN_FOLDER + ".installing"
const PREVIOUS_FOLDER := "." + PLUGIN_FOLDER + ".previous"
const CODE_PATH_KEYS := {"macOS": "CodePathMac", "Windows": "CodePathWin", "Linux": "CodePathLin"}
const ANY_EXECUTE := FileAccess.UNIX_EXECUTE_OWNER | FileAccess.UNIX_EXECUTE_GROUP | FileAccess.UNIX_EXECUTE_OTHER
const SOURCE_BUILD_HINT := "Build it with scripts/build-extensions.sh --streamdeck-only " \
	+ "(Windows: scripts\\build-extensions.ps1 -StreamDeckOnly), then try again."


class Result:
	extends RefCounted
	var ok: bool = false
	var message: String = ""
	## The installed plugin folder when ok.
	var path: String = ""
	## The app that loads the plugin, for "restart <app>" guidance.
	var host_app: String = ""

	static func failure(text: String) -> Result:
		var result := Result.new()
		result.message = text
		return result


## The facts install() reads about this process, collected in one place so
## tests can describe any platform and layout.
static func environment_for_this_build() -> Dictionary:
	return {
		"os_name": OS.get_name(),
		"from_source": OS.has_feature("editor"),
		"executable_dir": OS.get_executable_path().get_base_dir(),
		"project_dir": ProjectSettings.globalize_path("res://"),
		"home": OS.get_environment("HOME"),
		"appdata": OS.get_environment("APPDATA"),
	}


static func plugin_source(env: Dictionary) -> String:
	if env.from_source:
		return String(env.project_dir).path_join("../plugins/elgato/build") \
			.path_join(PLUGIN_FOLDER).simplify_path()
	if env.os_name == "macOS":
		return String(env.executable_dir).path_join("../Resources/streamdeck") \
			.path_join(PLUGIN_FOLDER).simplify_path()
	return String(env.executable_dir).path_join("streamdeck").path_join(PLUGIN_FOLDER)


## {"app", "plugins"} for the app that would load the plugin, or {"error"}
## when that app does not appear to be installed.
static func plugins_destination(env: Dictionary) -> Dictionary:
	var candidates: Array[Dictionary] = []
	match String(env.os_name):
		"macOS":
			var root := String(env.home).path_join("Library/Application Support/com.elgato.StreamDeck")
			candidates.append({"app": "Stream Deck", "root": root, "plugins": root.path_join("Plugins")})
		"Windows":
			var root := String(env.appdata).path_join("Elgato/StreamDeck")
			candidates.append({"app": "Stream Deck", "root": root, "plugins": root.path_join("Plugins")})
		"Linux":
			var flatpak := String(env.home).path_join(".var/app/me.amankhanna.opendeck")
			candidates.append({"app": "OpenDeck", "root": flatpak,
				"plugins": flatpak.path_join("config/opendeck/plugins")})
			var native := String(env.home).path_join(".config/opendeck")
			candidates.append({"app": "OpenDeck", "root": native, "plugins": native.path_join("plugins")})
		_:
			return {"error": "Stream Deck plugins are not supported on %s." % env.os_name}
	var looked: PackedStringArray = []
	for candidate in candidates:
		if DirAccess.dir_exists_absolute(candidate.root):
			return {"app": candidate.app, "plugins": candidate.plugins}
		looked.append(candidate.root)
	return {"error": "%s does not appear to be installed (looked for %s). Install and start it once, then try again." \
		% [candidates[0].app, " and ".join(looked)]}


static func install(env: Dictionary) -> Result:
	var code_key: String = CODE_PATH_KEYS.get(env.os_name, "")
	if code_key.is_empty():
		return Result.failure("Stream Deck plugins are not supported on %s." % env.os_name)
	var source := plugin_source(env)
	var source_problem := _source_problem(source, code_key, env)
	if not source_problem.is_empty():
		return Result.failure(source_problem)
	var destination := plugins_destination(env)
	if destination.has("error"):
		return Result.failure(destination.error)
	var plugins_dir: String = destination.plugins
	var err := DirAccess.make_dir_recursive_absolute(plugins_dir)
	if err != OK:
		return Result.failure("Could not create %s: %s" % [plugins_dir, error_string(err)])

	var staging := plugins_dir.path_join(STAGING_FOLDER)
	var installed := plugins_dir.path_join(PLUGIN_FOLDER)
	var previous := plugins_dir.path_join(PREVIOUS_FOLDER)
	for leftover in [staging, previous]:
		err = _remove_tree(leftover)
		if err != OK:
			return Result.failure("Could not remove %s left by an earlier install: %s" % [leftover, error_string(err)])
	var copy_problem := _copy_tree(source, staging, env.os_name != "Windows")
	if not copy_problem.is_empty():
		_remove_tree(staging)
		return Result.failure("Could not copy the plugin: %s" % copy_problem)

	if DirAccess.dir_exists_absolute(installed):
		err = DirAccess.rename_absolute(installed, previous)
		if err != OK:
			_remove_tree(staging)
			return Result.failure("Could not replace the installed plugin at %s (%s). Quit %s and try again." \
				% [installed, error_string(err), destination.app])
	err = DirAccess.rename_absolute(staging, installed)
	if err != OK:
		if DirAccess.dir_exists_absolute(previous):
			DirAccess.rename_absolute(previous, installed)
		_remove_tree(staging)
		return Result.failure("Could not move the plugin into %s: %s" % [installed, error_string(err)])
	_remove_tree(previous)

	var installed_problem := _source_problem(installed, code_key, env)
	if not installed_problem.is_empty():
		return Result.failure("The installed plugin is incomplete: %s" % installed_problem)
	var result := Result.new()
	result.ok = true
	result.path = installed
	result.host_app = destination.app
	return result


## Why SOURCE cannot be installed, or "" when it holds a manifest and the
## executable that manifest names for this platform.
static func _source_problem(source: String, code_key: String, env: Dictionary) -> String:
	if not DirAccess.dir_exists_absolute(source):
		if env.from_source:
			return "The Stream Deck plugin has not been built (expected %s). %s" % [source, SOURCE_BUILD_HINT]
		return ("This Minerva build does not include the Stream Deck plugin (expected %s). "
			+ "A local export can add it with: python3 scripts/build-streamdeck-plugin.py --out \"%s\"") \
			% [source, source.get_base_dir()]
	var manifest_path := source.path_join("manifest.json")
	var manifest: Variant = JSON.parse_string(FileAccess.get_file_as_string(manifest_path))
	if not (manifest is Dictionary) or String(manifest.get(code_key, "")).is_empty():
		return "%s has no %s entry." % [manifest_path, code_key]
	var executable := source.path_join(String(manifest[code_key]))
	if not FileAccess.file_exists(executable):
		return "The plugin's executable is missing (expected %s)." % executable
	if env.os_name != "Windows" and (FileAccess.get_unix_permissions(executable) & ANY_EXECUTE) == 0:
		return "The plugin's executable is not executable: %s" % executable
	return ""


## Copies FROM into a new directory TO. Keeps each file's permissions when
## keep_permissions, since DirAccess.copy_absolute would otherwise drop the
## executable bit. Returns "" or what failed.
static func _copy_tree(from: String, to: String, keep_permissions: bool) -> String:
	var err := DirAccess.make_dir_recursive_absolute(to)
	if err != OK:
		return "%s: %s" % [to, error_string(err)]
	var dir := DirAccess.open(from)
	if dir == null:
		return "%s: %s" % [from, error_string(DirAccess.get_open_error())]
	for name in dir.get_directories():
		var nested := _copy_tree(from.path_join(name), to.path_join(name), keep_permissions)
		if not nested.is_empty():
			return nested
	for name in dir.get_files():
		var source_file := from.path_join(name)
		var mode: int = FileAccess.get_unix_permissions(source_file) if keep_permissions else -1
		err = DirAccess.copy_absolute(source_file, to.path_join(name), mode)
		if err != OK:
			return "%s: %s" % [source_file, error_string(err)]
	return ""


## Deletes one of the installer's own folders. Refuses any other name so a
## wrong path can never delete something the installer did not create.
static func _remove_tree(path: String) -> Error:
	if not path.get_file() in [PLUGIN_FOLDER, STAGING_FOLDER, PREVIOUS_FOLDER]:
		return ERR_INVALID_PARAMETER
	if not DirAccess.dir_exists_absolute(path):
		return OK
	return _remove_contents_then(path)


static func _remove_contents_then(path: String) -> Error:
	var dir := DirAccess.open(path)
	if dir == null:
		return DirAccess.get_open_error()
	dir.include_hidden = true
	for name in dir.get_directories():
		var child := path.path_join(name)
		var err: Error
		if dir.is_link(name):
			err = DirAccess.remove_absolute(child)
		else:
			err = _remove_contents_then(child)
		if err != OK:
			return err
	for name in dir.get_files():
		var err := DirAccess.remove_absolute(path.path_join(name))
		if err != OK:
			return err
	return DirAccess.remove_absolute(path)

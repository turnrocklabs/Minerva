extends SceneTree
## Where Tools > Install Stream Deck Plugin finds the plugin for each build
## layout, where it installs it on each platform, and that a reinstall leaves
## exactly the new folder with a runnable executable.

const Installer := preload("res://Scripts/Services/StreamDeck/StreamDeckPluginInstaller.gd")
const FOLDER := Installer.PLUGIN_FOLDER

var passed: int = 0
var failed: int = 0
var test_root: String = ""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	test_root = ProjectSettings.globalize_path("user://streamdeck_installer_test_%d" % Time.get_ticks_usec())
	_source_locations()
	_mac_reinstall_replaces_the_previous_install()
	_windows_install_into_appdata()
	_missing_host_app_is_reported_and_nothing_is_created()
	_unbuilt_source_names_the_build_command()
	_packaged_build_without_plugin_is_reported()
	_linux_prefers_flatpak_then_native_opendeck()
	_non_executable_binary_is_refused()
	_remove_test_root(test_root)
	print("=== Results: %d passed, %d failed ===" % [passed, failed])
	quit(1 if failed else 0)


func _source_locations() -> void:
	var source_run := {"os_name": "Linux", "from_source": true, "project_dir": "/repo/src/", "executable_dir": "/opt/godot"}
	check("source run uses plugins/elgato/build",
		Installer.plugin_source(source_run) == "/repo/plugins/elgato/build/" + FOLDER)
	var mac := {"os_name": "macOS", "from_source": false, "executable_dir": "/Applications/Minerva.app/Contents/MacOS"}
	check("packaged macOS uses Contents/Resources/streamdeck",
		Installer.plugin_source(mac) == "/Applications/Minerva.app/Contents/Resources/streamdeck/" + FOLDER)
	var linux := {"os_name": "Linux", "from_source": false, "executable_dir": "/opt/minerva"}
	check("packaged Linux uses streamdeck beside the executable",
		Installer.plugin_source(linux) == "/opt/minerva/streamdeck/" + FOLDER)


func _mac_reinstall_replaces_the_previous_install() -> void:
	var case_root := test_root.path_join("mac")
	var env := {"os_name": "macOS", "from_source": false, "home": case_root.path_join("home"),
		"executable_dir": case_root.path_join("Minerva.app/Contents/MacOS"), "appdata": ""}
	_make_plugin(Installer.plugin_source(env), "bin/minerva-plugin-mac", true)
	var plugins := case_root.path_join("home/Library/Application Support/com.elgato.StreamDeck/Plugins")
	_write(plugins.path_join(FOLDER).path_join("bin/stale-from-old-install"), "old")
	var result: Installer.Result = Installer.install(env)
	check("macOS install succeeds: " + result.message, result.ok)
	check("installs into the Stream Deck Plugins folder", result.path == plugins.path_join(FOLDER))
	check("names Stream Deck as the app to restart", result.host_app == "Stream Deck")
	check("reinstall removes files from the previous install",
		not FileAccess.file_exists(plugins.path_join(FOLDER).path_join("bin/stale-from-old-install")))
	var executable := plugins.path_join(FOLDER).path_join("bin/minerva-plugin-mac")
	check("executable copied", FileAccess.file_exists(executable))
	if OS.get_name() != "Windows":
		check("executable keeps its execute permission",
			(FileAccess.get_unix_permissions(executable) & Installer.ANY_EXECUTE) != 0)
	check("icon copied", FileAccess.file_exists(plugins.path_join(FOLDER).path_join("assets/icon.png")))
	check("no staging or previous folder left behind",
		_directories_including_hidden(plugins) == PackedStringArray([FOLDER]))


func _windows_install_into_appdata() -> void:
	var case_root := test_root.path_join("windows")
	var env := {"os_name": "Windows", "from_source": false, "home": "",
		"executable_dir": case_root.path_join("Minerva"), "appdata": case_root.path_join("AppData/Roaming")}
	_make_plugin(Installer.plugin_source(env), "bin/minerva-plugin.exe", false)
	DirAccess.make_dir_recursive_absolute(case_root.path_join("AppData/Roaming/Elgato/StreamDeck"))
	var result: Installer.Result = Installer.install(env)
	check("Windows install succeeds: " + result.message, result.ok)
	check("installs into %APPDATA%/Elgato/StreamDeck/Plugins",
		result.path == case_root.path_join("AppData/Roaming/Elgato/StreamDeck/Plugins").path_join(FOLDER))


func _missing_host_app_is_reported_and_nothing_is_created() -> void:
	var case_root := test_root.path_join("no-stream-deck")
	var env := {"os_name": "macOS", "from_source": false, "home": case_root.path_join("home"),
		"executable_dir": case_root.path_join("Minerva.app/Contents/MacOS"), "appdata": ""}
	_make_plugin(Installer.plugin_source(env), "bin/minerva-plugin-mac", true)
	var result: Installer.Result = Installer.install(env)
	check("refuses when Stream Deck is not installed", not result.ok
		and result.message.contains("Stream Deck does not appear to be installed"))
	check("creates no Stream Deck folders", not DirAccess.dir_exists_absolute(case_root.path_join("home/Library")))


func _unbuilt_source_names_the_build_command() -> void:
	var env := {"os_name": "Linux", "from_source": true, "project_dir": test_root.path_join("repo/src"),
		"executable_dir": "", "home": test_root.path_join("unused"), "appdata": ""}
	var result: Installer.Result = Installer.install(env)
	check("source run without a build names the build command", not result.ok
		and result.message.contains("build-extensions.sh --streamdeck-only"))


func _packaged_build_without_plugin_is_reported() -> void:
	var env := {"os_name": "Linux", "from_source": false, "executable_dir": test_root.path_join("bare-export"),
		"home": test_root.path_join("unused"), "appdata": ""}
	var result: Installer.Result = Installer.install(env)
	check("packaged build without the plugin says so and names the folder", not result.ok
		and result.message.contains("does not include the Stream Deck plugin")
		and result.message.contains(test_root.path_join("bare-export/streamdeck")))


func _linux_prefers_flatpak_then_native_opendeck() -> void:
	var home := test_root.path_join("linux-home")
	var env := {"os_name": "Linux", "home": home}
	check("no OpenDeck is reported", Installer.plugins_destination(env).has("error"))
	DirAccess.make_dir_recursive_absolute(home.path_join(".config/opendeck"))
	check("native OpenDeck config folder is used when it is the only one",
		Installer.plugins_destination(env).get("plugins", "") == home.path_join(".config/opendeck/plugins"))
	DirAccess.make_dir_recursive_absolute(home.path_join(".var/app/me.amankhanna.opendeck"))
	check("Flatpak OpenDeck is preferred when present",
		Installer.plugins_destination(env).get("plugins", "")
			== home.path_join(".var/app/me.amankhanna.opendeck/config/opendeck/plugins"))


func _non_executable_binary_is_refused() -> void:
	if OS.get_name() == "Windows":
		return
	var case_root := test_root.path_join("not-executable")
	var env := {"os_name": "Linux", "from_source": false, "executable_dir": case_root.path_join("export"),
		"home": case_root.path_join("home"), "appdata": ""}
	_make_plugin(Installer.plugin_source(env), "bin/minerva-plugin-linux", false)
	DirAccess.make_dir_recursive_absolute(case_root.path_join("home/.config/opendeck"))
	var result: Installer.Result = Installer.install(env)
	check("refuses a plugin whose executable lost its execute bit", not result.ok
		and result.message.contains("not executable"))


func _make_plugin(folder: String, executable: String, mark_executable: bool) -> void:
	_write(folder.path_join("manifest.json"), JSON.stringify({
		"CodePathMac": "bin/minerva-plugin-mac",
		"CodePathWin": "bin/minerva-plugin.exe",
		"CodePathLin": "bin/minerva-plugin-linux",
	}))
	_write(folder.path_join(executable), "binary")
	_write(folder.path_join("assets/icon.png"), "png")
	var mode := FileAccess.UNIX_READ_OWNER | FileAccess.UNIX_WRITE_OWNER | FileAccess.UNIX_READ_GROUP \
		| FileAccess.UNIX_READ_OTHER
	if mark_executable:
		mode |= Installer.ANY_EXECUTE
	if OS.get_name() != "Windows":
		FileAccess.set_unix_permissions(folder.path_join(executable), mode)


func _write(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()


func _directories_including_hidden(path: String) -> PackedStringArray:
	var dir := DirAccess.open(path)
	dir.include_hidden = true
	return dir.get_directories()


func _remove_test_root(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	for name in dir.get_directories():
		_remove_test_root(path.path_join(name))
	for name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(name))
	DirAccess.remove_absolute(path)


func check(label: String, ok: bool) -> void:
	print(("PASS: " if ok else "FAIL: ") + label)
	if ok:
		passed += 1
	else:
		failed += 1

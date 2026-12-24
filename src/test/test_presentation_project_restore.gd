extends Node
## Launch presentation_project_restore_e2e.tscn with a fresh isolated profile.
## Set MINERVA_TEST_PROFILE_ROOT and MINERVA_PRESENTATION_RELEASE_MANIFEST.
## The latter points to the unpacked Presentation 0.0.5 release manifest.

const DECK_FIXTURE := "res://test/fixtures/presentation/test_deck.mdeck"
const PLUGIN_ID := "presentation"
const RELEASE_VERSION := "0.0.5"


func _ready() -> void:
	_run.call_deferred()


func _run() -> void:
	var tree: SceneTree = get_tree()
	await tree.process_frame
	tree.create_timer(60).timeout.connect(func() -> void:
		printerr("FAIL: Presentation project restore timed out")
		tree.quit(1)
	)
	var passed: bool = await _round_trip()
	print("Presentation project restore: %s" % ("PASS" if passed else "FAIL"))
	tree.quit(0 if passed else 1)


func _round_trip() -> bool:
	var profile: String = OS.get_environment("MINERVA_TEST_PROFILE_ROOT").simplify_path().trim_suffix("/")
	if not _check(profile.is_absolute_path() and OS.get_user_data_dir().simplify_path().begins_with(profile + "/"), "use an isolated Minerva profile"):
		return false
	var manifest_path: String = OS.get_environment("MINERVA_PRESENTATION_RELEASE_MANIFEST")
	var manifest: Dictionary = _read(manifest_path)
	if not _check(manifest.get("id") == PLUGIN_ID and manifest.get("version") == RELEASE_VERSION, "use the unpacked Presentation 0.0.5 release"):
		return false
	var manager: PluginManager = SingletonObject.plugin_manager
	if not _check(manager.get_db().get_by_id(PLUGIN_ID) == null, "start without Presentation installed"):
		return false
	var menu := get_parent().find_child("ProjectManagement", true, false) as ProjectMenu
	if not _check(menu != null, "find the project menu"):
		return false

	var deck: Dictionary = _read(DECK_FIXTURE)
	var slides: Array = deck.get("slides", [])
	if not _check(slides.size() == 3, "read the three-slide fixture"):
		return false
	var entry: Dictionary = {
		"type": Editor.Type.PLUGIN_SCENE,
		"name": "Presentation restore",
		"file": null,
		"associated_object": null,
		"plugin_id": PLUGIN_ID,
		"panel_name": "slide_editor_panel",
		"plugin_version": RELEASE_VERSION,
		"plugin_state": {"version": 1, "payload": {"__panel_state": deck}},
		"sidecar_paths": [],
	}
	var workspace: String = "user://presentation-restore-%d" % Time.get_ticks_usec()
	if not _check(DirAccess.make_dir_recursive_absolute(workspace) == OK, "create the test workspace"):
		return false
	var project_path: String = workspace.path_join("original.minproj")
	var save_file: FileAccess = FileAccess.open(project_path, FileAccess.WRITE)
	if not _check(save_file != null, "write the original project"):
		return false
	save_file.store_string(JSON.stringify({"version": "2.0", "Editors": [entry]}))
	save_file.close()
	entry = _read(project_path)["Editors"][0]

	if not _check(await menu.open_project_given_path(project_path) == OK, "open the project without Presentation"):
		return false
	var missing: Editor = _find_presentation()
	if not _check(missing != null and missing.pending_plugin_entry == entry, "retain the original tab behind its placeholder"):
		return false
	var saved_path: String = workspace.path_join("saved.minproj")
	menu.save_path = saved_path
	await menu.save_project()
	if not _check(_read(saved_path).get("Editors") == [entry], "save the unchanged Presentation entry"):
		return false

	var installed: Dictionary = await manager.install_plugin(manifest_path, true, PluginDefinition.LANE_MARKETPLACE)
	if not _check(installed.get("ok", false) == true, "install Presentation from the release"):
		return false
	if not _check(await menu.open_project_given_path(saved_path) == OK, "reopen the saved project with Presentation"):
		return false
	var restored: Editor = _find_presentation()
	if not _check(restored != null and restored.pending_plugin_entry.is_empty(), "restore a working Presentation tab"):
		return false
	var restored_deck: Variant = PluginScenePanelHost.invoke_save(restored.plugin_scene_root, {})
	return _check(restored_deck == deck, "restore all slide and tile content")


func _find_presentation() -> Editor:
	for editor: Editor in SingletonObject.editor_pane.get_open_editors():
		if editor.plugin_id == PLUGIN_ID:
			return editor
	return null


func _read(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return data if data is Dictionary else {}


func _check(condition: bool, message: String) -> bool:
	if not condition:
		printerr("FAIL: " + message)
	return condition

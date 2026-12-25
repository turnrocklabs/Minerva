extends Node
## File > Open, host.editors.export and Edit in Graphics in the real MainScene.
## Launch image_viewer_e2e.tscn with MINERVA_TEST_PROFILE_ROOT and Graphics installed.

const PLUGIN_ID := "image_viewer_test"
const EXPORT_CAPABILITY := "host.editors.export"


func _ready() -> void:
	_run.call_deferred()


func _run() -> void:
	var tree: SceneTree = get_tree()
	await tree.process_frame
	var passed: bool = await _open_and_export()
	print("Image viewer file open/export/edit: %s" % ("PASS" if passed else "FAIL"))
	tree.quit(0 if passed else 1)


func _open_and_export() -> bool:
	var profile: String = OS.get_environment("MINERVA_TEST_PROFILE_ROOT").simplify_path().trim_suffix("/")
	if not _check(profile.is_absolute_path() and OS.get_user_data_dir().simplify_path().begins_with(profile + "/"), "use an isolated Minerva profile"):
		return false
	var source := Image.create_empty(2107, 1173, false, Image.FORMAT_RGBA8)
	source.fill(Color(0.12, 0.3, 0.57, 0.87))
	source.fill_rect(Rect2i(41, 25, 536, 338), Color.ORANGE)
	source.fill_rect(Rect2i(1291, 379, 790, 738), Color.MEDIUM_AQUAMARINE)
	var path: String = ProjectSettings.globalize_path("user://viewer-wide.png")
	if not _check(source.save_png(path) == OK, "write the wide source image"):
		return false

	var menu: Node = get_parent().find_child("menuMain", true, false)
	var dialog := get_parent().find_child("fdgOpenFile", true, false) as FileDialog
	if not _check(menu != null and dialog != null, "find the File > Open dialog"):
		return false
	menu.call("_on_file_index_pressed", 1)
	dialog.files_selected.emit(PackedStringArray([path]))
	dialog.hide()
	await get_tree().process_frame
	var selected := SingletonObject.editor_pane.Tabs.get_current_tab_control() as Editor
	if not _check(selected != null and selected.type == Editor.Type.IMAGE_VIEWER and selected.file == path, "open the image in the viewer"):
		return false

	var database := PluginDB.new()
	var definition := PluginDefinition.new(PLUGIN_ID)
	definition.host_capabilities.assign([EXPORT_CAPABILITY])
	database._plugins[PLUGIN_ID] = definition
	var audit := PluginAuditLog.new()
	var policy := PluginPolicy.new(database, audit)
	policy.grant_capability(PLUGIN_ID, EXPORT_CAPABILITY)
	var broker := CapabilityBroker.new(policy, audit)
	var exported: Dictionary = await broker.dispatch(PLUGIN_ID, EXPORT_CAPABILITY,
		{"editor_name": selected.tab_title, "format": "png"})
	if not _check(exported.get("success", false) == true, "export from the host"):
		return false
	var result: Dictionary = exported["result"]
	var output := Image.new()
	var content: String = result["content"]
	if not _check(output.load_png_from_buffer(Marshalls.base64_to_raw(content)) == OK, "decode the exported PNG"):
		return false
	output.convert(Image.FORMAT_RGBA8)
	if not _check(output.get_size() == source.get_size() and output.get_data() == source.get_data(),
			"export the source dimensions and pixels"):
		return false

	var edit_button := selected.image_viewer.find_child("EditImage", true, false) as Button
	if not _check(edit_button != null and edit_button.is_visible_in_tree() and not edit_button.disabled,
			"offer Edit in Graphics on the viewer"):
		return false
	edit_button.pressed.emit()
	var tabs: TabContainer = SingletonObject.editor_pane.Tabs
	var deadline := Time.get_ticks_msec() + 20000
	while Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
		var graphics := tabs.get_current_tab_control() as Editor
		if graphics == null or not graphics.has_live_graphics_panel():
			continue
		if not _check(graphics.file == path, "retain the source link in Graphics"):
			return false
		var picture := PluginScenePanelHost.export_image(graphics.plugin_scene_root)
		if not _check(picture != null, "export the edited view from Graphics"):
			return false
		picture.convert(Image.FORMAT_RGBA8)
		return _check(picture.get_size() == source.get_size() and picture.get_data() == source.get_data(),
			"transfer the source dimensions and pixels to Graphics")
	return _check(false, "open the real Graphics panel")


func _check(condition: bool, message: String) -> bool:
	if not condition:
		printerr("FAIL: " + message)
	return condition

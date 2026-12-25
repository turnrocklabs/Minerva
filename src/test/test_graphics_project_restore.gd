extends Node
## Project Open and Save for the legacy-list and dictionary Graphics formats.
## Launch graphics_project_restore_e2e.tscn with an isolated MINERVA_TEST_PROFILE_ROOT.
## Use MINERVA_GRAPHICS_TEST_MODE=t3-missing for a profile without Graphics.
## For a package, set MINERVA_GRAPHICS_FIXTURES to the fixture directory.

const FIXTURES := "res://test/fixtures/graphics_project_restore"

var _failures: int = 0
var _menu: Node
var _tabs: TabContainer
var _output_dir: String
var _fixture_dir: String


func _ready() -> void:
	_run.call_deferred()


func _run() -> void:
	var tree := get_tree()
	await tree.process_frame
	var profile_root: String = OS.get_environment("MINERVA_TEST_PROFILE_ROOT").simplify_path().trim_suffix("/")
	var user_dir: String = OS.get_user_data_dir().simplify_path()
	if not _check(profile_root.is_absolute_path() and user_dir.begins_with(profile_root + "/"), "use an isolated Minerva profile"):
		tree.quit(1)
		return
	_fixture_dir = OS.get_environment("MINERVA_GRAPHICS_FIXTURES")
	if _fixture_dir.is_empty():
		_fixture_dir = FIXTURES
	_output_dir = "user://graphics-project-restore-%d" % Time.get_ticks_usec()
	if not _check(DirAccess.make_dir_recursive_absolute(_output_dir) == OK, "create isolated output directory"):
		tree.quit(1)
		return

	_menu = tree.current_scene.find_child("ProjectManagement", true, false)
	var singleton: Node = tree.root.get_node("SingletonObject")
	var pane: Node = singleton.get("editor_pane")
	_tabs = pane.get("Tabs") if pane != null else null
	if not _check(_menu != null and _tabs != null, "find the project menu and tab strip"):
		tree.quit(1)
		return

	var missing := OS.get_environment("MINERVA_GRAPHICS_TEST_MODE") == "t3-missing"
	if not _check(SingletonObject.graphics_installed() == (not missing), "use the intended Graphics installation state"):
		tree.quit(1)
		return
	var legacy := _read(_fixture_dir.path_join("legacy.json"))
	var dictionary := _dictionary_fixture()
	if missing:
		await _preserve_without_graphics("legacy", legacy, 1)
		if _failures == 0:
			await _preserve_without_graphics("dictionary", dictionary, 0)
	else:
		await _round_trip("legacy", legacy, false)
		if _failures == 0:
			await _round_trip("dictionary", dictionary, true)
	print("Graphics project restore: %s" % ("PASS" if _failures == 0 else "FAIL"))
	tree.quit(0 if _failures == 0 else 1)


func _dictionary_fixture() -> Dictionary:
	var project: Dictionary = _read(_fixture_dir.path_join("dictionary.json"))
	if project.is_empty():
		_check(false, "read the dictionary fixture")
		return {}
	var source := Image.create_empty(60, 42, false, Image.FORMAT_RGBA8)
	source.fill(Color.DARK_SLATE_BLUE)
	source.fill_rect(Rect2i(7, 5, 36, 27), Color.GOLD)

	var linked_image: String = _output_dir.path_join("linked.png")
	if not _check(source.save_png(linked_image) == OK, "write linked picture"):
		return {}
	var edited: Image = source.duplicate()
	edited.set_pixel(0, 0, Color.FUCHSIA)
	var editor: Dictionary = project["Editors"][0]
	editor["file"] = ProjectSettings.globalize_path(linked_image)
	var layer: Dictionary = editor["content"]["layers"][0]
	layer["layer_img"] = Marshalls.raw_to_base64(edited.save_png_to_buffer())
	layer["base_img"] = Marshalls.raw_to_base64(source.save_png_to_buffer())
	layer["size_x"] = 97.0
	layer["size_y"] = 53.0
	layer["pivot_offset_x"] = 23.0
	layer["pivot_offset_y"] = 19.0
	layer["rotation"] = 0.25
	return project


func _round_trip(label: String, project: Dictionary, dictionary: bool) -> void:
	if project.is_empty():
		_check(false, "%s fixture is readable" % label)
		return
	var index: int = 0 if dictionary else 1
	var saved_tab: Dictionary = project["Editors"][index]
	var expected: Array = saved_tab["content"]["layers"] if dictionary else saved_tab["content"]
	var linked_path: String = saved_tab["file"]
	var linked_bytes := FileAccess.get_file_as_bytes(linked_path) if dictionary else PackedByteArray()
	var path: String = _output_dir.path_join(label + ".minproj")
	if not _check(_write(path, project), "%s fixture is written" % label):
		return
	var graphics: Node = await _open_graphics(label, path, project, index, expected)
	if graphics == null:
		return

	if dictionary:
		# The top card is last in render order. Move an existing drawing above it.
		var layers: Array = graphics.get("layers")
		graphics.call("reorder_layer", layers[1], 0)
		expected.append(expected.pop_at(1))
		_check_live_layers(label + " reordered", graphics, expected)
		if _failures > 0:
			return

	var first_layers: Array = []
	for cycle in range(1, 3):
		var saved_path: String = _output_dir.path_join("%s-save-%d.minproj" % [label, cycle])
		_menu.set("save_path", saved_path)
		await _menu.call("save_project")
		var after: Dictionary = _read(saved_path)
		var saved_tabs: Array = after.get("Editors", [])
		if not _check(saved_tabs.size() == project["Editors"].size(), "%s save %d keeps every tab" % [label, cycle]):
			return
		var state: Dictionary = saved_tabs[index].get("plugin_state", {}).get("payload", {}).get("__panel_state", {})
		var stored_layers: Array = state.get("layers", [])
		if not _check(state.get("version") == 2 and stored_layers.size() == expected.size(),
				"%s save %d writes every layer in Graphics project state" % [label, cycle]):
			return
		if cycle == 1:
			first_layers = stored_layers
		elif not _check(stored_layers == first_layers, label + " keeps every Graphics layer record on the second save"):
			return
		graphics = await _open_graphics("%s reopened %d" % [label, cycle], saved_path, project, index, expected)
		if graphics == null:
			return
	if dictionary:
		_check(not linked_bytes.is_empty() and FileAccess.get_file_as_bytes(linked_path) == linked_bytes,
			"leave the linked picture unchanged")


func _preserve_without_graphics(label: String, project: Dictionary, index: int) -> void:
	if not _check(not project.is_empty(), label + " fixture is readable"):
		return
	var original: Dictionary = project["Editors"][index]
	if label == "legacy":
		original.erase("file")
	original["future_field"] = {"note": "preserve the original entry"}
	var path := _output_dir.path_join(label + "-missing.minproj")
	if not _check(_write(path, project), label + " missing Graphics fixture is written"):
		return
	var editor := await _open(label, path, project, index)
	if editor == null:
		return
	var preview: TextureRect
	if editor.plugin_scene_root != null:
		for child: Node in editor.plugin_scene_root.get_children():
			if child is TextureRect:
				preview = child
				break
	if not _check(not editor.pending_plugin_entry.is_empty() and not editor.has_live_graphics_panel()
		and preview != null and preview.is_visible_in_tree() and preview.texture != null
		and preview.texture.get_image().get_used_rect().has_area(), label + " shows a usable read-only preview"):
		return
	var saved_path := _output_dir.path_join(label + "-missing-save.minproj")
	_menu.set("save_path", saved_path)
	await _menu.call("save_project")
	var saved_tabs: Array = _read(saved_path).get("Editors", [])
	_check(saved_tabs.size() > index and saved_tabs[index] == original, label + " saves the original Graphics entry")


func _open_graphics(label: String, path: String, project: Dictionary, index: int, expected: Array) -> Node:
	var editor := await _open(label, path, project, index)
	if editor == null or not _check(editor.has_live_graphics_panel(), label + " opens the real Graphics panel"):
		return null
	_check(editor.file == project["Editors"][index]["file"], label + " retains the Graphics file link")
	var graphics := editor.plugin_scene_root
	_check_live_layers(label, graphics, expected)
	return graphics if _failures == 0 else null


func _open(label: String, path: String, project: Dictionary, index: int) -> Editor:
	var status: int = await _menu.call("open_project_given_path", path)
	if not _check(status == OK, label + " opens"):
		return null
	await get_tree().process_frame
	var saved_tabs: Array = project["Editors"]
	if not _check(_tabs.get_tab_count() == saved_tabs.size(), label + " shows every tab"):
		return null
	for i in saved_tabs.size():
		_check(_tabs.get_tab_title(i) == saved_tabs[i]["name"], "%s retains tab %d" % [label, i + 1])
	_tabs.current_tab = index
	await get_tree().process_frame
	var editor := _tabs.get_tab_control(index) as Editor
	_check(editor != null, label + " opens the Graphics tab")
	return editor


func _check_live_layers(label: String, graphics: Node, expected: Array) -> void:
	var layers: Array = graphics.get("layers")
	var canvas: Node = graphics.get("layers_container")
	if not _check(layers.size() == expected.size(), label + " restores the layer count"):
		return
	for i in expected.size():
		var layer: Control = layers[i]
		var row: Dictionary = expected[i]
		var layer_label: String = "%s layer %d" % [label, i + 1]
		_check(layer.get_parent() == canvas, layer_label + " is attached to the canvas")
		if row.has("name"):
			_check(layer.name == row["name"], layer_label + " name")
		if i > 0:
			var previous: Node = layers[i - 1]
			_check(previous.get_index() < layer.get_index(), layer_label + " draws after the preceding layer")
		var image: Image = layer.get("image")
		var default_size: Vector2i = image.get_size() if image != null else Vector2i.ZERO
		_check(layer.position.is_equal_approx(Vector2(row.get("position_x", 0), row.get("position_y", 0))), layer_label + " position")
		_check(layer.size.is_equal_approx(Vector2(row.get("size_x", default_size.x), row.get("size_y", default_size.y))), layer_label + " size")
		_check(is_equal_approx(layer.rotation, float(row.get("rotation", 0))), layer_label + " rotation")
		if row.has("pivot_offset_x"):
			_check(layer.pivot_offset.is_equal_approx(Vector2(row["pivot_offset_x"], row["pivot_offset_y"])), layer_label + " pivot")
		_check(layer.is_visible_in_tree() == bool(row.get("visible", true)), layer_label + " visibility")
		if row.has("type"):
			_check(int(layer.get("type")) == int(row["type"]), layer_label + " type")
		if row.has("layer_img"):
			_check(image != null and _same_image(Marshalls.raw_to_base64(image.save_png_to_buffer()), row["layer_img"]), layer_label + " pixels")
			var texture: TextureRect = layer.get("texture_rect")
			_check(texture != null and texture.texture != null and texture.size.is_equal_approx(layer.size), layer_label + " rendered at its saved size")
		if row.has("base_img"):
			var original: Image = layer.get("base_image")
			_check(original != null and _same_image(Marshalls.raw_to_base64(original.save_png_to_buffer()), row["base_img"]),
				layer_label + " original pixels")


func _same_image(first: String, second: String) -> bool:
	var a := Image.new()
	var b := Image.new()
	if a.load_png_from_buffer(Marshalls.base64_to_raw(first)) != OK or b.load_png_from_buffer(Marshalls.base64_to_raw(second)) != OK:
		return false
	a.convert(Image.FORMAT_RGBA8)
	b.convert(Image.FORMAT_RGBA8)
	return a.get_size() == b.get_size() and a.get_data() == b.get_data()


func _read(path: String) -> Dictionary:
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return data if data is Dictionary else {}


func _write(path: String, data: Dictionary) -> bool:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify(data))
	return file.get_error() == OK


func _check(condition: bool, description: String) -> bool:
	if not condition:
		_failures += 1
		printerr("FAIL: " + description)
	return condition

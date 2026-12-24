extends Node
## Exercises project Open and Save against the running built-in editor.
## The legacy-list and dictionary fixtures are two independently approved cases.
## Launch graphics_project_restore_e2e.tscn in an isolated profile with
## MINERVA_TEST_PROFILE_ROOT set. For a package set MINERVA_GRAPHICS_FIXTURES
## to the directory containing the checked-in fixture files.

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

	await _round_trip("legacy", _read(_fixture_dir.path_join("legacy.json")), false)
	var dictionary: Dictionary = _dictionary_fixture()
	if not dictionary.is_empty():
		await _round_trip("dictionary", dictionary, true)
	print("Graphics project restore: %s" % ("PASS" if _failures == 0 else "FAIL"))
	tree.quit(0 if _failures == 0 else 1)


func _dictionary_fixture() -> Dictionary:
	var project: Dictionary = _read(_fixture_dir.path_join("dictionary.json"))
	if project.is_empty():
		_check(false, "read the dictionary fixture")
		return {}
	var source := Image.new()
	if not _check(source.load_png_from_buffer(FileAccess.get_file_as_bytes(_fixture_dir.path_join("baseline-image.png"))) == OK, "read linked picture"):
		return {}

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
	var path: String = _output_dir.path_join(label + ".minproj")
	if not _check(_write(path, project), "%s fixture is written" % label):
		return
	var graphics: Node = await _open(label, path, project, index, expected)
	if graphics == null:
		return

	if dictionary:
		# The top card is last in render order. Move an existing drawing above it.
		var layers: Array = graphics.get("layers")
		graphics.call("reorder_layer", layers[1], 0)
		expected.append(expected.pop_at(1))
		_check_live_layers(label + " reordered", graphics, expected)

	for cycle in range(1, 3):
		var saved_path: String = _output_dir.path_join("%s-save-%d.minproj" % [label, cycle])
		_menu.set("save_path", saved_path)
		await _menu.call("save_project")
		var after: Dictionary = _read(saved_path)
		var saved_tabs: Array = after.get("Editors", [])
		if not _check(saved_tabs.size() == project["Editors"].size(), "%s save %d keeps every tab" % [label, cycle]):
			return
		var stored_content: Dictionary = saved_tabs[index]["content"]
		var stored_layers: Array = stored_content["layers"]
		if dictionary or cycle > 1:
			_check(stored_layers == expected, "%s save %d keeps every layer record" % [label, cycle])
		else:
			if not _check(stored_layers.size() == expected.size(), "legacy save migrates all layers"):
				return
			for i in expected.size():
				var before: Dictionary = expected[i]
				var migrated: Dictionary = stored_layers[i]
				for key: String in before:
					if key == "layer_img":
						var before_image: String = before[key]
						var after_image: String = str(migrated.get(key, ""))
						_check(_same_image(before_image, after_image), "legacy save keeps decoded image bytes")
					else:
						_check(migrated.get(key) == before[key], "legacy save keeps " + key)
			expected = stored_layers
		graphics = await _open(label + " reopened", saved_path, project, index, expected)
		if graphics == null:
			return


func _open(label: String, path: String, project: Dictionary, index: int, expected: Array) -> Node:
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
	var graphics: Node = _tabs.get_tab_control(index).get("graphics_editor")
	_check_live_layers(label, graphics, expected)
	return graphics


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

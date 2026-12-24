class_name GraphicsProjectRestore
extends RefCounted
## Applies saved graphics data once the editor and its canvas have entered the scene tree.


static func apply(graphics: GraphicsEditorV2, saved_content: Variant) -> void:
	var content: Dictionary
	if saved_content is Dictionary:
		content = saved_content
	elif saved_content is Array:
		content = {"layers": saved_content}

	var saved_layers: Variant = content.get("layers")
	if not saved_layers is Array:
		_show_issues(graphics, PackedStringArray(["The saved graphics layer list is unreadable."]))
		return

	var records: Array = saved_layers
	graphics.canvas_size = Vector2i(
		int(_number(content, "canvas_size_x", 1000)),
		int(_number(content, "canvas_size_y", 1000))
	)
	var saved_selection: Variant = content.get("selected_layer_names", [])
	var selected_names: Array = saved_selection if saved_selection is Array else []
	var issues := PackedStringArray()
	var by_name: Dictionary[String, LayerV2] = {}
	var connector_records: Dictionary[LayerV2, Dictionary] = {}
	for i: int in range(records.size()):
		var entry: Variant = records[i]
		if not entry is Dictionary:
			issues.append("Layer %d is unreadable." % (i + 1))
			continue
		var record: Dictionary = entry
		var layer_name: String = str(record.get("name", "Layer"))
		var default_type: float = NAN if record.has("type") else float(LayerV2.Type.DRAWING)
		var raw_type: float = _number(record, "type", default_type)
		if not is_finite(raw_type) or raw_type != floorf(raw_type) or int(raw_type) not in LayerV2.Type.values():
			issues.append("Layer %d has an unknown type." % (i + 1))
			continue
		var layer_type := int(raw_type) as LayerV2.Type

		var image: Image = _read_png(record.get("layer_img"))
		var raster: bool = layer_type in [LayerV2.Type.IMAGE, LayerV2.Type.DRAWING, LayerV2.Type.MASK, LayerV2.Type.CONTROL]
		if image == null and (raster or record.has("layer_img")):
			issues.append("The picture for layer %d is unreadable." % (i + 1))
			if raster:
				continue
		var original: Image = _read_png(record.get("base_img"))
		if original == null and record.has("base_img"):
			issues.append("The original picture for layer %d is unreadable." % (i + 1))

		var layer: LayerV2 = _create_layer(record, layer_name, layer_type)
		layer.locked = _flag(record, "locked", false)
		var select_layer: bool = selected_names.has(layer_name)
		match layer.type:
			LayerV2.Type.MASK:
				graphics.add_mask_layer(layer, select_layer)
			LayerV2.Type.CONTROL:
				graphics.add_control_layer(layer, select_layer)
			_:
				graphics.add_layer(layer, select_layer)

		# The scene and layer card can set geometry and outline during attachment.
		_apply_geometry(layer, record, image)
		layer.restore_project_image(image, original)
		by_name[layer_name] = layer
		if layer.type == LayerV2.Type.DIAGRAM_CONNECTOR:
			connector_records[layer] = record

	for layer: LayerV2 in connector_records:
		var record: Dictionary = connector_records[layer]
		var source_name: String = str(record.get("connector_source_layer_name", ""))
		var target_name: String = str(record.get("connector_target_layer_name", ""))
		var source: LayerV2 = by_name.get(source_name)
		var target: LayerV2 = by_name.get(target_name)
		if source != null and target != null:
			layer.connect_shape_layers(source, target)
		else:
			issues.append("A saved diagram connector could not find both layers.")

	if not issues.is_empty():
		_show_issues(graphics, issues)


static func _create_layer(record: Dictionary, layer_name: String, layer_type: LayerV2.Type) -> LayerV2:
	match layer_type:
		LayerV2.Type.SPEECH_BUBBLE:
			return LayerV2.create_speech_bubble_layer(layer_name, int(_number(record, "speech_bubble_type", CloudControl.Type.ELLIPSE)) as CloudControl.Type)
		LayerV2.Type.TEXT:
			return LayerV2.create_text_layer(layer_name, "", ThemeDB.get_fallback_font(), 48, Color.BLACK, Color.BLACK, 2)
		LayerV2.Type.DIAGRAM_SHAPE:
			return _create_shape(record, layer_name)
		LayerV2.Type.DIAGRAM_CONNECTOR:
			return _create_connector(record, layer_name)
		_:
			return LayerV2.create_raster_layer(layer_name, layer_type)


static func _create_shape(record: Dictionary, layer_name: String) -> LayerV2:
	var size := Vector2(_number(record, "size_x", 100), _number(record, "size_y", 100))
	var layer := LayerV2.create_diagram_shape(
		layer_name,
		int(_number(record, "diagram_shape_type", LayerV2.DiagramShapeType.RECTANGLE)) as LayerV2.DiagramShapeType,
		size,
		_read_color(record, "diagram_stroke_color", Color.BLACK),
		_read_color(record, "diagram_fill_color", Color(0.0, 0.0, 0.0, 0.0)),
		int(_number(record, "diagram_stroke_width", 2))
	)
	layer.diagram_text_content = str(record.get("diagram_text_content", ""))
	layer.diagram_text_font_size = int(_number(record, "diagram_text_font_size", 14))
	layer.diagram_text_color = _read_color(record, "diagram_text_color", Color.BLACK)
	layer.diagram_text_bold = _flag(record, "diagram_text_bold", false)
	layer.diagram_text_italic = _flag(record, "diagram_text_italic", false)
	layer.diagram_text_underline = _flag(record, "diagram_text_underline", false)
	layer.diagram_text_strikethrough = _flag(record, "diagram_text_strikethrough", false)
	return layer


static func _create_connector(record: Dictionary, layer_name: String) -> LayerV2:
	var layer := LayerV2.create_connector_layer(layer_name)
	layer.connector_source_anchor = int(_number(record, "connector_source_anchor", LayerV2.AnchorPoint.RIGHT)) as LayerV2.AnchorPoint
	layer.connector_target_anchor = int(_number(record, "connector_target_anchor", LayerV2.AnchorPoint.LEFT)) as LayerV2.AnchorPoint
	layer.connector_line_color = _read_color(record, "connector_line_color", layer.connector_line_color)
	layer.connector_line_width = int(_number(record, "connector_line_width", 2))
	layer.connector_arrow_head = int(_number(record, "connector_arrow_head", LayerV2.ArrowHeadType.SINGLE)) as LayerV2.ArrowHeadType
	layer.connector_routing = int(_number(record, "connector_routing", LayerV2.ConnectorRouting.ORTHOGONAL)) as LayerV2.ConnectorRouting
	var saved_waypoints: Variant = record.get("connector_manual_waypoints", [])
	if saved_waypoints is Array:
		for waypoint: Variant in saved_waypoints:
			if waypoint is Dictionary:
				var point: Dictionary = waypoint
				layer.connector_manual_waypoints.append(Vector2(_number(point, "x", 0), _number(point, "y", 0)))
	layer.connector_text_content = str(record.get("connector_text_content", ""))
	layer.connector_text_font_size = int(_number(record, "connector_text_font_size", 12))
	layer.connector_text_color = _read_color(record, "connector_text_color", Color.BLACK)
	return layer


static func _apply_geometry(layer: LayerV2, record: Dictionary, image: Image) -> void:
	var default_size: Vector2 = Vector2(image.get_size()) if image != null else layer.size
	layer.position = Vector2(_number(record, "position_x", 0), _number(record, "position_y", 0))
	layer.size = Vector2(_number(record, "size_x", default_size.x), _number(record, "size_y", default_size.y))
	layer.rotation = _number(record, "rotation", 0)
	layer.pivot_offset = Vector2(
		_number(record, "pivot_offset_x", layer.size.x / 2),
		_number(record, "pivot_offset_y", layer.size.y / 2)
	)
	layer.visible = _flag(record, "visible", true)
	layer.outline_visible = _flag(record, "outline_visible", true)
	layer.outline_color = _read_color(record, "outline_color", Color(1.0, 0.5, 0.0, 1.0))
	if layer.speech_bubble != null:
		layer.speech_bubble.size = layer.size
	layer.queue_redraw()


static func _read_png(encoded: Variant) -> Image:
	if not encoded is String:
		return null
	var pixels: String = encoded
	if pixels.is_empty():
		return null
	var image := Image.new()
	return image if image.load_png_from_buffer(Marshalls.base64_to_raw(pixels)) == OK else null


static func _number(record: Dictionary, key: String, fallback: float) -> float:
	var value: Variant = record.get(key)
	if value is int:
		var integer: int = value
		return float(integer)
	if value is float:
		var number: float = value
		if is_finite(number):
			return number
	return fallback


static func _flag(record: Dictionary, key: String, fallback: bool) -> bool:
	var value: Variant = record.get(key)
	if value is bool:
		var flag: bool = value
		return flag
	return fallback


static func _read_color(record: Dictionary, key: String, fallback: Color) -> Color:
	return Color(
		_number(record, key + "_r", fallback.r),
		_number(record, key + "_g", fallback.g),
		_number(record, key + "_b", fallback.b),
		_number(record, key + "_a", fallback.a)
	)


static func _show_issues(graphics: GraphicsEditorV2, issues: PackedStringArray) -> void:
	var message := Label.new()
	message.text = "Graphics restore: " + " ".join(issues)
	message.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var container: Node = graphics.get_parent()
	container.add_child(message)
	container.move_child(message, graphics.get_index())

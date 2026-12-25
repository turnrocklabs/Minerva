extends RefCounted
## Read-only compatibility for projects saved by the built-in editor.

const SpreadsheetSession := preload("res://Scripts/Services/Plugins/SpreadsheetSession.gd")
const MAX_PNG_BYTES := 64 * 1024 * 1024
const MAX_PNG_PIXELS := 32 * 1024 * 1024
const MAX_PREVIEW_SIDE := 1536
const MAX_PREVIEW_WORK := 48 * 1024 * 1024


static func for_restore(entry: Dictionary) -> Dictionary:
	if entry.get("type") != Editor.Type.GRAPHICS:
		return entry
	var converted := entry.duplicate()
	converted["type"] = Editor.Type.PLUGIN_SCENE
	converted["plugin_id"] = "graphics"
	converted["panel_name"] = "canvas"
	if entry.get("content") != null:
		converted["plugin_state"] = {"version": 1,
			"payload": {"__panel_state": {"legacy_graphics_content": entry["content"]}}}
	return converted


static func preview(entry: Dictionary) -> Dictionary:
	if entry.get("type") != Editor.Type.GRAPHICS:
		var saved: Variant = SpreadsheetSession.payload(entry).get("__panel_state")
		var snapshot: Dictionary = saved if saved is Dictionary else {}
		var image := _png(snapshot.get("preview_png"))
		return {"image": image, "message": "" if image != null else "The saved preview is unavailable."}
	var content: Variant = entry.get("content")
	if content == null:
		return linked_preview(linked_picture(entry.get("file")))
	return _legacy_preview(content)


static func linked_picture(saved_path: Variant) -> Image:
	var path: String = saved_path if saved_path is String else ""
	if path.is_empty() or not FileAccess.file_exists(path):
		return null
	var image := Image.new()
	return image if image.load(path) == OK and not image.is_empty() else null


static func linked_preview(picture: Image) -> Dictionary:
	if picture == null or picture.is_empty():
		return {"image": null, "message": "The linked image is unavailable."}
	if picture.get_width() * picture.get_height() > MAX_PNG_PIXELS:
		return {"image": null, "message": "The linked image is too large for a preview."}
	return {"image": picture, "message": "Preview from the linked image."}


static func _legacy_preview(content: Variant) -> Dictionary:
	var saved: Dictionary = content if content is Dictionary else {}
	var layers: Variant = content if content is Array else saved.get("layers")
	if not layers is Array:
		return {"image": null, "message": "The saved layers could not be read."}
	var records: Array = layers
	var canvas := Vector2(_number(saved, "canvas_size_x", 1000), _number(saved, "canvas_size_y", 1000))
	if not canvas.is_finite() or canvas.x < 1 or canvas.y < 1 or maxf(canvas.x, canvas.y) > 2147483647.0:
		return {"image": null, "message": "The saved canvas size is invalid."}
	var scale := minf(1.0, MAX_PREVIEW_SIDE / maxf(canvas.x, canvas.y))
	var dimensions := Vector2i((canvas * scale).ceil())
	var image := Image.create_empty(dimensions.x, dimensions.y, false, Image.FORMAT_RGBA8)
	var clip := Rect2(Vector2.ZERO, Vector2(dimensions))
	var has_shapes := false
	var incomplete := false
	var drawn := false
	var budget := MAX_PREVIEW_WORK
	for value: Variant in records:
		budget -= 1
		if budget <= 0:
			incomplete = true
			break
		if not value is Dictionary:
			incomplete = true
			continue
		var record: Dictionary = value
		# These numbers are the built-in editor's serialized layer kinds.
		var kind := _number(record, "type", 1.0)
		if kind in [2.0, 5.0, 6.0, 7.0]:
			has_shapes = true
		if record.get("visible", true) == false or kind in [2.0, 3.0, 4.0, 5.0, 6.0, 7.0]:
			continue
		var encoded: Variant = record.get("layer_img")
		var text: String = encoded if encoded is String and kind in [0.0, 1.0] else ""
		budget -= ceili(text.length() / 4.0)
		if budget <= 0:
			incomplete = true
			break
		var bytes := _png_bytes(text)
		var source_size := _png_size(bytes)
		budget -= source_size.x * source_size.y
		if budget <= 0:
			incomplete = true
			break
		var pixels := _decode_png(bytes, source_size)
		if pixels == null:
			incomplete = true
			continue
		var source := Vector2(pixels.get_size())
		var size := Vector2(_number(record, "size_x", source.x), _number(record, "size_y", source.y))
		var position := Vector2(_number(record, "position_x", 0), _number(record, "position_y", 0))
		var pivot := Vector2(_number(record, "pivot_offset_x", size.x / 2), _number(record, "pivot_offset_y", size.y / 2))
		var rotation := _number(record, "rotation", 0)
		var placement := Transform2D(rotation, position + pivot - pivot.rotated(rotation))
		placement = placement.scaled_local(size / source).scaled(Vector2(scale, scale))
		var footprint := placement * Rect2(Vector2.ZERO, source)
		if not footprint.is_finite() or not is_finite(placement.determinant()) or placement.determinant() == 0.0:
			incomplete = true
			continue
		var covered := clip.intersection(footprint)
		if not covered.has_area():
			continue
		var start := Vector2i(covered.position.floor())
		var finish := Vector2i(covered.end.ceil())
		var area := Rect2i(start, finish - start)
		var unturned := is_zero_approx(rotation) and size.x > 0 and size.y > 0
		var resized := footprint.size.round().max(Vector2.ONE)
		var work: float = resized.x * resized.y if unturned else float(area.get_area())
		if work > budget or (unturned and resized.length() > 16384):
			incomplete = true
			break
		budget -= ceili(work)
		pixels.convert(Image.FORMAT_RGBA8)
		if unturned:
			var draw_size := Vector2i(resized)
			if pixels.get_size() != draw_size:
				pixels.resize(draw_size.x, draw_size.y, Image.INTERPOLATE_NEAREST)
			var origin := Vector2i(footprint.position.round())
			var drawn_area := Rect2i(origin, draw_size).intersection(Rect2i(Vector2i.ZERO, dimensions))
			if drawn_area.has_area():
				image.blend_rect(pixels, Rect2i(drawn_area.position - origin, drawn_area.size), drawn_area.position)
		else:
			_blend_transformed(image, pixels, area, placement.affine_inverse())
		drawn = true
	var message: PackedStringArray = []
	if has_shapes:
		message.append("Text and shapes are not shown in this preview.")
	if incomplete:
		message.append("The picture preview is incomplete.")
	return {"image": image if drawn else null, "message": "\n".join(message)}


static func _blend_transformed(image: Image, pixels: Image, area: Rect2i, inverse: Transform2D) -> void:
	var bounds := Rect2(Vector2.ZERO, Vector2(pixels.get_size()))
	for y in range(area.position.y, area.end.y):
		for x in range(area.position.x, area.end.x):
			var sample := inverse * Vector2(x + 0.5, y + 0.5)
			if not bounds.has_point(sample):
				continue
			var color := pixels.get_pixelv(Vector2i(sample))
			if color.a > 0:
				var point := Vector2i(x, y)
				image.set_pixelv(point, image.get_pixelv(point).blend(color))


static func _number(record: Dictionary, key: String, fallback: float) -> float:
	var value: Variant = record.get(key, fallback)
	if value is int:
		var integer: int = value
		return float(integer)
	return value if value is float else fallback


static func _png(encoded: Variant) -> Image:
	var value: String = encoded if encoded is String else ""
	var bytes := _png_bytes(value)
	return _decode_png(bytes, _png_size(bytes))


static func _png_bytes(value: String) -> PackedByteArray:
	if value.is_empty() or value.length() > MAX_PNG_BYTES * 4.0 / 3.0 + 4.0:
		return PackedByteArray()
	return Marshalls.base64_to_raw(value)


static func _png_size(bytes: PackedByteArray) -> Vector2i:
	const HEADER := "89504e470d0a1a0a0000000d49484452"
	if bytes.size() < 24 or bytes.size() > MAX_PNG_BYTES or bytes.slice(0, 16).hex_encode() != HEADER:
		return Vector2i.ZERO
	var width := _png_dimension(bytes, 16)
	var height := _png_dimension(bytes, 20)
	if width < 1 or height < 1 or width > 16384 or height > 16384 or width * height > MAX_PNG_PIXELS:
		return Vector2i.ZERO
	return Vector2i(width, height)


static func _decode_png(bytes: PackedByteArray, size: Vector2i) -> Image:
	if size == Vector2i.ZERO:
		return null
	var image := Image.new()
	return image if image.load_png_from_buffer(bytes) == OK and not image.is_empty() else null


static func _png_dimension(bytes: PackedByteArray, offset: int) -> int:
	return (bytes[offset] << 24) | (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3]

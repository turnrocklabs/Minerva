class_name ImageViewer
extends VBoxContainer

signal edit_requested

const OPEN_EXTENSIONS: Array[String] = ["png", "jpg", "jpeg", "webp", "bmp"]
const SAVE_EXTENSIONS: Array[String] = ["png", "jpg", "jpeg", "webp"]
const SAVE_FILTERS: Array[String] = ["*.png ; PNG", "*.jpg,*.jpeg ; JPEG", "*.webp ; WebP"]
const ZOOM_STEP: float = 1.25

var image: Image
var _zoom: float = 1.0
var _fitting: bool = true
var _offset: Vector2 = Vector2.ZERO
var _load_error: String = "No image to display."

@onready var _viewport: Control = %ImageArea
@onready var _picture: TextureRect = %Picture
@onready var _message: Label = %Message
@onready var _zoom_label: Label = %ZoomLevel
@onready var _edit_button: Button = %EditImage


static func supports_path(path: String) -> bool:
	return path.get_extension().to_lower() in OPEN_EXTENSIONS


func _ready() -> void:
	_refresh_image()
	visibility_changed.connect(_refresh_edit_offer)
	var manager: PluginManager = SingletonObject.plugin_manager
	var database: PluginDB = manager.get_db() if manager != null else null
	if database != null:
		database.plugins_changed.connect(_refresh_edit_offer)
	_refresh_edit_offer()


func _refresh_edit_offer() -> void:
	_edit_button.visible = SingletonObject.graphics_installed()


func open_file(path: String) -> void:
	var decoded := Image.new()
	if decoded.load(path) != OK or decoded.is_empty():
		show_error("Couldn't open %s." % path.get_file())
		return
	set_image(decoded)


func set_image(value: Image) -> void:
	image = value
	_load_error = "No image to display."
	_fitting = true
	_offset = Vector2.ZERO
	if is_node_ready():
		_refresh_image()


func show_error(message: String) -> void:
	set_image(null)
	_load_error = message
	if is_node_ready():
		_message.text = message


func has_image() -> bool:
	return image != null and not image.is_empty()


static func can_write(path: String) -> bool:
	return path.get_extension().to_lower() in SAVE_EXTENSIONS


static func write_image(source: Image, path: String) -> Error:
	if source == null or source.is_empty():
		return ERR_INVALID_DATA
	var bytes: PackedByteArray
	match path.get_extension().to_lower():
		"png":
			bytes = source.save_png_to_buffer()
		"jpg", "jpeg":
			var pixels := source.duplicate() as Image
			pixels.convert(Image.FORMAT_RGBA8)
			var background := Image.create_empty(source.get_width(), source.get_height(), false, Image.FORMAT_RGBA8)
			background.fill(Color.WHITE)
			background.blend_rect(pixels, Rect2i(Vector2i.ZERO, pixels.get_size()), Vector2i.ZERO)
			bytes = background.save_jpg_to_buffer(0.9)
		"webp":
			bytes = source.save_webp_to_buffer()
		_:
			return ERR_UNAVAILABLE

	if bytes.is_empty():
		return ERR_INVALID_DATA
	var output := FileAccess.open(path, FileAccess.WRITE)
	if output == null:
		return FileAccess.get_open_error()
	return OK if DiskAccess.store_verified(output, bytes) else ERR_FILE_CANT_WRITE


func _refresh_image() -> void:
	var available: bool = has_image()
	_picture.texture = ImageTexture.create_from_image(image) if available else null
	_message.text = _load_error
	_message.visible = not available
	_edit_button.disabled = not available
	_update_layout()


func _fit() -> void:
	_fitting = true
	_offset = Vector2.ZERO
	_update_layout()


func _actual_size() -> void:
	_fitting = false
	_zoom = 1.0
	_offset = Vector2.ZERO
	_update_layout()


func _zoom_in() -> void:
	_zoom_at(ZOOM_STEP, _viewport.size / 2.0)


func _zoom_out() -> void:
	_zoom_at(1.0 / ZOOM_STEP, _viewport.size / 2.0)


func _zoom_at(multiplier: float, anchor: Vector2) -> void:
	if not has_image():
		return
	var relative: Vector2 = anchor - _viewport.size / 2.0
	var previous: float = _zoom
	_zoom = clampf(_zoom * multiplier, 0.001, 32.0)
	_offset = relative - (relative - _offset) * (_zoom / previous)
	_fitting = false
	_update_layout()


func _update_layout() -> void:
	if not is_node_ready():
		return
	if not has_image():
		_zoom_label.text = ""
		return
	var image_size := Vector2(image.get_size())
	if _fitting:
		var fit: Vector2 = _viewport.size / image_size
		_zoom = clampf(minf(fit.x, fit.y), 0.001, 1.0)
	_picture.size = image_size * _zoom
	_picture.position = (_viewport.size - _picture.size) / 2.0 + _offset
	_zoom_label.text = "%d%%" % roundi(_zoom * 100.0)


func _on_image_input(event: InputEvent) -> void:
	if not has_image():
		return
	if event is InputEventMouseButton:
		var button: InputEventMouseButton = event
		if button.pressed and button.button_index == MOUSE_BUTTON_WHEEL_UP:
			_zoom_at(ZOOM_STEP, button.position)
			_viewport.accept_event()
		elif button.pressed and button.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_zoom_at(1.0 / ZOOM_STEP, button.position)
			_viewport.accept_event()
	elif event is InputEventMouseMotion:
		var motion: InputEventMouseMotion = event
		if motion.button_mask & (MOUSE_BUTTON_MASK_LEFT | MOUSE_BUTTON_MASK_MIDDLE):
			_fitting = false
			_offset += motion.relative
			_update_layout()
			_viewport.accept_event()


func _request_edit() -> void:
	if SingletonObject.graphics_installed() and has_image():
		edit_requested.emit()

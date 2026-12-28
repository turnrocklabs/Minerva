### Reference Information ###
### Title: ChatImage
class_name ChatImage
extends PanelContainer

@warning_ignore("unused_signal")
signal image_active_state_changed(active: bool)
# The scene owns this script, so retaining it here would create a static cycle.
static var _scene: PackedScene:
	get: return load("res://Scenes/ChatImage.tscn")
@onready var _save_dialog = %SaveFileDialog as FileDialog
@onready var _mask_button = %MaskButton as Button

var linked_note: Note
var dict_index: String = ""

var _image_texture: ImageTexture

@export var image: Image:
	set(value):
		image = value

		var display_image := image
		var dimensions := image.get_size()
		if dimensions.x > 1000 or dimensions.y > 800:
			var fit := minf(1000.0 / dimensions.x, 800.0 / dimensions.y)
			display_image = image.duplicate()
			display_image.resize(maxi(1, int(dimensions.x * fit)), maxi(1, int(dimensions.y * fit)))

		if _image_texture:
			_image_texture.set_image(display_image)
		else:
			_image_texture = ImageTexture.create_from_image(display_image)
		%TextureRect.texture = _image_texture

		# Show the caption of the image as a tooltip
		var tt = image.get_meta("caption", "")
		if tt.length() > 60: tt = tt.left(57) + "..."
		%TextureRect.tooltip_text = tt

		image.set_meta("rendered_node", self)

		# define the signal that's emitted when mask is changed
		if not image.has_user_signal("mask_changed"):
			image.add_user_signal("mask_changed")
			image.connect(
				"mask_changed",
				func():
					_mask_button.visible = image.has_meta("mask")
			)

func _exit_tree() -> void:
	# Release texture to prevent RID leaks
	if %TextureRect and %TextureRect.texture:
		%TextureRect.texture = null


static func create(image_: Image, image_index: int = 0, memory_item_UUID: String = "") -> ChatImage:
	var node: ChatImage = _scene.instantiate()
	node.image = image_
	if memory_item_UUID != "":
		node.linked_memory_item = memory_item_UUID
		node.dict_index = str(image_index)
	return node

func _on_save_button_pressed():
	_save_dialog.popup_centered()

func _on_save_file_dialog_file_selected(path: String):
	var err = image.save_png(path)
	if err != OK:
		push_error("Couldn't save image at %s. %s" % [path, error_string(err)])
		SingletonObject.ErrorDisplay(
			"Couldn't save",
			error_string(err)
		)

func _on_edit_button_pressed():
	SingletonObject.main_ui.call("set_editor_pane_visible", true)
	SingletonObject.editor_pane.open_image(image, "Chat image", self)
	



func _on_note_button_pressed():
	# TODO: make sure linked_note uuid is serialized and used when reopening the project
	# like the editor is doing, so we dont loose the connection after reopen

	# Note already exists
	if is_instance_valid(linked_note) and linked_note.is_inside_tree(): return
	
	linked_note = Note.create_image_note("Chat Image", image.duplicate(), image.get_meta("caption", ""))

	SingletonObject.notes_container.add_note(linked_note)

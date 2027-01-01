class_name MessageMarkdown
extends HBoxContainer

const ToolCallBlockScript = preload("res://Scripts/UI/Controls/ToolCallBlock.gd")
const RequestMetadataBlockScript = preload("res://Scripts/UI/Controls/RequestMetadataBlock.gd")
const ReasoningBlockScript = preload("res://Scripts/UI/Controls/ReasoningBlock.gd")

# Exported variables for UI components and colors
@export var left_control: Control
@export var right_control: Control
@export var label: MarkdownLabel

@export_category("Message Container Colors")
@export var user_message_color: Color
@export var bot_message_color: Color
@export var error_message_color: Color

@export_category("Expand Animation Stats")
@export_range(0.1, 2.0, 0.1) var expand_anim_duration: float = 0.5
@export var expand_transition_type: Tween.TransitionType = Tween.TRANS_SPRING
@export var expand_ease_type: Tween.EaseType = Tween.EASE_OUT
@export var expand_icon_color: Color = Color.WHITE
@export var custom_starting_size: = 740.0
@export var max_message_size_limit: float = 400.0
@export var min_message_size_limit: float = 30.0

@export_category("Code Label vars")
@export var max_lines_expanded_code_segment: int = 6

@onready var expand_button: Button = %ExpandButton
@onready var resize_scroll_container: ScrollContainer = %ResizeScrollContainer
@onready var message_labels_container: VBoxContainer = %MessageLabelsContainer
@onready var resize_drag_control: Control = %ResizeDragControl
@onready var images_grid_container: GridContainer = %ImagesGridContainer
@onready var v_box_container: VBoxContainer = %MainVBoxContainer
@onready var dynamic_output_container: VBoxContainer = %DynamicOutputContainer


@onready var tokens_cost: Label = %TokensCostLabel
@onready var text_edit: TextEdit = %MessageTextEdit
@onready var text_message_container: HBoxContainer = %TextMessageHBoxContainer

var is_unsplit_edit = false

var _expanded: bool = true:
	set(value):
		if history_item:
			history_item.Expanded = value
		_expanded = value

var _last_custom_size_y: float = 0.0:
	set(value):
		if value > 0:
			_last_custom_size_y = value
			if history_item:
				history_item.LastYSize = value

var first_time_message: bool = true
var _display_markdown := ""
var _display_bbcode := ""

## Set message Markdown or read the rendered BBCode.
## Setting this property will update the history item and rerender the note
var content: String:
	set(value):
		#replacing All underscores to avoid but that transform all text to itelic when we using underscors (_text_text)
		value = value.replace("_",r"\_")
		content = value
		history_item.Message = value
		history_item = history_item # so the setter is triggered
		_update_sizes()
	get: return _display_bbcode


## Chat history item that this message node is rendering
var history_item: ChatHistoryItem:
	set(value):
		history_item = value
		if value.LinkedMemories.has("0"):
			linked_memory_item_UUID = value.LinkedMemories.get("0")
		render()

var linked_memory_item_UUID: String = "":
	set(value):
		linked_memory_item_UUID = value
		if history_item:
			history_item.LinkedMemories["0"] = value

## Setting this property to true will set the loading state for the message
## and hide any other content except the loading label
var loading:= false:
	set(value):
		set_message_loading(value)
		loading = value
		_update_sizes()

## When true, loading indicator appears at the bottom without hiding content.
## Use this for agent mode where we want to show accumulated content while waiting.
var loading_append: bool = false:
	set(value):
		loading_append = value
		_update_loading_append()

## Enables the edit button for this node if it's displaying a user message.
## Changing this property for non user messages has no effect.
var editable:= false:
	set(value):
		editable = value
		%EditButton.visible = editable

## Whether the messages can be regenerated.[br]
## Controls the visibility of the regenerate button.
var regeneratable: = true:
	set(value):
		regeneratable = value

		if not regeneratable and %RegenerateButton.visible:
			%RegenerateButton.visible = false

## Returns all rendered chat images in this message
var images: Array[ChatImage]:
	get:
		var images_: Array[ChatImage] = []
		images_.assign(%ImagesGridContainer.get_children().filter(func(node: Node): return node is ChatImage))
		return images_


func _ready() -> void:
	# Chat-scoped text size: applied before the size setup below so the
	# collapsed-height budgets are already scaled to the font ratio.
	SingletonObject.chat_font_size_changed.connect(_apply_chat_font_size)
	_apply_chat_font_size()

	if  history_item.isMerged:
		%UnsplitButton.visible = true
	render()
	
	await get_tree().process_frame
	v_box_container.resized.connect(_update_scroll_container_size)
	if get_parent() is SliderContainer:
		%LeftCardButton.visible = true
		%RightCardButton.visible = true
		right_control.visible = false
		left_control.visible = false
		if v_box_container.size.y > custom_starting_size:
			max_message_size_limit = custom_starting_size
		else:
			max_message_size_limit = v_box_container.size.y
	else:
		resize_scroll_container.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_SHOW_NEVER
	
	await get_tree().process_frame
	_setup_sizes()
	
	# Make  the controls invisible if they are empty
	if images_grid_container.get_child_count() == 0:
		images_grid_container.visible = false
	if message_labels_container.get_child_count() == 0:
		message_labels_container.visible = false
	_expanded = history_item.Expanded
	if !_expanded:
		resize_scroll_container.custom_minimum_size.y = 0.0
		expand_button.rotation = deg_to_rad(-90.0)
		expand_button.modulate = expand_icon_color
		resize_scroll_container.visible = false
		resize_drag_control.visible = false
	
	
	await get_tree().create_timer(0.005).timeout
	_update_sizes()
	_enable_input()


## sets loading label visibility to `loading_` and toggles_controls
func set_message_loading(loading_: bool):
	%LoadingLabel.visible = loading_
	%LoadingStatusLabel.visible = loading_ and not %LoadingStatusLabel.text.is_empty()

	%MessageLabelsContainer.visible = not loading_
	%ImagesGridContainer.visible = not loading_

	_toggle_controls(not loading_)
	await get_tree().process_frame
	_update_sizes()


## Optional plain status above the full-loading dots. Other callers leave it empty.
func set_loading_status(text: String) -> void:
	if %LoadingStatusLabel.text != text:
		%LoadingStatusLabel.text = text
	%LoadingStatusLabel.visible = loading and not text.is_empty()

func clear_loading_status() -> void:
	set_loading_status("")


var _append_loading_label: RichTextLabel = null

## Updates the append-mode loading indicator (shows at bottom without hiding content)
func _update_loading_append() -> void:
	if loading_append:
		# Create loading label at bottom of message_labels_container if needed
		if not _append_loading_label:
			_append_loading_label = RichTextLabel.new()
			_append_loading_label.bbcode_enabled = true
			_append_loading_label.text = "[wave amp=50.0 freq=4.0 connected=1]●︎●︎●︎[/wave]"
			_append_loading_label.custom_minimum_size = Vector2(0, 23)
			_append_loading_label.fit_content = true
			_append_loading_label.scroll_active = false
		if _append_loading_label.get_parent() != message_labels_container:
			message_labels_container.add_child(_append_loading_label)
		# Ensure it's at the bottom
		message_labels_container.move_child(_append_loading_label, -1)
		_append_loading_label.visible = true
	else:
		# Hide/remove the append loading label
		if _append_loading_label and is_instance_valid(_append_loading_label):
			_append_loading_label.visible = false


## This function will rerender the messaged using set `history_item`.
## Either call this function or set the `history_item` which setter will trigger it.
func render() -> void:
	if history_item.isMerged:
		%UnsplitButton.visible = true
	else:
		%UnsplitButton.visible = false
	if not (history_item and is_node_ready()): return

	if history_item.Role == ChatHistoryItem.ChatRole.USER: 
		_setup_user_message()
		
	else: 
		_setup_model_message()

	_display_markdown = label.markdown_text
	_display_bbcode = label.text
	visible = history_item.Visible

	_update_tokens_cost()

	history_item.rendered_node = self

	# Clear tool blocks dictionary before recreating labels
	# (because _create_code_labels clears message_labels_container children)
	_tool_blocks.clear()
	_request_metadata_block = null

	_create_code_labels()
	_create_reasoning_blocks()
	_create_tool_blocks()
	_create_request_metadata_block()

	# Labels created above (text parts, tool/reasoning blocks) must pick up the
	# chat text size — deferred so children built inside their _ready exist.
	call_deferred("_apply_chat_font_size")

## A tool round changes the accumulated body. Reuse its existing controls,
## including tool blocks that already received their results.
func append_agent_round() -> void:
	if history_item.Error or (history_item.HcpData and history_item.HcpStructure):
		render()
		return
	_display_markdown = history_item.get_display_message()
	_display_bbcode = label.format_markdown(_display_markdown)
	_update_tokens_cost()
	_body_index = _reasoning_count
	var first_unplaced := _create_code_labels()
	for index in range(first_unplaced, history_item.ToolExecutions.size()):
		var execution: Dictionary = history_item.ToolExecutions[index]
		var block: ToolCallBlockScript = _tool_blocks.get(execution.get("call_id", ""))
		if block == null or block.get_index() >= _body_index:
			_append_tool_block(execution)
	for child: Node in message_labels_container.get_children().slice(_body_index):
		if child != _append_loading_label:
			message_labels_container.remove_child(child)
			child.queue_free()
	_create_reasoning_blocks(_reasoning_count)
	_body_index = -1
	message_labels_container.show()


#region Chat text size
const _RTL_FONT_SIZE_KEYS: Array[String] = ["normal_font_size", "bold_font_size",
	"italics_font_size", "bold_italics_font_size", "mono_font_size"]

## Ratio the collapsed-height budgets are currently scaled by (1.0 = theme default).
var _chat_font_ratio: float = 1.0


## Apply the chat-scoped text size (View → Chat Text Larger/Smaller/Reset,
## SingletonObject.chat_font_size) to every RichTextLabel in this message, and
## scale the collapsed-height budgets by the font ratio so bigger text shows
## roughly the same number of LINES instead of clipping. Width needs no work —
## RichTextLabel autowraps to the pane. 0 = remove overrides (theme default).
func _apply_chat_font_size() -> void:
	var font_size: int = SingletonObject.chat_font_size
	_apply_font_overrides(self, font_size)

	var default_size: int = SingletonObject.theme_default_font_size()
	var ratio: float = 1.0
	if font_size > 0 and default_size > 0:
		ratio = float(font_size) / float(default_size)
	if not is_equal_approx(ratio, _chat_font_ratio):
		var factor: float = ratio / _chat_font_ratio
		custom_starting_size *= factor
		max_message_size_limit *= factor
		if resize_scroll_container != null \
				and resize_scroll_container.custom_minimum_size.y > 0.0:
			resize_scroll_container.custom_minimum_size.y *= factor
		_chat_font_ratio = ratio


func _apply_font_overrides(node: Node, font_size: int) -> void:
	if node.is_queued_for_deletion():
		return
	var rich_text := node as RichTextLabel
	if rich_text != null:
		var updating := false
		for key in _RTL_FONT_SIZE_KEYS:
			var overridden := rich_text.has_theme_font_size_override(key)
			if font_size == 0 and not overridden:
				continue
			if font_size > 0 and overridden and rich_text.get_theme_font_size(key) == font_size:
				continue
			if not updating:
				rich_text.begin_bulk_theme_override()
				updating = true
			if font_size > 0:
				rich_text.add_theme_font_size_override(key, font_size)
			else:
				rich_text.remove_theme_font_size_override(key)
		if updating:
			rich_text.end_bulk_theme_override()
	for child in node.get_children():
		_apply_font_overrides(child, font_size)
#endregion Chat text size


func set_edit(on: = true) -> void:
	if on:
		await get_tree().process_frame
		message_labels_container.visible = false
		text_message_container.visible = true
		%SetTextButton.visible = true
		text_edit.text = history_item.Message  # Pre-populate with current content
		text_edit.grab_focus()
	else:
		_exit_edit_mode()

func _exit_edit_mode():
	text_message_container.visible = false
	%SetTextButton.visible = false
	message_labels_container.visible = true

func _update_tokens_cost() -> void:
	var cost_dollars := history_item.RecordedCostUsd
	if cost_dollars < 0.0:
		var provider: BaseProvider = history_item.provider
		cost_dollars = (
			history_item.InputTokens * provider.input_token_cost +
			history_item.OutputTokens * provider.output_token_cost
		) / 1_000_000.0 if provider != null else 0.0

	tokens_cost.visible = true
	var cost_text := _format_cost(cost_dollars)
	var total_tokens: int = history_item.InputTokens + history_item.OutputTokens

	if history_item.EstimatedTokenCost:
		tokens_cost.text = "%s/%s" % [history_item.EstimatedTokenCost, total_tokens]
		tokens_cost.tooltip_text = "Estimated %s tokens, used %s (%s)" % [
			history_item.EstimatedTokenCost, total_tokens, cost_text
		]
	else:
		if cost_dollars > 0:
			tokens_cost.text = "%s (%s)" % [total_tokens, cost_text]
		else:
			tokens_cost.text = "%s" % total_tokens
		tokens_cost.tooltip_text = "Input: %d, Output: %d (%s)" % [
			history_item.InputTokens, history_item.OutputTokens, cost_text
		]
	if history_item.Role == ChatHistoryItem.ChatRole.USER and history_item.RecordedCostUsd > 0.0:
		tokens_cost.tooltip_text = "Earlier requests: %s" % cost_text


## Format cost for display - uses cents for small amounts, dollars for larger
func _format_cost(dollars: float) -> String:
	if dollars < 0.001:
		# Very tiny amounts - show fractions of cents
		return "%.3f¢" % (dollars * 100)
	elif dollars < 0.01:
		# Small amounts - show in cents with 2 decimals
		return "%.2f¢" % (dollars * 100)
	elif dollars < 1.0:
		# Medium amounts - show in cents, whole number
		return "%.0f¢" % (dollars * 100)
	else:
		# Large amounts - show in dollars
		return "$%.2f" % dollars


## Will disable/enable nodes in the `controls` group which contains all message buttons
func _toggle_controls(enabled:= true):
	if is_inside_tree():
		get_tree().call_group("controls", "set_disabled", not enabled)

func _setup_user_message() -> void:
	#%LeftMarginControl.visible = true
	right_control.visible = true
	right_control.get_node("%AvatarName").text = SingletonObject.preferences_popup.get_user_initials()
	right_control.get_node("%MsgSenderAvatar").tooltip_text = SingletonObject.preferences_popup.get_user_full_name()

	if history_item.HcpData:
		set_dynamic_data(history_item.HcpStructure, history_item.HcpData)
	else:
		label.markdown_text = history_item.Message
		label.set("theme_override_colors/default_color", Color.WHITE)

	if regeneratable:
		%RegenerateButton.visible = true

	var style: StyleBoxFlat = get_node("%PanelContainer").get("theme_override_styles/panel")
	style.bg_color = user_message_color
	
func set_dynamic_data(parameters: Dictionary, data: Dictionary):
	var controls: = Core.dynamic_ui_generator.process_parameters(parameters, false)

	# delete current nodes
	for child in dynamic_output_container.get_children():
		child.free()

	for ctrl in controls:
		dynamic_output_container.add_child(ctrl)

	Core.dynamic_ui_generator.set_output(dynamic_output_container, data)


func _setup_model_message():
	#%RightMarginControl.visible = true
	if get_parent() is not SliderContainer:
		left_control.visible = true
	left_control.get_node("PanelContainer/Label").text = history_item.ModelShortName
	left_control.get_node("PanelContainer").tooltip_text = history_item.ModelName

	for ch in %ImagesGridContainer.get_children(): ch.free()

	for image in history_item.Images:
		var img_node = ChatImage.create(image)

		# tell the vBoxChat if image is activated
		img_node.image_active_state_changed.connect(
			func(active: bool):
				(get_parent() as VBoxChat).image_activated.emit(img_node, active)
		)

		%ImagesGridContainer.add_child(img_node)

	label.set("theme_override_colors/default_color", Color.BLACK)

	var style: StyleBox = get_node("%PanelContainer").get("theme_override_styles/panel")

	var continue_btn = get_node("%ContinueButton") as Button
	continue_btn.visible = not history_item.Complete

	if history_item.HcpData and history_item.HcpStructure:
		set_dynamic_data(history_item.HcpStructure, history_item.HcpData)
	elif history_item.Error:
		label.text = "An error occurred:\n%s" % history_item.Error
		style.bg_color = error_message_color
		# Ensure controls are enabled for error messages so user can copy/delete/etc
		_toggle_controls(true)
	else:
		label.markdown_text = history_item.get_display_message()
		style.bg_color = bot_message_color
	#await get_tree().process_frame


## Instantiates new message node
## Load on demand because the scene owns this script.
static var message_scene: PackedScene:
	get: return load("res://Scenes/MessageMarkdown.tscn")
static func new_message() -> MessageMarkdown:
	var msg: MessageMarkdown = message_scene.instantiate()
	return msg


# Continues the generation of the response
func _on_continue_button_pressed():
	if history_item:
		loading = true
		history_item = await SingletonObject.chat.continue_response(history_item)
		loading = false

func _on_clip_button_pressed():
	# Use error text if this is an error message, otherwise use markdown_text
	var text_to_copy: String = ""
	if history_item and history_item.Error:
		text_to_copy = "Error: %s" % history_item.Error
	else:
		text_to_copy = _display_markdown
	DisplayServer.clipboard_set(text_to_copy + "\n")


func _on_note_button_pressed():


	if history_item.Images.size() > 0:

		for image in history_item.Images:

			var caption_title: String = image.get_meta("caption", "")
			if caption_title.length() > 24:
				caption_title = caption_title.substr(0, 15) + "..."

			SingletonObject.notes_container.add_note(
				Note.create_image_note(caption_title, image.duplicate()),
				image.get_meta("caption", "")
			)

	else:
		# Determine what text to add to notes
		var note_text: String = ""
		var display_text: String = history_item.get_display_message()

		# Check for error message first
		if history_item.Error and not history_item.Error.is_empty():
			note_text = "Error: %s" % history_item.Error
		# Export the same combined text shown in an agent-turn bubble.
		elif not display_text.is_empty():
			note_text = display_text
		# If HcpData exists (for HCP Core services), serialize it to JSON
		elif history_item.HcpData and not history_item.HcpData.is_empty():
			note_text = JSON.stringify(history_item.HcpData, "\t")
		# Fallback to the label's markdown text
		else:
			note_text = _display_markdown

		SingletonObject.notes_container.add_note(
			Note.create_text_note("Chat Note", note_text),
		)

	SingletonObject.main_ui.set_notes_pane_visible(true)


# methods that depend on SingletonObject.Chats are disabled if the service type is not chat
func _on_delete_button_pressed():
	SingletonObject.Chats.remove_chat_history_item(history_item)
	
func _on_regenerate_button_pressed():
	SingletonObject.Chats.regenerate_response(history_item)


func _on_edit_button_pressed():
	set_edit()


func _on_hide_button_pressed():
	SingletonObject.Chats.hide_chat_history_item(history_item, null, false)

# since auto scroll on text selection is kinda broken
# we made a workaround

# code below emits a `message_selection` signal when text selection starts or ends
# if mouse is not pressed emit false
# if mouse is pressed AND some of richtext labels have selected text emit true

var _pressed: = false
func _on_gui_input(event: InputEvent):
	if event is InputEventMouseButton:
		_pressed = event.is_pressed()
		#if not _pressed:
			#get_parent().message_selection.emit(self, false)
		return


## Class that represents a message text segment
## If it has set syntax, it's treated like a code label
class TextSegment:
	var syntax: String
	var content: String
	var unlabelled_code: bool

	func _init(content_: String, syntax_: String = "", unlabelled_code_: bool = false):
		content = content_
		syntax = syntax_
		unlabelled_code = unlabelled_code_

	func _to_string() -> String:
		if syntax:
			return "%s: %s" % [syntax, content]
		else:
			return content


var _regex = RegEx.new()
func _extract_text_segments(text: TextSegment) -> Array[TextSegment]:
	_regex.compile(r"(\[code(?: syntax=(?P<syntax>.*?))?\])(?P<content>(.|\-{3}&\n|\n)*?)(\[\/code\])")

	var found: Array[TextSegment] = []

	var keep_searching = true
	var offset = 0

	var match_: RegExMatch

	# keep searching until we find a code block that's not one line
	while keep_searching:
		match_ = _regex.search(text.content, offset)

		if not match_: return [text]

		# if it's one line code we'll just skip it by setting the offset and searching again
		if match_.get_string().count("\n") == 0:
			offset = match_.get_end()
			continue
		else:
			keep_searching = false

	# replace this text segment with extracted text segments from it
	# if theres no code blocks in it, it will just return array with this same element
	var new_ts1 = _extract_text_segments(TextSegment.new(text.content.substr(0, match_.get_start())))
	found.append_array(new_ts1)

	# if theres no syntax, just set it to anything but empty string
	# since empty string would mean it's not a code block
	var syntax = match_.get_string("syntax")
	var unlabelled_code: bool = syntax.is_empty()
	if not syntax: syntax = "Plain Text"

	# place code block between them
	found.append(TextSegment.new(match_.get_string("content"), syntax, unlabelled_code))

	# same thing
	var new_ts2 = _extract_text_segments(TextSegment.new(text.content.substr(match_.get_end())))
	found.append_array(new_ts2)
		

	return found


func update_linked_dict(dict_index: String, UUID: String) -> void:
	history_item.LinkedMemories[dict_index] = UUID


func update_expanded(dict_index: String, is_expanded: bool) -> void:
	history_item.CodeLabelsState[dict_index] = is_expanded

#signal code_labels_updated
## Regex for tool block markers: {{TOOL_BLOCK:N}}
var _tool_block_regex: RegEx = null

var _body_index := -1
var _reasoning_count := 0

func _body_child() -> Control:
	if _body_index >= 0 and _body_index < message_labels_container.get_child_count():
		return message_labels_container.get_child(_body_index) as Control
	return null


func _place_body_child(node: Control) -> void:
	if node.get_parent() == null:
		message_labels_container.add_child(node)
		if _body_index >= 0:
			_apply_font_overrides(node, SingletonObject.chat_font_size)
	if _body_index >= 0:
		if node.get_index() != _body_index:
			message_labels_container.move_child(node, _body_index)
		_body_index += 1


func _create_code_labels() -> int:
	var segments: Array[TextSegment] = _extract_text_segments(TextSegment.new(_display_bbcode))
	var chat_title: String = "Chat"
	var chat_node: Node = get_parent()
	while chat_node != null and not chat_node is VBoxChat:
		chat_node = chat_node.get_parent()
	if chat_node is VBoxChat and chat_node.chat_history != null:
		chat_title = chat_node.chat_history.HistoryName
	var preview_html: Callable = EditorPane.request_html_preview
	var block_number: int = 0

	# Hide the label since we're showing the message content in nodes below
	# but keep it so we can access the message content easily
	label.visible = false

	if _body_index < 0:
		for child in message_labels_container.get_children():
			message_labels_container.remove_child(child)
			child.queue_free()

	var indexes: int = history_item.Images.size()
	indexes += 1

	# Track which tool executions we've rendered (for interleaving)
	var tool_exec_index: int = 0

	for ts in segments:
		if ts.syntax:
			block_number += 1
			var code_key := [ts.content, ts.syntax, ts.unlabelled_code, indexes]
			var existing := _body_child()
			if existing is CodeMarkdownLabel and existing.get_meta("body_code", []) == code_key:
				_place_body_child(existing)
				indexes += 1
				continue
			var temp_UUID: String = ""
			var temp_expanded: bool = true
			if history_item.LinkedMemories.has(str(indexes)):
				temp_UUID = history_item.LinkedMemories.get(str(indexes))
			if history_item.CodeLabelsState.has(str(indexes)):
				temp_expanded = history_item.CodeLabelsState.get(str(indexes))
				first_time_message = false
			elif first_time_message and ts.content.split("\n").size() >= max_lines_expanded_code_segment:
				temp_expanded = false
			var node := CodeMarkdownLabel.create(ts.content, ts.syntax, str(indexes), temp_UUID, temp_expanded,
				preview_html, "%s · block %d" % [chat_title, block_number], ts.unlabelled_code)
			node.created_text_note.connect(update_linked_dict)
			node.update_expanded.connect(update_expanded)
			node.set_meta("body_code", code_key)
			indexes += 1
			_place_body_child(node)
		else:
			# Handle tool block markers in text segments
			tool_exec_index = _create_text_with_tool_blocks(ts.content, tool_exec_index)
	return tool_exec_index


## Creates text labels with tool blocks interleaved at marker positions.
## Returns the updated tool execution index.
func _create_text_with_tool_blocks(text: String, tool_exec_start: int) -> int:
	# Initialize regex if needed
	if not _tool_block_regex:
		_tool_block_regex = RegEx.new()
		_tool_block_regex.compile(r"\{\{TOOL_BLOCK:(\d+)\}\}")

	var tool_exec_index = tool_exec_start
	var last_end = 0
	var matches = _tool_block_regex.search_all(text)

	for match_ in matches:
		# Add text before the marker
		var before_text = text.substr(last_end, match_.get_start() - last_end).strip_edges()
		if not before_text.is_empty():
			_add_text_label(before_text)

		# Render tool blocks for this marker
		var count = int(match_.get_string(1))
		for i in range(count):
			if tool_exec_index < history_item.ToolExecutions.size():
				_append_tool_block(history_item.ToolExecutions[tool_exec_index])
				tool_exec_index += 1

		last_end = match_.get_end()

	# Add remaining text after last marker
	var remaining_text = text.substr(last_end).strip_edges()
	if not remaining_text.is_empty():
		_add_text_label(remaining_text)

	return tool_exec_index


## Helper to add a RichTextLabel for text content
func _add_text_label(text: String) -> void:
	var existing := _body_child() as RichTextLabel
	if existing != null and existing != _append_loading_label and existing.text == text:
		_place_body_child(existing)
		return
	var node := RichTextLabel.new()
	node.threaded = true
	node.fit_content = true
	node.bbcode_enabled = true
	node.selection_enabled = true
	node.text = text
	node.context_menu_enabled = true
	node.mouse_filter = Control.MOUSE_FILTER_PASS

	# set the color for model message
	if history_item.Role != ChatHistoryItem.ChatRole.USER:
		node.set("theme_override_colors/default_color", Color.BLACK)

	_place_body_child(node)


func _on_expand_button_pressed() -> void:
	_expanded = !_expanded
	if _expanded:
		expand_message()
	else:
		contract_message()


var expand_tween: Tween
func expand_message() -> void:
	_animate_called_from_button = true
	if v_box_container.size.y > max_message_size_limit:
			max_message_size_limit = v_box_container.size.y
	if _last_custom_size_y == 0 or _last_custom_size_y < 100:
		_last_custom_size_y = max_message_size_limit
	resize_scroll_container.visible = true
	resize_drag_control.visible = true
	_animate_expand(_last_custom_size_y, 0.0, Color.WHITE)
	_animate_called_from_button = false


func contract_message() -> void:
	if not is_inside_tree():
		return
	_animate_called_from_button = true
	_animate_expand(0.0, -90.0, expand_icon_color)
	await get_tree().create_timer(expand_anim_duration- 0.24).timeout
	resize_scroll_container.visible = false
	resize_drag_control.visible = false
	_animate_called_from_button = false


var _animate_called_from_button: bool = false
func _animate_expand(new_size: float, new_rotation: float, new_icon_color: Color) -> Tween:
	if expand_tween and expand_tween.is_running():
			expand_tween.kill()
	expand_tween = create_tween().set_ease(expand_ease_type).set_trans(expand_transition_type)
	expand_tween.finished.connect(_enable_expand_button)
	expand_tween.tween_property(resize_scroll_container, "custom_minimum_size:y", new_size, expand_anim_duration)
	expand_tween.set_parallel()
	expand_tween.tween_property(expand_button,"rotation", deg_to_rad(new_rotation), expand_anim_duration)
	expand_tween.set_parallel()
	expand_tween.tween_property(expand_button, "modulate", new_icon_color, expand_anim_duration)
	return expand_tween


func _enable_expand_button() -> void:
	expand_button.disabled = false


func _on_unsplit_button_pressed() -> void:
	# Set the current message in the SingletonObject
	SingletonObject.current_message = self
	
	# Get references to the UnsplitedChatMessages and MessagesHolder nodes
	var unsplit_messages_container = get_unsplit_messages_container()
	var messages_holder = unsplit_messages_container.find_child("MessagesHolder")
	
	# Clear existing children in MessagesHolder (optional, depending on your use case)
	clear_messages_holder(messages_holder)
	
	# Handle text messages if they exist
	var display_text: String = history_item.get_display_message()
	if not display_text.is_empty():
		split_and_display_text_messages(display_text, messages_holder)
	# Handle images if they exist
	if history_item.Images:
		split_and_display_images(history_item.Images, messages_holder)
	
	# Make the UnsplitedChatMessages section visible
	unsplit_messages_container.visible = true


# Helper function to get the UnsplitedChatMessages container
func get_unsplit_messages_container() -> Node:
	return get_parent().get_parent().get_parent().get_parent().get_parent().get_parent().get_parent().find_child("UnsplitedChatMessages")


# Helper function to clear all children in the MessagesHolder
func clear_messages_holder(messages_holder: Node) -> void:
	for child in messages_holder.get_children():
		child.queue_free()


# Helper function to split and display text messages
func split_and_display_text_messages(message: String, messages_holder: Node) -> void:
	var split_parts: Array = message.split("\u200B\u200C\u200D", false)  # Split by the invisible separator
	for part in split_parts:
		var message_instance = create_message_instance()
		var new_history_item = create_history_item_for_text(part.strip_edges())
		message_instance.history_item = new_history_item
		messages_holder.add_child(message_instance)
		if part == " ":
			print("epty part is: ", part)
			message_instance.visible = false


# Helper function to split and display images
func split_and_display_images(images_list: Array, messages_holder: Node) -> void:
	for image in images_list:
		var message_instance = create_message_instance()
		var new_history_item = create_history_item_for_image(image)
		message_instance.history_item = new_history_item
		messages_holder.add_child(message_instance)


# Helper function to create a new message instance
func create_message_instance() -> Node:
	var message_instance = message_scene.instantiate()
	message_instance.find_child("UnsplitButton").visible = false
	message_instance.find_child("HideButton").visible = false
	message_instance.find_child("PanelContainer").size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return message_instance


# Helper function to create a ChatHistoryItem for text
func create_history_item_for_text(text: String) -> ChatHistoryItem:
	var new_history_item = ChatHistoryItem.new()
	new_history_item.Message = text
	new_history_item.Role = history_item.Role
	new_history_item.ModelName = history_item.ModelName
	new_history_item.ModelShortName = history_item.ModelShortName
	return new_history_item


# Helper function to create a ChatHistoryItem for an image
func create_history_item_for_image(image) -> ChatHistoryItem:
	var new_history_item = ChatHistoryItem.new()
	new_history_item.Images.append(image)
	new_history_item.Role = history_item.Role
	new_history_item.ModelName = history_item.ModelName
	new_history_item.ModelShortName = history_item.ModelShortName
	return new_history_item

func _on_extract_editor_button_pressed() -> void:
	SingletonObject.editor_pane.update_current_text_tab("chat response" , history_item.get_display_message())


func _on_left_card_button_pressed() -> void:
	var slider = get_parent() as SliderContainer
	slider.previous_child()


func _on_right_card_button_pressed() -> void:
	var slider = get_parent() as SliderContainer
	slider.next_child()


func _block_input() -> void:
	%BlockInputControl.visible = true
	%BlockInputControl.mouse_filter = MOUSE_FILTER_STOP


func _enable_input() -> void:
	%BlockInputControl.visible = false
	%BlockInputControl.mouse_filter = MOUSE_FILTER_IGNORE


var _resize_dragging: bool = false
var _last_mouse_posistion_y: float = 0.0
func _on_resize_control_gui_input(event: InputEvent) -> void:
	if _last_mouse_posistion_y == 0:
		_last_mouse_posistion_y = get_global_mouse_position().y
	if _expanded:
		if event is InputEventMouseButton:
			if event.button_index == MOUSE_BUTTON_LEFT and event.is_pressed():
				_resize_dragging = true
			elif event.button_index == MOUSE_BUTTON_LEFT and !event.is_pressed():
				_resize_dragging = false
	if event is InputEventMouseMotion and _resize_dragging:
		_resize_vertical(get_global_mouse_position().y, _last_mouse_posistion_y)
	
	_last_mouse_posistion_y = get_global_mouse_position().y


func _resize_vertical(current_mouse_pos_y: float, last_mouse_pos_y: float) -> void:
	var difference: float = current_mouse_pos_y - last_mouse_pos_y
	
	if resize_scroll_container.custom_minimum_size.y + difference < min_message_size_limit and min_message_size_limit != 0:
		resize_scroll_container.custom_minimum_size.y = min_message_size_limit
	elif resize_scroll_container.custom_minimum_size.y + difference > max_message_size_limit and max_message_size_limit != 0:
		resize_scroll_container.custom_minimum_size.y = max_message_size_limit
	else:
		resize_scroll_container.custom_minimum_size.y += difference
		_last_custom_size_y = resize_scroll_container.custom_minimum_size.y


func _setup_sizes() -> void:
	# This resizes the scroll container
	max_message_size_limit = v_box_container.size.y
	if !first_time_message:
		if _last_custom_size_y != 0:
			resize_scroll_container.custom_minimum_size.y = _last_custom_size_y
		else:
			resize_scroll_container.custom_minimum_size.y = custom_starting_size
			_last_custom_size_y = custom_starting_size
		return
	
	_last_custom_size_y = v_box_container.size.y
	if message_labels_container.get_child_count() > 0:
		for i in message_labels_container.get_children():
			if i is CodeMarkdownLabel:
				_last_custom_size_y = _last_custom_size_y - i.size.y
	resize_scroll_container.custom_minimum_size.y = v_box_container.size.y


func _update_sizes() -> void:
	var new_size: = v_box_container.size.y
	if message_labels_container.get_child_count() > 0:
		for i in message_labels_container.get_children():
			if i is CodeMarkdownLabel:
				new_size = new_size - i.size.y
	resize_scroll_container.custom_minimum_size.y = new_size
	
	if v_box_container.size.y < max_message_size_limit:
		max_message_size_limit = _last_custom_size_y
	resize_scroll_container.custom_minimum_size.y = v_box_container.size.y

func _update_scroll_container_size() -> void:
	if !_animate_called_from_button and !_resize_dragging:
		_animate_expand(v_box_container.size.y +1, expand_button.rotation, expand_button.modulate)

func _on_message_text_edit_text_set() -> void:
	if !text_edit.text.is_empty():
		history_item.Message = text_edit.text
		text_edit.text = ""
		text_message_container.visible = false
		%SetTextButton.visible = false
		await get_tree().process_frame
		render()

		message_labels_container.visible = true
		_update_sizes()
	else:
		text_message_container.visible = false
		%SetTextButton.visible = false
		message_labels_container.visible = false


# ============================================================================
# Reasoning Block Rendering
# ============================================================================

## Create reasoning/thinking blocks from the history item's Reasoning sequence.
## v1: rendered at the top of the message (above the response text), in order.
## message_labels_container is cleared/rebuilt each render by _create_code_labels,
## so no live-update dictionary is needed here (unlike tool blocks).
func _create_reasoning_blocks(start: int = 0) -> void:
	var reasoning := history_item.get_display_reasoning()
	for index in range(start, reasoning.size()):
		var block := ReasoningBlockScript.create(reasoning[index])
		message_labels_container.add_child(block)
		message_labels_container.move_child(block, index)
		if _body_index >= 0:
			_apply_font_overrides(block, SingletonObject.chat_font_size)
	_reasoning_count = reasoning.size()


# ============================================================================
# Tool Call Block Rendering
# ============================================================================

## Dictionary mapping tool_id -> ToolCallBlockScript for live updates
var _tool_blocks: Dictionary = {}

func _append_tool_block(execution: Dictionary) -> void:
	var tool_id: String = execution.get("call_id", "")
	var block: ToolCallBlockScript = _tool_blocks.get(tool_id)
	if _body_index < 0 or block == null or block.get_index() < _body_index:
		block = ToolCallBlockScript.create(execution)
		_tool_blocks[tool_id] = block
	_place_body_child(block)

## Create tool call blocks from the history item's ToolExecutions array
func _create_tool_blocks() -> void:
	if not history_item.IsToolCall or history_item.ToolExecutions.is_empty():
		return

	for execution in history_item.ToolExecutions:
		var tool_id = execution.get("call_id", "")

		if _tool_blocks.has(tool_id):
			# Update existing block
			var block: ToolCallBlockScript = _tool_blocks[tool_id]
			if execution.has("result"):
				block.set_result(execution.get("result", ""), execution.get("status") == "error")
		else:
			_append_tool_block(execution)


## Update a tool execution with result data (called during live tool execution)
func update_tool_execution(tool_id: String, result: String, is_error: bool = false) -> void:
	if _tool_blocks.has(tool_id):
		# Update existing block
		var block: ToolCallBlockScript = _tool_blocks[tool_id]
		block.set_result(result, is_error)
	else:
		# Block doesn't exist yet - find the execution data and create it
		for execution in history_item.ToolExecutions:
			if execution.get("call_id") == tool_id:
				var block := ToolCallBlockScript.create(execution)
				_tool_blocks[tool_id] = block
				message_labels_container.add_child(block)
				_apply_font_overrides(block, SingletonObject.chat_font_size)
				if not result.is_empty():
					block.set_result(result, is_error)
				break

	await get_tree().process_frame
	_update_sizes()


# ============================================================================
# Request Metadata Block Rendering (for USER messages)
# ============================================================================

## The request metadata block (only one per user message)
var _request_metadata_block: RequestMetadataBlockScript = null


## Create request metadata block from the history item's RequestMetadata
func _create_request_metadata_block() -> void:
	# Only for USER messages with metadata
	if history_item.Role != ChatHistoryItem.ChatRole.USER:
		return

	if history_item.RequestMetadata.is_empty():
		return

	# Don't recreate if already exists
	if _request_metadata_block != null:
		return

	_request_metadata_block = RequestMetadataBlockScript.create(history_item.RequestMetadata)
	message_labels_container.add_child(_request_metadata_block)
	# Block is added at the end, so it appears after the message

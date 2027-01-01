# Manages a single chat interaction
class_name VBoxChat
extends VBoxContainer

@warning_ignore("unused_signal")
signal memorize_item(text_to_memorize:String)

# emitted when text selection for any of rich text labels start or end
@warning_ignore("unused_signal")
signal message_selection(message: MessageMarkdown, active: bool)

## emitted when user activates a image for editing
## MessageMarkdown emits this signal
@warning_ignore("unused_signal")
signal image_activated(image: ChatImage, active: bool)

# Add this to your existing signals
signal multi_message_updated(container: MultiSliderContainer, index: int)

@onready var scroll_container = get_parent() as ScrollContainer

var chat_history: ServiceHistory
var MainTabContainer

var Parent

## initialize the box
func _init(_parent):
	self.Parent = _parent
	self.MainTabContainer = _parent
	self.name = _parent.name + "_VBoxChat"
	self.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	self.size_flags_vertical = Control.SIZE_EXPAND_FILL


func _ready():
	self.size = self.Parent.size
	message_selection.connect(
		func(_msg: MessageMarkdown, active: bool):
			_text_selection = active
	)

	image_activated.connect(_on_image_activated)
	
	if is_instance_valid(chat_history.provider) and not chat_history.provider.is_inside_tree():
		add_child(chat_history.provider)


func _notification(what):
	match what:
		NOTIFICATION_CHILD_ORDER_CHANGED:
			_messages_list_changed()


func _messages_list_changed():
	
	# When exiting it could happen we get a "Left operand if 'is' is a  previously freed instance"
	# so just check if it's still valid, if not we're exiting the program anyways so it doesn't matter
	if is_instance_valid(chat_history.provider) and chat_history.provider is HumanProvider:
		# We want to enable editing for all messages if using the Human Provider
		for child in get_children():
			if child is MessageMarkdown:
				child.editable = true
				child.regeneratable = false

		return

	var last_message: MessageMarkdown
	# disable edit for all user messages
	for child in get_children():
		if child is MessageMarkdown:
			child.editable = false
			last_message = child
	
	if not last_message: return
	
	last_message.editable = true

var scroll_tween: Tween
var scroll_time: float = 0.8
func kill_scroll_tween() -> void:
	if scroll_tween and scroll_tween.is_running():
		scroll_tween.kill()

func scroll_to_bottom():
	# wait for message to update the scroll container dimensions
	await scroll_container.get_v_scroll_bar().changed
	# scroll to bottom
	kill_scroll_tween()
	scroll_tween = create_tween().set_ease(Tween.EASE_IN)
	scroll_tween.tween_property(scroll_container, "scroll_vertical", scroll_container.get_v_scroll_bar().max_value, scroll_time)


func scroll_to_top() -> void:
	# wait for message to update the scroll container dimensions
	await scroll_container.get_v_scroll_bar().changed
	# scroll to top
	kill_scroll_tween()
	scroll_tween = create_tween().set_ease(Tween.EASE_IN)
	scroll_tween.tween_property(scroll_container, "scroll_vertical", scroll_container.get_v_scroll_bar().min_value, scroll_time)


func ensure_node_is_visible(node: Control) -> void:
	
	# Wait for the scroll bar to update
	await scroll_container.get_v_scroll_bar().changed
	# Wait for the next frame to ensure the node is added to the scene
	await get_tree().process_frame
	var scroll_to: int = 0
	# Calculate the total height of all nodes above the target node
	for i in get_children():
		if node == i:
			break
		else:
			if i is Control:
				scroll_to += i.size.y
				
	var visible_height = scroll_container.size.y
	var node_height = node.size.y
	kill_scroll_tween()
	scroll_tween = create_tween().set_ease(Tween.EASE_IN)
	
	if node_height > visible_height:
		scroll_tween.tween_property(scroll_container, "scroll_vertical", scroll_to, scroll_time)
	else:
		var center_position = scroll_to - (visible_height - node_height) / 2
		# Clamp the scroll position between min and max values
		var max_scroll = scroll_container.get_v_scroll_bar().max_value
		scroll_tween.tween_property(scroll_container, "scroll_vertical", clamp(center_position, 0, max_scroll), scroll_time)


## Scrolls to make the BOTTOM of a node visible (for following growing content like tool calls)
func ensure_node_bottom_is_visible(node: Control) -> void:
	# Wait for the scroll bar to update
	await scroll_container.get_v_scroll_bar().changed
	# Wait for the next frame to ensure layout is updated
	await get_tree().process_frame

	var node_top: int = 0
	# Calculate the total height of all nodes above the target node
	for i in get_children():
		if node == i:
			break
		else:
			if i is Control:
				node_top += i.size.y

	var visible_height = scroll_container.size.y
	var node_height = node.size.y
	var node_bottom = node_top + node_height

	kill_scroll_tween()
	scroll_tween = create_tween().set_ease(Tween.EASE_IN)

	# Scroll so the bottom of the node is at the bottom of the visible area
	var scroll_to = node_bottom - visible_height
	var max_scroll = scroll_container.get_v_scroll_bar().max_value
	scroll_tween.tween_property(scroll_container, "scroll_vertical", clamp(scroll_to, 0, max_scroll), scroll_time)


## Creates new `MessageMarkdown` and adds it to the hierarchy. Doesn't alter the history list
## Returns null for hidden items (e.g., TOOL results that are shown in parent message)
func add_history_item(item: ChatHistoryItem, add_as_child: bool = true) -> MessageMarkdown:
	# Skip rendering for hidden TOOL items (they're displayed in parent MODEL message)
	if item.Role == ChatHistoryItem.ChatRole.TOOL and not item.Visible:
		return null

	var msg_node: MessageMarkdown = MessageMarkdown.new_message()
	msg_node.history_item = item
	item.rendered_node = msg_node

	if add_as_child:
		add_turn_node(msg_node)

	#scroll_to_bottom()

	# scroll_container.ensure_control_visible(msg_node)

	return msg_node


## Keep the active conversation above messages that are still waiting to send.
func add_turn_node(node: Node) -> void:
	add_child(node)
	if not is_inside_tree():
		return
	var insert_at := node.get_index()
	for bubble in get_tree().get_nodes_in_group("chat_pending_message"):
		if bubble.get_parent() == self and not bubble.is_queued_for_deletion():
			insert_at = mini(insert_at, bubble.get_index())
	if insert_at != node.get_index():
		move_child(node, insert_at)


## Adds a program notification to the chat box
## This message is not saved on project save
func add_program_message(message: String) -> Label:
	var label = Label.new()
	label.text = message
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	
	add_child(label)
	return label


func render_items():
	var order: int = 0 # the order of the items

	for item in chat_history.HistoryItemList:
		item.Order = order



# region Auto Scroll

# code for auto scroll on message content selection

# determines how much to scroll the chat container scroll container
# 0 being no scroll
# this being a float instead of bool allows for faster
# scroll further the mouse is outside the control
var _scroll_factor:= 0.0
var _text_selection:= false
# will check if theres open chat tab and apply the scroll factor to selected tab
func _process(delta: float):
	if _text_selection: # only if text selection is active for any rich text label
		scroll_container.scroll_vertical += _scroll_factor*(5*delta)


func _input(event):
	if event is InputEventMouseMotion: 
		if scroll_container.get_rect().has_point(event.position):
			_scroll_factor = 0
			return
		if ( _text_selection 
		and scroll_container.global_position.y > get_global_mouse_position().y 
		or scroll_container.global_position.y + scroll_container.size.y < get_global_mouse_position().y ):
			if scroll_container.get_local_mouse_position().y > scroll_container.position.y + scroll_container.get_rect().size.y:
				# scroll factor will be positive number thats difference in
				# mouse position and bottom of the chat tab
				_scroll_factor = scroll_container.get_local_mouse_position().y - scroll_container.get_rect().size.y 
			# or above it
			elif scroll_container.get_local_mouse_position().y < scroll_container.position.y:
				_scroll_factor = scroll_container.get_local_mouse_position().y
		return
	# Check if is text *probably* being currently selected
	# by checking if mouse is currently pressed
	# and that mouse is outside of the chat tab control
	
	elif event is InputEventMouseButton:
		if (
			event.button_index == MOUSE_BUTTON_LEFT and event.is_pressed()
			and scroll_container.get_rect().has_point(scroll_container.get_local_mouse_position())
			and event.get_action_strength("draw") > 0.2
		):
			_text_selection = true
			_scroll_factor = 0
		elif event.button_index == MOUSE_BUTTON_LEFT and !event.is_pressed():
			_scroll_factor = 0
			_text_selection = false


## When image is activated, deactivate all other images as only one at the time can be active
func _on_image_activated(chat_image: ChatImage, active: bool):
	for chi in chat_history.HistoryItemList:
		# skip if there's no rendered node
		if not chi.rendered_node: continue

		for c_image: ChatImage in chi.rendered_node.images:
			if c_image == chat_image: c_image.active = active
			else: c_image.active = false


# Update the existing add_multi_message function
func add_multi_slider(messages: Array) -> MultiSliderContainer:
	var multi_slider_container: MultiSliderContainer = MultiSliderContainer.new()
	await multi_slider_container.ready

	if messages == null or messages.size() < 1:
		return multi_slider_container

	for i in messages:
		i = i as ChatHistoryItem
		var msg_node = MessageMarkdown.new_message()
		msg_node.history_item = i
		i.rendered_node = msg_node
		
		multi_slider_container.add_item(msg_node)

	# Connect the message_updated signal
	multi_slider_container.message_updated.connect(
		func(index: int): 
			multi_message_updated.emit(multi_slider_container, index)
	)

	add_child(multi_slider_container)
	return multi_slider_container

# Add new function to update a specific message in a multi-message container
func update_multi_message(container: MultiSliderContainer, index: int, new_history_item: ChatHistoryItem) -> void:
	container.update_message(index, new_history_item)

# Add new function to create a multi-message container from a single message
func create_multi_message_from(history_item: ChatHistoryItem) -> MultiSliderContainer:
	var messages = [history_item]
	return await add_multi_slider(messages)

# Add new function to add a message to existing container
func add_to_multi_message(container: MultiSliderContainer, history_item: ChatHistoryItem) -> void:
	var msg_node = MessageMarkdown.new_message()
	msg_node.history_item = history_item
	history_item.rendered_node = msg_node
	container.add_item(msg_node)

class_name undoMain
extends Node

var closed_chat_data: ChatHistory  # Store the data of the closed chat
var control: Control  # Store the tab control
var container: TabContainer  # Store the TabContainer

# Data to store deleted tabs for 5 minutes
var deleted_tabs = {}  # Dictionary to store deleted tabs and their data
#we use it for set up max time after what we remove item in deleted_tabs
var TimeForRemove = 180.0

# Chat tabs no longer come through here. Closing a chat sets
# ServiceHistory.Deleted and the chat pane's filter hides it (DCR 01a017494904),
# which makes chat undo unlimited in time and durable across save/load — neither
# of which a 180-second timer holding a live Control could give. store_deleted_tab
# and store_deleted_tab_right retired with that change; editor tabs still use
# store_deleted_tab_mid below.
func store_deleted_tab_mid(control_: Control, title: String, WhichWindow: String) -> void:
	# Node names repeat once a tab is detached, so the entry is keyed by instance.
	var key := str(control_.get_instance_id())
	if deleted_tabs.has(key):
		return
	var editor := control_ as Editor

	var timer := Timer.new()
	add_child(timer)
	timer.wait_time = TimeForRemove
	timer.one_shot = true
	timer.timeout.connect(_free_deleted_tab.bind(key))

	deleted_tabs[key] = {
		"WhichWindow": WhichWindow,
		"title": title,
		"state": editor.capture_closed_tab_state() if editor != null else {},
		"control": control_,
		"timer": timer
	}

	timer.start()


## Frees every closed tab still held for Undo. Quitting with one alive crashes the
## engine: the renderer is gone before the tab's viewports are.
func free_deleted_tabs() -> void:
	for key: String in deleted_tabs.keys():
		_free_deleted_tab(key)


func _free_deleted_tab(key: String) -> void:
	var data: Dictionary = deleted_tabs[key]
	deleted_tabs.erase(key)
	var timer: Timer = data["timer"]
	timer.stop()
	timer.queue_free()
	var state: Dictionary = data["state"]
	Editor.release_closed_tab_state(state)
	if is_instance_valid(data["control"]):
		var control_: Control = data["control"]
		control_.queue_free()

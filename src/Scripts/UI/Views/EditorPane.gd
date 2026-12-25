### Reference Information ###
### Title: EditorPane
## This is for a tabbed editor in the middle pane of the main work chat view.
class_name EditorPane
extends Control



enum LAYOUT {HORIZONTAL, VERTICAL}

static var _activity_icon: Texture2D
static var _unsaved_changes_icon: = preload("res://assets/icons/slider_grabber.svg")
static var _unsaved_changes_file_icon: = preload("res://assets/icons/half_circle_left.svg")
static var _unsaved_changes_associated_icon: = preload("res://assets/icons/half_circle_right.svg")
#@warning_ignore("unused_variable")
#static var _incoplete_snippet_icon: = preload("res://assets/icons/warning_circle.svg")
@warning_ignore("unused_variable")
var _is_Completed

var current_layout: LAYOUT

@onready var Tabs: TabContainer = %TabContainer

@onready var LeftControl: Control = $"./VBoxContainer/HBoxContainer/LeftControl"
@onready var RightControl: Control = $"VBoxContainer/HBoxContainer/RightControl"
@onready var BottomControl: Control = $"VBoxContainer/BottomControl"

@onready var _toggle_all_button: Button = %ToggleAllButton
@onready var buffer_control_editor: Control = %BufferControlEditor

var counter_for_remove

## Agent → Activity Log editor mapping
var _activity_log_editors: Dictionary = {}

func _ready():
	_last_state = false
	_is_Completed = true
	self.Tabs.get_tab_bar().tab_close_display_policy = TabBar.CLOSE_BUTTON_SHOW_ALWAYS
	self.Tabs.get_tab_bar().tab_close_pressed.connect(_on_close_tab.bind(self.Tabs))
	self.Tabs.get_tab_bar().gui_input.connect(_on_tab_bar_gui_input)
	SingletonObject.UpdateUnsavedTabIcon.connect(update_tabs_icon)
	SingletonObject.mcp_tool_executed.connect(_on_mcp_tool_executed)


func _on_tab_bar_gui_input(event: InputEvent) -> void:
	if not (event is InputEventMouseButton):
		return
	var mb := event as InputEventMouseButton
	if not (mb.pressed and mb.double_click and mb.button_index == MOUSE_BUTTON_LEFT):
		return
	var tab_idx: int = Tabs.get_tab_bar().get_tab_idx_at_point(mb.position)
	if tab_idx < 0:
		return
	_show_rename_tab_dialog(tab_idx)


func _show_rename_tab_dialog(tab_idx: int) -> void:
	var ctrl: Node = Tabs.get_tab_control(tab_idx)
	if ctrl == null:
		return
	var current_title: String = Tabs.get_tab_title(tab_idx)
	var dialog := ConfirmationDialog.new()
	dialog.title = "Rename tab"
	dialog.min_size = Vector2i(360, 120)
	var line_edit := LineEdit.new()
	line_edit.text = current_title
	line_edit.placeholder_text = "Tab name"
	line_edit.select_all_on_focus = true
	line_edit.custom_minimum_size = Vector2(320, 0)
	dialog.add_child(line_edit)
	# Submitting via Enter accepts the dialog.
	line_edit.text_submitted.connect(func(_t: String) -> void: dialog.get_ok_button().emit_signal("pressed"))
	dialog.confirmed.connect(func() -> void:
		var new_title: String = line_edit.text.strip_edges()
		if new_title.is_empty() or new_title == current_title:
			return
		if ctrl is Editor:
			(ctrl as Editor).tab_title = new_title
		else:
			Tabs.set_tab_title(tab_idx, new_title)
	)
	dialog.canceled.connect(func() -> void: dialog.queue_free())
	dialog.confirmed.connect(func() -> void: dialog.queue_free())
	add_child(dialog)
	dialog.popup_centered()
	line_edit.grab_focus()

func _save_current_tab():
	if Tabs.get_tab_count() == 0: return

	var ctrl = Tabs.get_tab_control(Tabs.current_tab)
	if not ctrl is Editor: return   # non-Editor tabs (e.g. SideBySideDiff review) aren't saveable
	var editor: Editor = ctrl

	editor.save()

func _close_current_tab():
	if Tabs.get_tab_count() == 0: return

	Tabs.get_tab_bar().tab_close_pressed.emit(Tabs.current_tab)

func _shortcut_input(event: InputEvent):
	
	if event.is_action_pressed("save"):
		_save_current_tab()
		get_viewport().set_input_as_handled()
	
	elif event.is_action_pressed("close"):
		_close_current_tab()
		get_viewport().set_input_as_handled()

	
func _on_close_tab(tab: int, container: TabContainer):
	var control = container.get_tab_control(tab)
	if control is Editor:
		var editor: Editor = control
		if editor.is_paired_web_view():
			editor.queue_free()
			return
		if not (editor.is_content_saved() or editor.is_content_saved(false)): # if its not saved in file nor a note
			var should_close = await editor.prompt_close()
			if should_close:
				# Use call_deferred to avoid removing during input processing
				container.call_deferred("remove_child", control)
				SingletonObject.undo.store_deleted_tab_mid(tab,control,"middle")
		else:
			container.call_deferred("remove_child", control)
			SingletonObject.undo.store_deleted_tab_mid(tab,control,"middle")

	else:
		container.call_deferred("remove_child", control)
		SingletonObject.undo.store_deleted_tab_mid(tab,control,"middle")

	if Tabs.get_tab_count() < 1:
		buffer_control_editor.call_deferred("show")

func restore_deleted_tab(tab_name: String):
	if tab_name in SingletonObject.undo.deleted_tabs:
		var data = SingletonObject.undo.deleted_tabs[tab_name]
		var tab = data["tab"]
		var control = data["control"]
		data["timer"].stop()
		# Add the control back to the TabContainer
		self.Tabs.add_child(control)
		self.Tabs.current_tab = tab

		# Remove the data from the deleted_tabs dictionary
		SingletonObject.undo.deleted_tabs.erase(tab_name)

func _input(_event):
	if Tabs.get_tab_count() > 0:
		pass
	if Input.is_action_just_pressed("ui_undo"):
		var active := Tabs.get_current_tab_control() as Editor
		if active != null and active.is_paired_web_view():
			return
		if not SingletonObject.undo.deleted_tabs.is_empty():
			# Get the name of the last deleted tab
			var last_deleted_tab = SingletonObject.undo.deleted_tabs.keys().back()
			if last_deleted_tab and SingletonObject.undo.deleted_tabs[last_deleted_tab]["WhichWindow"] == "middle":
				restore_deleted_tab(last_deleted_tab)
			elif last_deleted_tab and SingletonObject.undo.deleted_tabs[last_deleted_tab]["WhichWindow"] == "right":
				SingletonObject.notes_container.restore_deleted_tab(last_deleted_tab)
		elif SingletonObject.Chats:
			# Chats no longer register with Undo.gd — a closed chat is soft-deleted
			# and lives in the Deleted group (DCR 01a017494904), so the undo path
			# for the left pane is now "restore the most recently deleted chat".
			SingletonObject.Chats.restore_last_deleted_chat()


func add_control(item: Node, name_: String) -> Node:
	var scrollable = ScrollContainer.new()
	scrollable.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scrollable.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scrollable.name = name_
	item.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	item.size_flags_vertical = Control.SIZE_EXPAND_FILL

	# scrollable.add_child(item)
	#item.name = name_
	self.Tabs.call_deferred("add_child")#add_child(item)
	self.Tabs.current_tab = self.Tabs.get_tab_count()-1
	enable_editor_action_buttons.emit(true)
	return item



func add(type: Editor.Type, file = null, name_ = null, associated_object = null,
		initial_setup: = true, tab_container: TabContainer = null) -> Editor:
	var tabs := tab_container if tab_container != null else Tabs
	#Add a scroll container to the tabs and put the item in there.

	# check if we're opening a file that's already open or for the same associated_object (except null)
	# if so just switch to that editor
	# NOTE: untyped loop var — the tab container can also hold non-Editor tabs
	# (e.g. SideBySideDiff review widgets); a typed `for editor: Editor` would
	# crash on the assignment before the `is Editor` guard could skip them.
	for child in tabs.get_children():
		if not child is Editor:
			continue
		var editor: Editor = child
		if (file and editor.file == file) or (associated_object != null and editor.associated_object == associated_object):
			if type == Editor.Type.GRAPHICS and editor.type == Editor.Type.IMAGE_VIEWER:
				return edit_viewed_image(editor)
			tabs.current_tab = tabs.get_tab_idx_from_control(editor)
			return editor
	
	var editor_node = Editor.create(type, file, name_, associated_object, initial_setup)
	adopt_editor(editor_node, tabs)
	tabs.current_tab = tabs.get_tab_count()-1
	if name_:
		var tab_name = editor_name_to_use(name_, tabs)
		tabs.set_tab_title(tabs.current_tab, tab_name)
		editor_node.tab_title = tab_name
	elif file:
		var tab_name: String
		if !is_named_being_used(file.get_file(), tabs):
			tab_name = editor_name_to_use(file.get_file(), tabs)
		else:
			var dir: String = file.get_base_dir().split("/")[file.get_base_dir().split("/").size() -1]
			tab_name = dir + "/" + file.get_file()

		tabs.set_tab_title(tabs.current_tab, tab_name)
		tabs.set_tab_tooltip(tabs.current_tab, file)
		editor_node.tab_title = tab_name
	else:
		match type:
			Editor.Type.TEXT:
				var tab_name = "tab " + str(tabs.get_tab_count() )
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name
				editor_node.code_edit.grab_focus()

			Editor.Type.GRAPHICS:
				var tab_name = "graphics " + str(tabs.get_tab_count() )
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

			Editor.Type.VIDEO_EDITOR:
				var tab_name = "video " + str(tabs.get_tab_count() )
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

			Editor.Type.ACTIVITY_LOG:
				var tab_name = "Activity Log"
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

			Editor.Type.WEBVIEW:
				var tab_name = "webview " + str(tabs.get_tab_count() )
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

			Editor.Type.PLUGIN_MANAGER:
				var tab_name = "Plugin Manager"
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

			Editor.Type.WORKER_STATUS:
				var tab_name = "Worker Status"
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

			Editor.Type.PLUGIN_SCENE:
				# add_plugin_scene_editor() is the preferred path; this fallback handles
				# PLUGIN_SCENE passed through the generic add() call.
				var tab_name: String = editor_node.panel_name if not editor_node.panel_name.is_empty() else ("plugin " + str(tabs.get_tab_count()))
				tabs.set_tab_title(tabs.current_tab, tab_name)
				editor_node.tab_title = tab_name

	return editor_node


func open_image(image: Image, title: String, associated_object: Object = null) -> Editor:
	var editor: Editor = add(Editor.Type.IMAGE_VIEWER, null, title, associated_object)
	if editor.type == Editor.Type.IMAGE_VIEWER:
		editor.image_viewer.set_image(image)
	return editor


func edit_viewed_image(viewer: Editor) -> Editor:
	if not is_instance_valid(viewer) or viewer.is_queued_for_deletion():
		return null
	if viewer.type != Editor.Type.IMAGE_VIEWER or not viewer.image_viewer.has_image():
		return null
	var tabs := viewer.get_parent() as TabContainer
	if tabs == null:
		return null
	var title: String = viewer.tab_title
	var index: int = tabs.get_tab_idx_from_control(viewer)
	var image: Image = viewer.image_viewer.image.duplicate() as Image
	var graphics: Editor = Editor.create(Editor.Type.GRAPHICS, viewer.file, title, null, false)
	if is_instance_valid(viewer.associated_object):
		graphics.associated_object = viewer.associated_object
	graphics.has_project_graphics = true
	adopt_editor(graphics, tabs)
	graphics.graphics_editor.canvas_size = image.get_size()
	graphics.graphics_editor.create_new_image_layer(title.get_basename(), image)

	tabs.remove_child(viewer)
	viewer.queue_free()
	tabs.move_child(graphics, index)
	tabs.set_tab_title(index, title)
	tabs.set_tab_tooltip(index, graphics.file)
	tabs.current_tab = index
	return graphics


## Open a picture in a native plugin panel without replaying the linked file as a document.
func open_plugin_editor_with_image(arguments: Dictionary, image: Image, title: String,
		viewer: Editor = null) -> Editor:
	if image == null or image.is_empty():
		SingletonObject.ErrorDisplay("Cannot open image", "There is no picture to open.")
		return null
	var replacing_viewer := viewer != null
	var previous := Tabs.get_current_tab_control()
	var create_args := arguments.duplicate()
	create_args["tab_title"] = title
	var result: Dictionary = await SingletonObject.create_plugin_editor_when_ready(create_args)
	var target := Tabs.get_current_tab_control() as Editor
	if not result.get("success", false) or target == null or target == previous \
			or target.is_queued_for_deletion() or target.plugin_id != str(arguments.get("plugin_id", "")).strip_edges():
		SingletonObject.ErrorDisplay("Cannot open image", "The plugin editor could not open.")
		return null
	if (replacing_viewer and (not is_instance_valid(viewer) or viewer.is_queued_for_deletion() \
			or viewer.type != Editor.Type.IMAGE_VIEWER or viewer.get_parent() != Tabs)) \
			or not PluginScenePanelHost.open_image(target.plugin_scene_root, image.duplicate() as Image, title):
		target.queue_free()
		SingletonObject.ErrorDisplay("Cannot open image", "The plugin editor could not accept the picture.")
		return null
	if replacing_viewer:
		var index := Tabs.get_tab_idx_from_control(viewer)
		target.file = viewer.file
		target.associated_object = viewer.associated_object if is_instance_valid(viewer.associated_object) else null
		Tabs.remove_child(viewer)
		viewer.queue_free()
		Tabs.move_child(target, mini(index, Tabs.get_tab_count() - 1))
	Tabs.current_tab = Tabs.get_tab_idx_from_control(target)
	Tabs.set_tab_tooltip(Tabs.current_tab, target.file)
	return target


## Convenience function to add a plugin Godot-scene editor.
## Sets plugin_id and panel_name on the Editor BEFORE instantiation so that
## Editor.create_plugin_scene() can pass them to PluginScenePanelHost.
## `file` is the associated file path (may be null for new untitled editors).
## THE one way an Editor joins the tab strip — add(), add_plugin_scene_editor()
## and project restore all come through here, so every tab gets the pane's
## listeners: the unsaved-marker render on content_changed and the ribbon's
## undo re-evaluation. A tab added straight to Tabs never showed the marker
## (bug 01a04bf44dc5). Idempotent on the connections, so a tab that leaves and
## returns (Undo restore) is not double-wired.
func adopt_editor(editor_node: Editor, tab_container: TabContainer = null) -> void:
	var tabs := tab_container if tab_container != null else Tabs
	var on_changed := _on_editor_content_changed.bind(editor_node)
	if not editor_node.activity_changed.is_connected(on_changed):
		editor_node.activity_changed.connect(on_changed)
	if not editor_node.content_changed.is_connected(on_changed):
		editor_node.content_changed.connect(on_changed)
	if not editor_node.undo_capability_changed.is_connected(_on_editor_undo_capability_changed):
		editor_node.undo_capability_changed.connect(_on_editor_undo_capability_changed)
	tabs.add_child(editor_node)
	if tabs == Tabs and tabs.get_tab_count() > 0:
		buffer_control_editor.hide()


func add_plugin_scene_editor(plugin_id: String, panel_name: String, file: Variant = null, name_: String = "", document_action: String = "", require_live_mount: bool = false) -> Editor:
	# Check if a plugin-scene editor for the same plugin/panel/file is already open.
	# Match by (type, plugin_id, panel_name, file) — not by file alone — so that
	# a sibling text editor on the same path (paired_dsl) doesn't shortcut us
	# into returning the wrong editor.
	if file != null:
		for child in Tabs.get_children():
			if not child is Editor:
				continue
			var editor: Editor = child
			if editor.type != Editor.Type.PLUGIN_SCENE:
				continue
			if editor.plugin_id != plugin_id or editor.panel_name != panel_name:
				continue
			if editor.file == file:
				Tabs.current_tab = Tabs.get_tab_idx_from_control(editor)
				return editor

	var title: String = name_ if not name_.is_empty() else panel_name
	if file != null:
		var fname: String = str(file).get_file()
		if not fname.is_empty():
			title = editor_name_to_use(fname)

	var editor_node: Editor = Editor.create_plugin_scene(plugin_id, panel_name, file, title, null, document_action)
	if require_live_mount and (editor_node.plugin_scene_root == null
			or not editor_node.plugin_scene_root.get_meta("_minerva_plugin_panel_load_ok", false)):
		editor_node.release_plugin_scene()
		editor_node.free()
		return null
	adopt_editor(editor_node)
	Tabs.current_tab = Tabs.get_tab_count() - 1
	if title:
		Tabs.set_tab_title(Tabs.current_tab, title)
		editor_node.tab_title = title
	if file != null:
		Tabs.set_tab_tooltip(Tabs.current_tab, str(file))
	return editor_node


func add_webview_editor(name_: String = "") -> Editor:
	return add(Editor.Type.WEBVIEW, null, name_, null, true)

## Button entry point: restored message views may render before the main UI exists.
static func request_html_preview(html: String, title: String, source: Object) -> Dictionary:
	var pane: EditorPane = SingletonObject.editor_pane
	var main_ui: Node = SingletonObject.main_ui
	if not is_instance_valid(pane) or not is_instance_valid(main_ui):
		SingletonObject.create_toast_notification("Editor pane not available")
		return {"success": false, "error": "Editor pane not available"}
	return pane.preview_html(html, title, source, SingletonObject.create_toast_notification,
		Callable(main_ui, "set_editor_pane_visible").bind(true))

## Reuse the preview for a source tab/block, or a named tool preview.
## UI dependencies are supplied by the caller; web document lifetime stays in set_html.
func preview_html(html: String, title: String, source: Object,
		notify: Callable, show_editor: Callable) -> Dictionary:
	if not ClassDB.class_exists("CefTexture"):
		var message: String = "embedded browser not available on this build"
		if notify.is_valid():
			notify.call(message)
		return {"success": false, "error": message}
	var preview_title: String = title.strip_edges() if not title.strip_edges().is_empty() else "HTML Preview"
	var preview: Editor = null
	for editor: Editor in get_open_editors():
		if editor.type != Editor.Type.WEBVIEW:
			continue
		var origin: Variant = editor.get_meta("html_preview_source", null)
		if source != null and origin is WeakRef and origin.get_ref() == source:
			preview = editor
			break
		if source == null and editor.get_meta("html_preview_title", "") == preview_title:
			preview = editor
			break
	if preview == null:
		preview = add_webview_editor(preview_title)
		if preview != null:
			if source != null:
				preview.set_meta("html_preview_source", weakref(source))
			else:
				preview.set_meta("html_preview_title", preview_title)
	if preview == null or preview.webview_editor == null:
		var message: String = "Could not open HTML preview"
		if notify.is_valid():
			notify.call(message)
		return {"success": false, "error": message}
	preview.webview_editor.set_html(html)
	Tabs.current_tab = Tabs.get_tab_idx_from_control(preview)
	if show_editor.is_valid():
		show_editor.call()
	return {"success": true, "editor_id": preview.webview_editor.editor_id}

func add_plugin_panel_editor(plugin_id: String, panel_name: String, panel_html: String,
		tab_title: String = "", broker: PluginWebviewBroker = null, source: Editor = null) -> Editor:
	var tabs: TabContainer = Tabs
	if source != null:
		tabs = source.get_parent() as TabContainer
		if tabs == null:
			return null
	var title := tab_title if not tab_title.is_empty() else panel_name
	var editor := add(Editor.Type.WEBVIEW, null, title, null, true, tabs)
	if editor and editor.webview_editor:
		var panel: CefWebViewEditor = editor.webview_editor
		panel.configure_plugin_panel(plugin_id, panel_name, broker)
		if source != null:
			editor.plugin_id = plugin_id
			editor.panel_name = panel_name
			var history := func(redo: bool) -> void:
				if redo:
					source.redo_action(false)
				else:
					source.undo_action(false)
			panel.bind_paired_source(source, source.get_document_buffer(), history)
			source.tree_exiting.connect(editor.queue_free, CONNECT_ONE_SHOT)
			tabs.move_child(editor, source.get_index() + 1)
			focus_editor(editor)
		panel.set_html(panel_html)
		editor.undo_capability_changed.emit()
	return editor

func add_plugin_manager_editor() -> Editor:
	return add(Editor.Type.PLUGIN_MANAGER, null, "Plugin Manager", null, true)


func get_open_editors() -> Array[Editor]:
	return editors_in_tab_container(Tabs)


static func editors_in_tab_container(tabs: TabContainer) -> Array[Editor]:
	var editors: Array[Editor] = []
	for child in tabs.get_children():
		if not child is Editor: continue
		editors.append(child)

	return editors


## Bring an already-open editor's tab to the front. The file handoff owner and
## review surfaces use this to focus an existing document without another tab.
func focus_editor(editor: Editor) -> bool:
	if editor == null:
		return false
	var tabs := editor.get_parent() as TabContainer
	if tabs == null:
		return false
	var idx := tabs.get_tab_idx_from_control(editor)
	if idx < 0:
		return false
	tabs.current_tab = idx
	return true


func is_named_being_used(proposed_name: String, tab_container: TabContainer = null) -> bool:
	var tabs := tab_container if tab_container != null else Tabs
	for i in range(tabs.get_tab_count()):
		if tabs.get_tab_title(i) == proposed_name:
			print("tab name baing used already")
			return true
	return false


func editor_name_to_use(proposed_name: String, tab_container: TabContainer = null) -> String:
	var candidate: String = proposed_name
	var suffix: int = 1
	while is_named_being_used(candidate, tab_container):
		candidate = "%s (%d)" % [proposed_name, suffix]
		suffix += 1
	return candidate


func unsaved_editors() -> Array[Editor]:
	var editors: Array[Editor] = []
	for child in self.Tabs.get_children():
		if not child is Editor: continue
		
		if not child.is_content_saved():
			editors.append(child)
	
	return editors


func _copy_children_to(from: Node, to: Node):
	for child in from.get_children():
		var dup = child.duplicate(DUPLICATE_USE_INSTANTIATION)
		
		if dup is TabContainer:
			if not dup.get_child_count(): dup.current_tab = -1
			dup.get_tab_bar().tab_close_display_policy = TabBar.CLOSE_BUTTON_SHOW_ALWAYS
			dup.get_tab_bar().tab_close_pressed.connect(_on_close_tab.bind(dup))
		
		to.call_deferred("add_child", dup)#.add_child(dup)

func toggle_horizontal_split() -> void:
	BottomControl.visible = !BottomControl.visible

	for c in RightControl.get_children(): RightControl.remove_child(c)
	_copy_children_to(LeftControl, RightControl)

	RightControl.visible = not RightControl.visible


func toggle_vertical_split() -> void:
	RightControl.visible = false

	for c in BottomControl.get_children(): BottomControl.remove_child(c)
	_copy_children_to(LeftControl, BottomControl)

	BottomControl.visible = not BottomControl.visible


func update_tabs_icon() -> void:
	var tab_count: = Tabs.get_tab_count()
	var counter:= 0
	counter_for_remove = counter
	while counter < tab_count:
		var editor = Tabs.get_tab_control(counter)
		if editor is Editor:   # skip non-Editor tabs (e.g. SideBySideDiff review widgets)
			_on_editor_content_changed(editor) # call the below implementation to update the icon

		# if not editor.is_content_saved():
		# 	Tabs.set_tab_icon(counter, _unsaved_changes_icon)
		# else:
		# 	Tabs.set_tab_icon(counter, null)
		
		counter += 1

func check_incomplete_snippet(editor: Editor, old_text: String, new_text: String):

	if editor.type != Editor.Type.TEXT:
		return

	var tab_idx = Tabs.get_tab_idx_from_control(editor)
	if tab_idx == -1: # Handle case where editor isn't in the tab container
		return

	# Nodes for visual feedback (make sure these exist in your scene)

	var smaller_and_incomplete_node = Tabs.get_child(tab_idx).find_child("TextIsSmalleAndIncoplete")
	var text_is_smaller_node = Tabs.get_child(tab_idx).find_child("TextIsSmaller")
	var text_is_incomplete_node = Tabs.get_child(tab_idx).find_child("TextIsIncoplete")

	var old_size := old_text.length()
	var new_size := new_text.length()

	var isSmaller: bool = new_size < old_size
	var isIncoplete: bool = false

	if !SingletonObject.Is_code_completed:
		isIncoplete = true

	# Mutually exclusive visibility logic:
	if isSmaller and isIncoplete:
		smaller_and_incomplete_node.visible = isIncoplete
		text_is_smaller_node.visible = false
		text_is_incomplete_node.visible = false
	else:
		smaller_and_incomplete_node.visible = false
		text_is_smaller_node.visible = isSmaller
		text_is_incomplete_node.visible = isIncoplete

	# Update the old_text meta for future comparisons
	editor.code_edit.set_meta("old_text", new_text)
	SingletonObject.Is_code_completed = true


func _on_editor_content_changed(editor: Editor):

	var state: = editor.get_saved_state()
	var icon: Texture2D
	var tooltip: String = ""

	var associated_object_name: String

	if editor.associated_object:
		associated_object_name = str(editor.associated_object)

	match state & (Editor.FILE_SAVED | Editor.ASSOCIATED_OBJECT_SAVED):
		Editor.FILE_SAVED:
			# the file is saved, check if we have an associated object that's not marked as saved
			if editor.associated_object:
				icon = _unsaved_changes_associated_icon
				tooltip = "File saved, \"%s\" unsaved" % associated_object_name
			# else we just have a file that's saved
			else:
				icon = null
				tooltip = "File saved"

		Editor.ASSOCIATED_OBJECT_SAVED:
			# the associated_object is saved, but not the file

			if editor.file:
				tooltip = "File unsaved, \"%s\" saved" % associated_object_name
				icon = _unsaved_changes_file_icon
			# else we just have an associated object that's saved
			else:
				tooltip = "No File, Note saved"
				icon = null

		# both are saved
		Editor.FILE_SAVED | Editor.ASSOCIATED_OBJECT_SAVED:
			icon = null
			tooltip = "File and \"%s\" saved" % associated_object_name

		_: # nothing is saved in this case
			icon = _unsaved_changes_icon
			if editor.file and editor.associated_object:
				tooltip = "File and \"%s\" unsaved" % associated_object_name
				icon = _unsaved_changes_icon
			else:
				if editor.file:
					tooltip = "File unsaved"
					icon = _unsaved_changes_file_icon
				elif editor.associated_object:
					tooltip = "\"%s\" unsaved" % associated_object_name
					icon = _unsaved_changes_associated_icon
				else:
					tooltip = "Content unsaved"
					icon = _unsaved_changes_icon

	if not editor.activity_status.is_empty():
		tooltip += "\n" + editor.activity_status
		# Saved-state icons keep priority; activity remains available in the tooltip.
		if icon == null:
			if _activity_icon == null:
				var pixels := Image.create(12, 12, false, Image.FORMAT_RGBA8)
				pixels.fill(Color("46b77e"))
				_activity_icon = ImageTexture.create_from_image(pixels)
			icon = _activity_icon

	var tabs := editor.get_parent() as TabContainer
	if tabs == null:
		return
	var tab_idx := tabs.get_tab_idx_from_control(editor)
	if tab_idx >= 0 and tab_idx < tabs.get_tab_count():
		tabs.set_tab_icon(tab_idx, icon)
		tabs.set_tab_tooltip(tab_idx, tooltip)

#region  Enable Editor Buttons
signal enable_editor_action_buttons(enable)


## A plugin tab's panel was swapped (reload): re-run the current tab's button
## evaluation so the ribbon re-reads its undo capability.
func _on_editor_undo_capability_changed() -> void:
	if Tabs == null:
		return
	_on_tab_container_tab_changed(Tabs.current_tab)

func _on_tab_container_tab_selected(_tab: int) -> void:
	var current_control = Tabs.get_current_tab_control()
	if not current_control:
		return
	
	
	if current_control is Editor and current_control.type == Editor.Type.TEXT:
		enable_editor_action_buttons.emit(true)
		current_control.code_edit.grab_focus()
	else: 
		enable_editor_action_buttons.emit(false)


func _on_tab_container_child_exiting_tree(_node: Node) -> void:
	var current_tab = Tabs.get_current_tab_control()
	if current_tab == null:
		return
	if Tabs.get_tab_count() < 1:
		enable_editor_action_buttons.emit(false)
		return
	if current_tab.get_class() == "ScrollContainer":
		enable_editor_action_buttons.emit(true)
		return
	# Guard for non-Editor tab controls (e.g. SideBySideDiff review panes) — they
	# have no `type` property. Treat them as a non-text tab (action buttons off).
	elif current_tab is Editor and current_tab.type == Editor.Type.TEXT:
		enable_editor_action_buttons.emit(true)
	else:
		enable_editor_action_buttons.emit(false)


func _on_tab_container_tree_exited() -> void:
	enable_editor_action_buttons.emit(false)


func _on_tab_container_tab_changed(_tab: int) -> void:
	var current_tab = Tabs.get_current_tab_control()
	if Tabs == null or current_tab == null:
		return
	if Tabs.get_tab_count() < 1:
		enable_editor_action_buttons.emit(false)
	if current_tab.get_class() == "ScrollContainer":
		enable_editor_action_buttons.emit(true)
		return
	# Guard for non-Editor tab controls (e.g. SideBySideDiff review panes) — they
	# have no `type` property. Treat them as a non-text tab (action buttons off).
	elif current_tab is Editor and current_tab.type == Editor.Type.TEXT:
		enable_editor_action_buttons.emit(true)
	else:
		enable_editor_action_buttons.emit(false)

#endregion  Enable Editor Buttons
###
### End Reference Information ###


var _last_state

func _on_toggle_all_button_toggled(toggled_on: bool) -> void:
	for editor in get_open_editors():
		editor.toggle(toggled_on)
	
	if toggled_on:
		_toggle_all_button.text = "Disable All"
	else:
		_toggle_all_button.text = "Enable All"


func _close_error():
	pass
	#var tab_idx = Tabs.get_tab_idx_from_control(Tabs.get_tab_control(counter_for_remove))


func update_current_text_tab(new_title: String, new_text: String) -> void:
	# Get the currently active tab. Untyped: a non-Editor tab control (e.g. a
	# SideBySideDiff review pane) must not crash the typed assignment here.
	var active_tab_editor_node = Tabs.get_current_tab_control()
	var code_edit_node: CodeEdit
	
	# If no active tab exists, create a new text editor tab
	if Tabs.get_tab_count() < 1:
		active_tab_editor_node = add(Editor.Type.TEXT, null, editor_name_to_use(new_title), null)
		print("No active tab, created a new one.")
	# Ensure the active tab is a text editor
	elif active_tab_editor_node is Editor and active_tab_editor_node.type == Editor.Type.TEXT:
		# Update the tab title if no file is associated
		if !active_tab_editor_node.file:
			Tabs.set_tab_title(Tabs.get_current_tab(), editor_name_to_use(new_title))
	# If the active tab is not a text editor, create a new text editor tab
	elif active_tab_editor_node is Editor and (active_tab_editor_node.type == Editor.Type.IMAGE_VIEWER
			or (active_tab_editor_node.type == Editor.Type.GRAPHICS and SingletonObject.experimental_enabled)):
		active_tab_editor_node = add(Editor.Type.TEXT, null, editor_name_to_use(new_title), null)
		print("Active tab is not a text editor")
		if !SingletonObject.experimental_enabled:
			printerr("Graphics editor is not enabled")
	# Get the CodeEdit node
	code_edit_node = active_tab_editor_node.code_edit
	if code_edit_node:
			# Set the new text
			code_edit_node.text = new_text

	update_tabs_icon()


# ── Activity Log Routing ──────────────────────────────────────────────

func _on_mcp_tool_executed(tool_name: String, arguments: Dictionary, result: Dictionary, agent_id: String) -> void:
	## Route MCP tool call to the agent's Activity Log text editor tab.

	var editor: Editor = _get_or_create_activity_log(agent_id)
	if not editor or not editor.code_edit:
		return

	# Format full trace entry
	var time_dict := Time.get_time_dict_from_system()
	var timestamp := "%02d:%02d:%02d" % [time_dict.hour, time_dict.minute, time_dict.second]
	var short_name: String = tool_name.replace("minerva_", "")

	var lines: PackedStringArray = []
	lines.append("── %s  %s ──" % [timestamp, short_name])

	# All arguments
	for key in arguments:
		var val: String = str(arguments[key])
		# Multi-line values get indented
		if "\n" in val:
			lines.append("  %s:" % key)
			for vline in val.split("\n"):
				lines.append("    %s" % vline)
		elif val.length() > 120:
			lines.append("  %s: %s..." % [key, val.substr(0, 117)])
		else:
			lines.append("  %s: %s" % [key, val])

	# All result fields
	var success = result.get("success", null)
	if success != null:
		lines.append("  → %s" % ("success" if success else "FAILED"))
	for key in result:
		if key == "success":
			continue
		var val: String = str(result[key])
		if "\n" in val:
			lines.append("  %s:" % key)
			for vline in val.split("\n"):
				lines.append("    %s" % vline)
		elif val.length() > 120:
			lines.append("  %s: %s..." % [key, val.substr(0, 117)])
		else:
			lines.append("  %s: %s" % [key, val])

	lines.append("")  # blank line between entries

	var entry := "\n".join(lines)

	# Append to the text editor
	var ce: CodeEdit = editor.code_edit
	if ce.text.is_empty():
		ce.text = entry
	else:
		ce.text += "\n" + entry

	# Auto-scroll to bottom
	ce.set_caret_line(ce.get_line_count() - 1)


func _get_or_create_activity_log(agent_id: String) -> Editor:
	var key: String = agent_id if not agent_id.is_empty() else "__mcp_default__"

	if _activity_log_editors.has(key):
		# UNTYPED fetch on purpose (docket 019fe35953b9): assigning a freed
		# object into a typed `Editor` var raises "Trying to assign invalid
		# previously freed instance" AT THE ASSIGNMENT — before the validity
		# guard below can run. The guard was always here; the type annotation
		# defeated it.
		var existing: Variant = _activity_log_editors[key]
		if is_instance_valid(existing):
			return existing as Editor
		_activity_log_editors.erase(key)

	var display_name: String = "Activity: %s" % agent_id if not agent_id.is_empty() else "Activity: MCP"
	# Activity log is a background trace surface; creating it must not steal
	# focus from whatever tab the user is on. add() always foregrounds the new
	# tab, so we capture-and-restore.
	var prior_tab: int = Tabs.current_tab
	var editor: Editor = add(Editor.Type.TEXT, null, display_name)
	if prior_tab >= 0 and prior_tab < Tabs.get_tab_count() - 1:
		Tabs.current_tab = prior_tab

	_activity_log_editors[key] = editor
	return editor

extends SceneTree

const TEXT_TITLE := "Release notes"
const PLUGIN_TITLE := "Project panel"
const LOG_TITLE := "Blocked session log"
const PLUGIN_ID := "projectsafetyfixture"
const TOOL_EDIT := "Changed through the document tool"
const PANEL_EDIT := "Edited by the assistant"
const CHAT_SIZE := Vector2i(2048, 2048)
const PAIRED_FIXTURE := "res://test/fixtures/paired_document_roundtrip/"
const PANEL_SCRIPT := """extends Label

@warning_ignore("unused_signal")
signal request(channel: String, payload: Dictionary)

func _on_panel_load_request(document: Dictionary) -> void:
	text = document.get("source", "")

func _on_panel_save_request() -> Dictionary:
	return {"source": text}

func on_left_chat(event: Dictionary) -> void:
	set_meta("left_chat_event", event)
"""
const PANEL_SCENE := """[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="panel.gd" id="1"]

[node name="ProjectSafetyPanel" type="Label"]
script = ExtResource("1")
"""
var _singleton: Node
var _menu: Node
var _pane: Node
var _editor_script: GDScript
var _passed := 0
var _failed := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var profile := OS.get_environment("MINERVA_TEST_PROFILE_ROOT").simplify_path()
	if not _check(profile.is_absolute_path() and OS.get_user_data_dir().simplify_path().begins_with(profile + "/"),
			"isolated test profile"):
		quit(1)
		return
	await process_frame
	_singleton = root.get_node("SingletonObject")
	# The standalone runner initializes the autoload before the main scene exists.
	var main: Node = load("res://Scenes/MainScene.tscn").instantiate()
	_pane = main.get_node("%EditorPane")
	_singleton.editor_pane = _pane
	_singleton.editor_container = _pane.get_parent()
	_singleton.preferences_popup = main.get_node("PreferencesPopup")
	_singleton.main_ui = main.get_node("VBoxRoot/VSplitContainer/MainUI")
	_singleton.main_scene = main
	root.add_child(main)
	current_scene = main
	await process_frame
	_menu = current_scene.find_child("ProjectManagement", true, false)
	_editor_script = load("res://Scripts/UI/Controls/Editor.gd")

	await _save_and_reopen(profile.path_join("project.minproj"))
	await _switch_left_pane_views()
	await _keep_saved_chats_during_restore(profile.path_join("chat-restore.minproj"))
	await _menu._new_project()
	await _reopen_paired_project(profile.path_join("paired.minproj"))
	await _menu._new_project()
	await _refused_log_save(profile.path_join("log-project.minproj"))
	print("=== Results: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed else 0)


func _save_and_reopen(path: String) -> void:
	var linked := ProjectSettings.globalize_path("user://release-notes.txt")
	if not _check(_write(linked, "Initial linked content") and _register_panel(), "create text and panel fixtures"):
		return
	var editor: Control = _editor_script.create(_editor_script.Type.TEXT, linked, TEXT_TITLE, null, false)
	_pane.adopt_editor(editor)
	editor.tab_title = TEXT_TITLE
	var panel: Control = _editor_script.create_plugin_scene(PLUGIN_ID, "notes", null, PLUGIN_TITLE)
	_pane.adopt_editor(panel)
	panel.tab_title = PLUGIN_TITLE

	# Write the fixture without showing the picture. Opening it exercises the normal chat renderer.
	var history = load("res://Scripts/Models/ChatHistory.gd").new(_singleton.API_MODEL_PROVIDER_SCRIPTS[0].new())
	history.HistoryName = "Project pictures"
	var item_script: GDScript = load("res://Scripts/Models/ChatHistoryItem.gd")
	var item = item_script.new(item_script.PartType.TEXT, item_script.ChatRole.MODEL, "Picture fixture", true)
	var picture := Image.create(CHAT_SIZE.x, CHAT_SIZE.y, false, Image.FORMAT_RGB8)
	picture.fill(Color.CORNFLOWER_BLUE)
	item.Images.assign([picture])
	history.HistoryItemList.assign([item])
	_singleton.ChatList.append(history)
	if not _check(await _menu.save_project_as(path), "save fixture project"):
		return
	var notices: Array[Dictionary] = []
	var collect_notice := func(payload: Dictionary) -> void: notices.append(payload)
	_singleton.Chats.chat_directory_changed.connect(collect_notice)
	var context_target = _singleton.plugin_capability_broker.chat_target
	var prior_epoch: int = _singleton.chat_directory_epoch
	var old_context := {"view_id": "fixture", "text": "Previous project", "directory_epoch": prior_epoch}
	context_target.handle(PLUGIN_ID, "host.chat.view_context", old_context)
	var previous_visible: bool = context_target.view_context(PLUGIN_ID, "fixture") == "Previous project"
	var opened := await _open(path)
	_singleton.Chats.chat_directory_changed.disconnect(collect_notice)
	var delayed: Dictionary = context_target.handle(PLUGIN_ID, "host.chat.view_context", old_context)
	_check(previous_visible and notices == [{"change": "reset", "directory_epoch": prior_epoch + 1}]
		and not delayed.get("success", true) and context_target.view_context(PLUGIN_ID, "fixture").is_empty(),
		"project open sends one directory reset and clears old project context")
	if not opened:
		return

	editor = _editor_named(TEXT_TITLE)
	panel = _editor_named(PLUGIN_TITLE)
	if not _check(editor != null and panel != null and _pane.get_open_editors().size() == 2, "open both named tabs"):
		return
	var displayed = _displayed_picture()
	_check(displayed != null and displayed.is_visible_in_tree(), "chat picture is displayed")
	_check(displayed != null and displayed.image.get_size() == CHAT_SIZE, "display preserves the original picture")
	_check(_pane.Tabs.get_tab_icon(_pane.Tabs.get_tab_idx_from_control(panel)) == null, "panel starts clean")

	var server: RefCounted = _singleton.mcp_manager.minerva_server
	await server.call_tool("minerva_doc_write", {"editor_name": PLUGIN_TITLE, "text": PANEL_EDIT})
	_check(panel.plugin_scene_root is Label and panel.plugin_scene_root.text == PANEL_EDIT,
		"assistant edit appears in the panel")
	_check(_pane.Tabs.get_tab_icon(_pane.Tabs.get_tab_idx_from_control(panel)) != null, "panel edit marks the tab unsaved")

	editor.code_edit.text = "Unsaved linked text"
	_pane.Tabs.get_tab_bar().tab_close_pressed.emit(_pane.Tabs.get_tab_idx_from_control(editor))
	var close_dialog: ConfirmationDialog = editor.get_node("CloseDialog")
	if close_dialog.visible:
		close_dialog.custom_action.emit("close")
	await process_frame
	await process_frame
	var deleted: Dictionary = _singleton.undo.deleted_tabs
	if not _check(editor.get_parent() == null and not deleted.is_empty(), "close the first text tab"):
		return
	var reopen := InputEventAction.new()
	reopen.action = &"reopen_closed_tab"
	reopen.pressed = true
	Input.parse_input_event(reopen)
	await process_frame
	var restored_index: int = _pane.Tabs.get_tab_idx_from_control(editor)
	_check(restored_index >= 0 and _pane.Tabs.get_tab_title(restored_index) == TEXT_TITLE
		and _pane.Tabs.current_tab == restored_index, "reopen the text tab under its name and select it")
	_check(editor.code_edit.text == "Unsaved linked text", "reopened text keeps the unsaved edit")
	await server.call_tool("minerva_doc_write", {"editor_name": TEXT_TITLE, "text": TOOL_EDIT})
	_check(editor.code_edit.text == TOOL_EDIT, "tool write by the reopened name reaches the text control")

	if not _check(await _menu.save_project(), "save the edited project") or not await _open(path):
		return
	panel = _editor_named(PLUGIN_TITLE)
	_check(_editor_named(TEXT_TITLE) != null and panel != null, "both names survive saving and reopening")
	_check(panel != null and panel.plugin_scene_root is Label and panel.plugin_scene_root.text == PANEL_EDIT,
		"panel change survives saving and reopening")
	displayed = _displayed_picture()
	_check(displayed != null and displayed.image.get_size() == CHAT_SIZE, "reopened chat picture retains its original dimensions")


func _switch_left_pane_views() -> void:
	var server: RefCounted = _singleton.mcp_manager.minerva_server
	var view_menu: PopupMenu = current_scene.get_node("VBoxRoot/HBoxContainer/menuMain/View")
	var chats_menu: PopupMenu = view_menu.get_node("ChatsSubmenu")
	var views := ["autocoder", PLUGIN_ID + "/fixture", "hidden", "chat"]
	for view_id: String in views:
		view_menu.about_to_popup.emit()
		var index := -1
		for item in chats_menu.item_count:
			if chats_menu.get_item_metadata(item) == view_id:
				index = item
				break
		if not _check(index >= 0, "View > Chats offers " + view_id):
			return
		chats_menu.id_pressed.emit(chats_menu.get_item_id(index))
		var active: Dictionary = await server.call_tool("minerva_left_pane_view", {})
		_check(active.get("view") == view_id, "View > Chats switches to " + view_id)

	for view_id: String in views:
		var result: Dictionary = await server.call_tool("minerva_left_pane_view", {"view": view_id})
		var active: Dictionary = await server.call_tool("minerva_left_pane_view", {})
		_check(result.get("success") == true and active.get("view") == view_id, "tool switches to " + view_id)

	var chats = _singleton.Chats
	var chat_view = _singleton.chat
	var header: Control = chat_view.get_node("%VBoxContainer2")
	var mic: Control = chat_view.get_node("%btnMicrophone")
	var send: Control = chat_view.get_node("%btnChat")
	var send_modes: Control = chat_view.get_node("%SendMessageButton")
	var stop: Control = chat_view.get_node("%AudioStop1")
	var model: Control = chat_view.get_node("%ProviderOptionButton")
	var input: Control = chat_view.get_node("%txtMainUserInput")
	var inspector: Control = chat_view.get_node("%ChatControls/btnInspect")
	var divider: VSplitContainer = chat_view.get_node("%VSplitContainer")
	var normal_offset := divider.split_offset
	var ordinary = chats.current_chat()
	var normal_header: bool = header.visible
	var normal_inspector: bool = inspector.visible
	await server.call_tool("minerva_left_pane_view", {"view": PLUGIN_ID + "/fixture"})
	await process_frame
	await process_frame
	await process_frame
	var linked = chats.current_chat()
	var mounted: Control = chat_view._left_mounts.get(PLUGIN_ID + "/fixture")
	_check(mounted != null and mounted.is_visible_in_tree() and not header.is_visible_in_tree()
		and not chats.is_visible_in_tree() and inspector.is_visible_in_tree()
		and mic.is_visible_in_tree() and send.is_visible_in_tree() and stop.is_visible_in_tree()
		and model.is_visible_in_tree() and input.is_visible_in_tree()
		and chat_view.get_node("%ChatControls/btnChatSettings").is_visible_in_tree()
		and chat_view.get_node("%ChatControls/btnClear").is_visible_in_tree(),
		"left view keeps its panel and the shared composer controls")
	divider.split_offset = 80
	send.call("_on_mouse_entered")
	_check(not send_modes.visible, "hover cannot reopen send modes in the left view")
	if mounted != null:
		chat_view.left_view_turn_started(linked, "Linked question")
		chat_view.left_view_turn_started(ordinary, "Ordinary question")
		var event: Dictionary = mounted.get_meta("left_chat_event", {})
		_check(event.get("kind") == "started" and event.get("question") == "Linked question",
			"left panel hears only its own chat")
		var item_script: GDScript = load("res://Scripts/Models/ChatHistoryItem.gd")
		var item = item_script.new(item_script.PartType.TEXT, item_script.ChatRole.MODEL,
			"A whole linked answer. ".repeat(200), true)
		var turn_token: int = chats._begin_chat_turn(linked)
		chats._note_turn_reply(linked, turn_token, item)
		linked.termination_message = "An earlier turn's error"
		chats._release_chat_turn(linked, turn_token)
		event = mounted.get_meta("left_chat_event", {})
		_check(event.get("answer") == item.Message and event.get("turn_token") == turn_token
			and event.get("error") == "", "the panel gets the whole reply and its own result")
		var next_token: int = chats._begin_chat_turn(linked)
		chats._terminate_turn(linked, turn_token, "cancelled", "A stopped turn settled late")
		var late: Dictionary = chat_view.left_view_speech(PLUGIN_ID, "left:" + PLUGIN_ID + "/fixture",
			{"op": "speak", "turn_token": turn_token})
		var next_report: Object = chats._turn_report(linked, next_token)
		_check(late.get("error_code") == "stale_turn" and not chat_view.is_left_view_speaking()
			and linked.termination_reason == "cancelled" and linked.termination_message == "A stopped turn settled late"
			and next_report != null and next_report.get("termination") == "" and next_report.get("error") == "",
			"a stale turn cannot speak or change the next report, and its cancellation is recorded in chat history")
		chats._silence_turn(linked, next_token)
		chats._release_chat_turn(linked, next_token)
	await server.call_tool("minerva_left_pane_view", {"view": "chat"})
	await process_frame
	await process_frame
	await process_frame
	_check(chats.is_visible_in_tree() and header.visible == normal_header and inspector.visible == normal_inspector
		and divider.split_offset == normal_offset, "ordinary Chat restores its toolbar, tabs and divider")
	await server.call_tool("minerva_left_pane_view", {"view": PLUGIN_ID + "/fixture"})
	await process_frame
	await process_frame
	_check(divider.split_offset == 80, "the left view remembers its own divider")
	await server.call_tool("minerva_left_pane_view", {"view": "chat"})
	await process_frame
	await process_frame

	chats.set_user_input_text("Unsent draft")
	var refused: Dictionary = await server.call_tool("minerva_left_pane_view", {"view": "hidden"})
	_check(str(refused.get("error", "")).contains("unsent text") and _singleton.chat.get_left_view() == "chat"
		and chats.get_user_input_text() == "Unsent draft", "tool preserves the view and draft when text is unsent")
	chats.set_user_input_text("")
	var recorder: AudioEffectRecord = _singleton.AtT.effect
	recorder.set_recording_active(true)
	refused = await server.call_tool("minerva_left_pane_view", {"view": "autocoder"})
	var still_recording := recorder.is_recording_active()
	recorder.set_recording_active(false)
	_check(str(refused.get("error", "")).contains("Dictation") and still_recording
		and _singleton.chat.get_left_view() == "chat", "tool preserves the view and microphone while recording")


func _keep_saved_chats_during_restore(path: String) -> void:
	var existing: Array[Dictionary] = []
	for title in ["Saved first", "Saved second"]:
		var history = load("res://Scripts/Models/ChatHistory.gd").new(_singleton.API_MODEL_PROVIDER_SCRIPTS[0].new())
		history.HistoryName = title
		existing.append(history.Serialize())
	var project := {"ChatList": existing, "active_chatindex": 1, "Editors": [
		{"type": _editor_script.Type.TEXT, "name": "First text", "content": "first"},
		{"type": _editor_script.Type.TEXT, "name": "Second text", "content": "second"},
	]}
	await _menu._new_project()
	if not _check(_write(path, JSON.stringify(project)), "write a project with saved chats and editors"):
		return
	var attempt := {"during_restore": false, "ui_refused": false, "tool_result": {}}
	_attempt_chats_during_restore.call_deferred(attempt)
	if not await _open(path):
		return
	var expected := ["Saved first", "Saved second"]
	var actual: Array = _singleton.ChatList.map(func(chat) -> String: return chat.HistoryName)
	var selected: int = _singleton.Chats.current_tab
	var saved_ok: bool = await _menu.save_project()
	var saved: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(path))
	var saved_names: Array = saved.get("ChatList", []).map(func(chat: Dictionary) -> String:
		return chat.get("HistoryName", ""))
	_singleton.Chats._on_new_chat()
	var after: Array = _singleton.ChatList.map(func(chat) -> String: return chat.HistoryName)
	_check(attempt.during_restore and attempt.ui_refused
		and attempt.tool_result.get("error") == "Wait for the project to finish opening."
		and actual == expected and selected == 1 and saved_ok and saved_names == expected
		and after == expected + ["Chat"], "New Chat and the tool wait for the restore and preserve saved chats")


func _attempt_chats_during_restore(attempt: Dictionary) -> void:
	# The opener resumes first and reaches the editor's own process_frame wait.
	await process_frame
	attempt.during_restore = _singleton.project_opening and _pane.get_open_editors().is_empty()
	var count: int = _singleton.ChatList.size()
	var panel_child := Node.new()
	_singleton.Chats.add_child(panel_child)
	panel_child.queue_free()
	_singleton.Chats._on_new_chat()
	attempt.ui_refused = _singleton.ChatList.size() == count
	attempt.tool_result = await _singleton.mcp_manager.minerva_server.call_tool("minerva_create_chat", {"name": "Tool chat"})


func _reopen_paired_project(path: String) -> void:
	var definition = load("res://Scripts/Services/Plugins/PluginDefinition.gd").from_manifest(PAIRED_FIXTURE + "manifest.json")
	var manager: Node = _singleton.plugin_manager
	if not _check(definition != null and manager.get_db().restore(definition), "install the paired web fixture"):
		return
	var panel_name: String = definition.ui_panels[0].name
	var linked := ProjectSettings.globalize_path("user://linked-project.webpairtest")
	var disk := "Saved scene outline"
	var draft := "Unsaved scene outline"
	var newest := "Newest scene outline"
	var title := "Scene outline"
	if not _check(_write(linked, disk), "write the paired document's disk baseline"):
		return
	var source: Control = _pane.add(_editor_script.Type.TEXT, linked, title)
	var buffer: RefCounted = source.get_document_buffer()
	var broker: RefCounted = _singleton.plugin_webview_broker
	var html: String = broker.read_manifest_html_panel(definition, panel_name)
	var renderer: Control = _pane.add_plugin_panel_editor(definition.id, panel_name, html,
		"Outline preview", broker, source, true)
	if not _check(renderer != null and renderer.paired_web_source() == source and buffer != null
			and renderer.get_document_buffer() == buffer, "mount the fixture through the bound-pair route"):
		return
	buffer.apply_edit(draft)
	if not _check(await _menu.save_project_as(path), "save the project with the unsaved paired document"):
		return
	var saved: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(path))
	_check(definition.state == definition.State.INSTALLED and not definition.autostart
		and manager.get_connection(definition.id) == null, "the paired plugin is idle before reopening")
	if not await _open(path):
		return

	var link := {"plugin_id": definition.id, "panel_name": panel_name, "file_kind": ".webpairtest"}
	var entries: Array = saved.get("Editors", [])
	_check(entries.size() == 1 and entries[0].get("paired_web_panel") == link,
		"one saved document entry carries the paired web panel link")
	_check(manager.get_plugin_status(definition.id).get("ready", false)
		and manager.get_connection(definition.id) != null, "reopening starts the real paired plugin backend")
	source = _editor_named(title)
	if not _check(source != null, "the linked source tab returns under its name"):
		return
	buffer = source.get_document_buffer()
	_check(buffer != null and buffer.text == draft and buffer.dirty and source.code_edit.text == draft
		and not source.is_content_saved() and source.document_saved_text() == disk
		and FileAccess.get_file_as_string(linked) == disk, "reopening restores the draft without changing its saved baseline")

	var tabs: Array = _pane.get_open_editors()
	var placeholder: Control = tabs[1] if tabs.size() == 2 else null
	var has_retry := false
	var names_browser := false
	if placeholder != null:
		for button: Button in placeholder.find_children("*", "Button", true, false):
			has_retry = has_retry or button.text == "Retry"
		for label: RichTextLabel in placeholder.find_children("*", "RichTextLabel", true, false):
			names_browser = names_browser or label.text.contains("embedded browser")
	_check(has_retry and names_browser, "the restored panel's place explains browser unavailability and offers Retry")

	if buffer != null:
		buffer.apply_edit(newest)
	if not _check(await _menu.save_project(), "save the edited project while the browser is unavailable"):
		return
	var resaved: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(path))
	var revised: Array = resaved.get("Editors", [])
	_check(revised.size() == 1 and revised[0].get("paired_web_panel") == link
		and revised[0].get("file") == linked and revised[0].get("text_draft_base") == disk.sha256_text()
		and revised[0].get("content") == newest and FileAccess.get_file_as_string(linked) == disk,
		"the next save keeps the newest text and the one panel link")
	manager.stop_plugin(definition.id)


func _refused_log_save(path: String) -> void:
	var text: Control = _editor_script.create(_editor_script.Type.TEXT, "", "Other project work", null, false)
	var blocked_path := path.get_base_dir().path_join("blocked.log")
	var logs: Control = _editor_script.create(_editor_script.Type.LOGS, "", LOG_TITLE, null, false)
	_pane.adopt_editor(text)
	_pane.adopt_editor(logs)
	logs.tab_title = LOG_TITLE
	logs.file = blocked_path
	logs.logs_viewer.mark_saved_snapshot()
	if not _check(DirAccess.make_dir_absolute(blocked_path) == OK and await _menu.save_project_as(path), "prepare a log whose destination is a directory"):
		return

	logs.logs_viewer.add_action_entry("action", {"action_id": "pending-entry", "action_type": "fixture", "status": "completed"})
	var entry: String = logs.logs_viewer.export_text()
	text.code_edit.text = "Other project change saved despite the refused log write"
	_menu.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	var dialog: ConfirmationDialog = _menu.get_node("%ExitConfirmationDialog")
	var tabs: ItemList = dialog.get_node("v/ItemList")
	var selected := -1
	for index in tabs.item_count:
		if tabs.get_item_metadata(index) == logs:
			selected = index
	if not _check(dialog.visible and selected >= 0 and entry.contains("pending-entry"), "quit lists the log with its new entry"):
		return
	tabs.deselect_all()
	tabs.select(selected)
	dialog.confirmed.emit()
	for frame in range(90):
		if bool(_menu.get("_quitting")) or not bool(_menu.get("_saving_before_quit")):
			break
		await process_frame
	var stayed_open := not bool(_menu.get("_quitting"))
	_check(stayed_open and not bool(_menu.get("_saving_before_quit")), "quit with a failed log save leaves Minerva open")
	var toast_script: GDScript = load("res://Scenes/toast/toast_notification.gd")
	var named := false
	for child in current_scene.get_children():
		if child.get_script() == toast_script and str(child.content).contains(LOG_TITLE):
			named = true
	_check(named, "failed save names the log tab")
	_check(logs.is_inside_tree() and not logs.is_queued_for_deletion()
		and not logs.logs_viewer.is_saved() and logs.logs_viewer.export_text() == entry,
		"log entry stays open and unsaved")
	var project: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	var editors: Array = project.get("Editors", []) if project is Dictionary else []
	var expected: String = text.code_edit.text
	_check(editors.any(func(tab: Dictionary) -> bool: return tab.get("content") == expected),
		"the other edit reached the saved project")
	# Override the baseline's pending quit(0) before it gets another frame.


func _register_panel() -> bool:
	var directory := ProjectSettings.globalize_path("user://project-safety-panel")
	if DirAccess.make_dir_recursive_absolute(directory) != OK:
		return false
	if not _write(directory.path_join("panel.gd"), PANEL_SCRIPT) or not _write(directory.path_join("panel.tscn"), PANEL_SCENE):
		return false
	var definition = load("res://Scripts/Services/Plugins/PluginDefinition.gd").from_dict({
		"id": PLUGIN_ID, "name": "Project Safety Fixture", "version": "1.0.0", "host_api_version": "2",
		"backend": {"transport": "stdio", "entrypoint": "python3",
			"args": [ProjectSettings.globalize_path("res://test/fixtures/paired_document_roundtrip/backend.py")]},
		"ui": {"panels": [{"name": "notes", "kind": "godot_scene", "entry_scene": "panel.tscn", "scripts": ["panel.gd"],
			"left_view": {"id": "fixture", "label": "Fixture chat"}}]},
		"data_directory": directory, "autostart": false
	})
	return definition != null and _singleton.plugin_manager.get_db().restore(definition)


func _open(path: String) -> bool:
	var status: int = await _menu.open_project_given_path(path)
	await process_frame
	return _check(status == OK, "open the saved project")


func _editor_named(title: String) -> Control:
	for editor: Control in _pane.get_open_editors():
		if _pane.Tabs.get_tab_title(_pane.Tabs.get_tab_idx_from_control(editor)) == title:
			return editor
	return null


func _displayed_picture() -> Node:
	if _singleton.ChatList.size() != 1 or _singleton.ChatList[0].HistoryItemList.size() != 1:
		return null
	var item = _singleton.ChatList[0].HistoryItemList[0]
	if item.Images.size() != 1:
		return null
	return item.Images[0].get_meta("rendered_node", null)


func _write(path: String, content: String) -> bool:
	var file := FileAccess.open(path, FileAccess.WRITE)
	return file != null and file.store_string(content)


func _check(condition: bool, description: String) -> bool:
	if condition:
		_passed += 1
		print("PASS: " + description)
	else:
		_failed += 1
		printerr("FAIL: " + description)
	return condition

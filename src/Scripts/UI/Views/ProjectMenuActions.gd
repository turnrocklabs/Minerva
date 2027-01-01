class_name ProjectMenu
extends Control

const AtomicFile := preload("res://Scripts/Services/Plugins/AtomicFile.gd")

signal save_as_path_selected(path: String)

var save_path: String
var last_save_path: String
var _quitting := false
var _saving_project := false
var _saving_before_quit := false
var _exit_during_save_dialog: ConfirmationDialog


func _project_open_in_progress() -> bool:
	return not SingletonObject.project_open_blocker(true).is_empty()

func _project_change_blocked() -> bool:
	if _saving_project or _saving_before_quit:
		SingletonObject.create_toast_notification("Wait for the project to finish saving.", ToastNotification.Type.WARNING)
		return true
	return _project_open_in_progress()

func _clear_notes_container(container: NotesContainer) -> void:
	if not container:
		return
	for i in range(container.get_tab_count() - 1, -1, -1):
		var control := container.get_tab_control(i)
		if control:
			control.queue_free()

func update_last_save_path(new_path: String) -> void:
	SingletonObject.last_saved_path = new_path + "/"

## Function:
# _new_project empties all the tabs and lists currently stored as notes or chats.
# it also blanks out the save file variable to force a save_as
func _new_project():
	if _project_change_blocked():
		return
	_start_chat_directory_replacement()
	# Clear all service histories
	SingletonObject.ChatList.clear()
	SingletonObject.chat_groups.clear()
	if SingletonObject.Chats:
		SingletonObject.Chats.reset_group_state()
		# A blank project has no groups, so the dock collapses out of the way.
		SingletonObject.Chats.apply_default_dock_state()
	SingletonObject.NotesList.clear()
	
	# Initialize chat pane
	if SingletonObject.Chats:
		SingletonObject.Chats.clear_all_chats()
	
	# Clear notes pane if it exists
	if SingletonObject.Notes:
		SingletonObject.Notes.clear_all_notes()
	if SingletonObject.agent_notes_container:
		_clear_notes_container(SingletonObject.agent_notes_container)
	
	SingletonObject.editor_container.clear_editor_tabs()
	SingletonObject.clear_registered_objects()
	if SingletonObject.trigger_manager:
		SingletonObject.trigger_manager.clear_all()
	if SingletonObject.ledger_manager:
		SingletonObject.ledger_manager.clear()
	save_path = ""
	SingletonObject.current_project_path = ""

	# Fresh implicit project -> fresh identity + zeroed ref counter (DCR
	# 019e9f602391 P1), persisted to the scratch so refs survive a restart.
	if SingletonObject.project_identity:
		SingletonObject.project_identity.start_new_implicit()

	await get_tree().process_frame
	if SingletonObject.Chats:
		SingletonObject.Chats.emit_directory_reset()
	SingletonObject.updated_save_state.emit("", true)


func _start_chat_directory_replacement() -> void:
	SingletonObject.chat_directory_epoch += 1
	var broker: CapabilityBroker = SingletonObject.plugin_capability_broker
	if broker != null and broker.chat_target != null:
		broker.chat_target.clear_project_view_contexts()


func open_project(path: = ""):
	if path.is_empty():
		if _project_change_blocked():
			return
		%fdgOpenProject.title = "Open a Project File"
		%fdgOpenProject.popup_centered(Vector2i(800, 600))
		return
	
	open_project_given_path(path)

func save_project_as(file: String = "") -> bool:
	return await save_project(file, true)


func _choose_project_save_path() -> String:
	if not SingletonObject.last_saved_path.is_empty():
		%fdgSaveAs.current_path = SingletonObject.last_saved_path
	%fdgSaveAs.popup_centered(Vector2i(800, 600))
	return await save_as_path_selected

func package_project():
	if _quitting or _project_change_blocked():
		return
	_saving_project = true
	await _package_project()
	_finish_saving()


func _package_project() -> void:
	var editors := _take_selected_editors()
	if not await _save_selected_editors(editors) or _quitting or _project_open_in_progress():
		return

	var data := await serialize_project()
	if _quitting or _project_open_in_progress():
		return
	for editor: Editor in editors:
		if is_instance_valid(editor) and editor.is_inside_tree():
			editor.queue_free()
	var ppw: PackageProjectWindow = %PackageProjectWindow
	ppw.data = data
	ppw.popup_centered()

func unpackage_project():
	var upw: UnpackageProjectWindow = %UnpackageProjectWindow
	upw.popup_centered()

func _take_selected_editors() -> Array[Editor]:
	var item_list: ItemList = %ExitConfirmationDialog.get_node("v/ItemList")
	var editors: Array[Editor] = []
	for item_idx in item_list.get_selected_items():
		var selected: Variant = item_list.get_item_metadata(item_idx)
		if selected is Editor and is_instance_valid(selected):
			editors.append(selected)
	item_list.clear()
	return editors


func _save_selected_editors(editors: Array[Editor]) -> bool:
	var failed := PackedStringArray()
	for editor: Editor in editors:
		if not is_instance_valid(editor) or editor.is_queued_for_deletion() or not editor.is_inside_tree():
			continue
		# These panels persist through project serialization without a separate file.
		if editor.type == Editor.Type.PLUGIN_SCENE and editor.plugin_save_mode == "none":
			continue
		var title := editor.tab_title
		if not await editor.prompt_close(true, editor.file.is_empty(), SingletonObject.last_saved_path):
			failed.append(title)

	SingletonObject.UpdateUnsavedTabIcon.emit()
	if not failed.is_empty():
		SingletonObject.create_toast_notification(
			"Could not save selected tabs: %s" % ", ".join(failed), ToastNotification.Type.WARNING)
	return failed.is_empty()


func save_project(file: String = "", save_as: bool = false) -> bool:
	if _saving_project:
		SingletonObject.create_toast_notification("Wait for the project to finish saving.", ToastNotification.Type.WARNING)
		return false
	if _quitting or _project_open_in_progress():
		return false
	_saving_project = true
	var saved := await _save_project(file, save_as)
	_finish_saving()
	return saved


func _finish_saving() -> void:
	_saving_project = false
	if _exit_during_save_dialog != null:
		_exit_during_save_dialog.hide()


func _save_project(file: String, save_as: bool) -> bool:
	if save_as:
		if file.is_empty():
			file = await _choose_project_save_path()
		if file.is_empty() or _quitting:
			return false
		save_path = file

	var tabs_saved := await _save_selected_editors(_take_selected_editors())
	if _quitting or _project_open_in_progress():
		return false
	if save_path.is_empty():
		save_path = await _choose_project_save_path()
		if save_path.is_empty() or _quitting:
			return false

	var destination := save_path
	var saved_panels: Array[Dictionary] = []
	# Changes made while an editor serializes asynchronously belong to the next save.
	SingletonObject.saved_state = true
	var proj_data := await serialize_project(saved_panels)
	# Quitting frees closed tabs, which can cut serialization short and leave tabs out.
	if _quitting or _project_open_in_progress() or destination != save_path:
		SingletonObject.save_state(false)
		return false

	var project_bytes := (JSON.stringify(proj_data, "\t") + "\n").to_utf8_buffer()
	if not _write_project_file(destination, project_bytes):
		SingletonObject.save_state(false)
		return false
	for saved: Dictionary in saved_panels:
		var editor_ref: WeakRef = saved.editor
		var panel_ref: WeakRef = saved.panel
		var editor: Editor = editor_ref.get_ref()
		if is_instance_valid(editor) and not editor.is_queued_for_deletion() and editor.is_inside_tree() \
				and editor.plugin_scene_root == panel_ref.get_ref() and editor.plugin_content_revision == saved.revision \
				and editor.pending_plugin_entry.is_empty():
			editor.mark_plugin_scene_saved()
	
	SingletonObject.save_recent_project(save_path)
	SingletonObject.current_project_path = save_path

	# Project is now explicit — its identity lives in the .minproj, so drop the
	# implicit user:// scratch and stop treating it as implicit (DCR 019e9f602391).
	if SingletonObject.project_identity:
		SingletonObject.project_identity.mark_explicit()

	var project_saved: bool = SingletonObject.saved_state
	SingletonObject.updated_save_state.emit(save_path.get_file(), project_saved)
	SingletonObject.UpdateUnsavedTabIcon.emit()
	return tabs_saved

func _write_project_file(destination: String, project_bytes: PackedByteArray) -> bool:
	var canonical := PathResolver.resolve_canonical(destination)
	if canonical.ok:
		destination = canonical.path
	var existing := FileAccess.file_exists(destination)
	if existing:
		# Replacing a file can succeed even when the file itself is read-only.
		var writable := FileAccess.open(destination, FileAccess.READ_WRITE)
		if writable == null:
			SingletonObject.ErrorDisplay("Could not save project", "Minerva could not open the project file for writing.")
			return false
		writable.close()

	var temporary_path := ""
	if canonical.ok:
		var nonce := Crypto.new().generate_random_bytes(8).hex_encode()
		var pending_path := destination.get_base_dir().path_join(".minerva-save-%s.minproj" % nonce)
		var pending := FileAccess.open(pending_path, FileAccess.WRITE)
		if pending and existing and OS.get_name() in ["Linux", "macOS"]:
			var permissions := FileAccess.get_unix_permissions(destination)
			if FileAccess.set_unix_permissions(pending_path, permissions) != OK:
				pending.close()
				DirAccess.remove_absolute(pending_path)
				pending = null
		if pending:
			if not DiskAccess.store_verified(pending, project_bytes):
				DirAccess.remove_absolute(pending_path)
				SingletonObject.ErrorDisplay("Could not save project", "Minerva could not finish writing the project. The previous file was preserved.")
				return false
			if AtomicFile.replace(pending_path, destination):
				return true
			temporary_path = pending_path

	# Preserve Save in folders where creating or replacing a file is forbidden.
	var file := FileAccess.open(destination, FileAccess.WRITE)
	if file == null or not DiskAccess.store_verified(file, project_bytes):
		var message := "Minerva could not write the project file."
		if not temporary_path.is_empty():
			message += "\nA verified recovery copy is available at:\n" + temporary_path
		SingletonObject.ErrorDisplay("Could not save project", message)
		return false
	if not temporary_path.is_empty():
		DirAccess.remove_absolute(temporary_path)
	return true


func save_editor_panes(skip_selecting_items: bool = false) -> bool:
	var unsaved_editors = SingletonObject.editor_container.editor_pane.unsaved_editors()
	
	if SingletonObject.has_unsaved_project_work() or unsaved_editors:
		var item_list: ItemList = %ExitConfirmationDialog.get_node("v/ItemList")
		item_list.clear()
		for editor in unsaved_editors:
			var idx = SingletonObject.editor_pane.Tabs.get_tab_idx_from_control(editor)
			var tab_title = SingletonObject.editor_pane.Tabs.get_tab_title(idx)
			var item_idx = item_list.add_item(tab_title)
			item_list.set_item_metadata(item_idx, editor)
			
		if skip_selecting_items:
			var items: = item_list.item_count
			var counter: = 0
			while counter < items:
				item_list.select(counter, false)
				counter += 1
			%ExitConfirmationDialog.get_node("v").visible = item_list.item_count > 0
			await _save_selected_editors(_take_selected_editors())
		else:
			%ExitConfirmationDialog.get_node("v").visible = item_list.item_count > 0
			%ExitConfirmationDialog.popup_centered(Vector2i(400, 150))
	else:
		return true

	return false

#region Serialize/Deserialize Project

## Serialize project with multiple service types
func serialize_project(saved_panels: Array[Dictionary] = []) -> Dictionary:
	var notes: = SingletonObject.notes_container.serialize()
	var agent_notes: Array[Dictionary] = []
	if SingletonObject.agent_notes_container:
		agent_notes = SingletonObject.agent_notes_container.serialize()
	var chats: Array[Dictionary] = []
	var notes_histories: Array[Dictionary] = []
	
	# Serialize chat histories
	for chat_thread: ChatHistory in SingletonObject.ChatList:
		var serialized_chat = chat_thread.Serialize()
		chats.append(serialized_chat)

	# Serialize notes histories
	for notes_thread: NotesServiceHistory in SingletonObject.NotesList:
		var serialized_notes = notes_thread.Serialize()
		notes_histories.append(serialized_notes)

	var editor_selection: Dictionary = {}
	var editors = await SingletonObject.editor_container.serialize(saved_panels, editor_selection)

	# Get current tab indices with fallbacks
	var active_chat_index = 0
	var active_notes_index = 0
	
	if SingletonObject.Chats and SingletonObject.Chats.get_tab_count() > 0:
		active_chat_index = SingletonObject.Chats.current_tab
	
	if SingletonObject.Notes and SingletonObject.Notes.get_tab_count() > 0:
		active_notes_index = SingletonObject.Notes.current_tab

	var project_data: Dictionary = {
		"ThreadList": notes,
		"AgentThreadList": agent_notes,
		"ChatList": chats,
		"ChatGroups": SingletonObject.chat_groups.serialize(),
		"NotesHistories": notes_histories,
		"Editors": editors,
		"Triggers": SingletonObject.trigger_manager.serialize() if SingletonObject.trigger_manager else [],
		"Ledger": SingletonObject.ledger_manager.serialize() if SingletonObject.ledger_manager else [],
		"last_tab_index": SingletonObject.last_tab_index,
		"active_chatindex": active_chat_index,
		"active_notes_index": SingletonObject.notes_container.current_tab,
		"active_notes_history_index": active_notes_index,
		"active_editor_index": editor_selection.get("index", -1),
		"active_editor_panel": editor_selection.get("panel", false),
		"version": "2.0"  # Version for future migration handling
	}

	# Stamp the stable project identity (project_id + annotation_ref_seq) into the
	# project_data so it persists into the .minproj (DCR 019e9f602391 P1). Flows
	# through both the plain-JSON and ProjectPackage zip writers unchanged.
	if SingletonObject.project_identity:
		SingletonObject.project_identity.ensure()
		SingletonObject.project_identity.write_to_project_data(project_data)

	return project_data

func deserialize_project(data: Dictionary) -> int:
	# Handle legacy and new formats gracefully
	#var version = data.get("version", "1.0")

	# Adopt the loaded project's stable identity before restoring content (DCR
	# 019e9f602391 P1). Legacy projects with no project_id get one minted; the
	# implicit scratch is cleared since this loaded project is now the context.
	if SingletonObject.project_identity:
		SingletonObject.project_identity.adopt_from_project_data(data)

	# Deserialize notes container (legacy notes system)
	SingletonObject.notes_container.deserialize(data.get("ThreadList", []))
	if SingletonObject.agent_notes_container:
		_clear_notes_container(SingletonObject.agent_notes_container)
		SingletonObject.agent_notes_container.deserialize(data.get("AgentThreadList", []))

	# Clear rendered_node references from currently displayed chats BEFORE clearing ChatList
	if SingletonObject.Chats:
		for chat_history in SingletonObject.ChatList:
			chat_history.VBox = null
			for item in chat_history.HistoryItemList:
				item.rendered_node = null

		# Clear the UI
		SingletonObject.Chats.clear_all_chats()

	# Clear existing histories
	SingletonObject.ChatList.clear()
	SingletonObject.NotesList.clear()

	# Chat groups must land BEFORE the chats: ChatPane's filter resolves each
	# chat's ChatGroupId against the registry and treats an unknown id as
	# ungrouped, so an empty registry here would silently orphan every chat.
	# Group VIEW state is per-project but does not live in the registry, so it has
	# to be dropped explicitly — a `grp_N` id from the previous project either
	# hides every chat here or collides with an unrelated group of the same
	# ordinal.
	if SingletonObject.Chats:
		SingletonObject.Chats.reset_group_state()
	SingletonObject.chat_groups.deserialize(data.get("ChatGroups", {}))

	# Deserialize chat histories
	var chat_data = data.get("ChatList", [])
	for chat_item in chat_data:
		var chat_history = ServiceHistory.Deserialize(chat_item)
		if chat_history is ChatHistory:
			SingletonObject.ChatList.append(chat_history)
		else:
			# Fallback: create ChatHistory if deserialization returns wrong type
			var fallback_provider = _get_fallback_provider()
			var fallback_chat = ChatHistory.new(fallback_provider)
			fallback_chat.HistoryName = chat_item.get("HistoryName", "Chat")
			SingletonObject.ChatList.append(fallback_chat)

	var notes_data = data.get("NotesHistories", [])
	print("Loading ", notes_data.size(), " notes histories")
	for notes_item in notes_data:
		print("Notes history: ", notes_item.get("HistoryName"), " with ", notes_item.get("HistoryItemList", []).size(), " items")
		var notes_history = ServiceHistory.Deserialize(notes_item)
		if notes_history is NotesServiceHistory:
			print("Successfully created NotesServiceHistory with ", notes_history.HistoryItemList.size(), " items")
			SingletonObject.NotesList.append(notes_history)
		else:
			# Fallback: create NotesServiceHistory if deserialization fails
			var fallback_provider = _get_fallback_provider()
			var fallback_notes = NotesServiceHistory.new(fallback_provider)
			fallback_notes.HistoryName = notes_item.get("HistoryName", "Notes")
			SingletonObject.NotesList.append(fallback_notes)

	# Deserialize editors
	SingletonObject.editor_container.clear_editor_tabs()
	var editor_nodes: Array = []
	if data.get("Editors"):
		var saved_active: Variant = data.get("active_editor_index")
		var active_index := -1
		if saved_active is int or saved_active is float:
			var index_value: float = saved_active
			active_index = int(index_value)
		var entries: Array = data.get("Editors", [])
		editor_nodes = await EditorContainer.deserialize(entries, active_index)
	
	for editor: Editor in editor_nodes:
		SingletonObject.editor_pane.adopt_editor(editor)
		EditorContainer.restore_project_text(editor, SingletonObject.editor_pane)
	SingletonObject.UpdateUnsavedTabIcon.emit()
	for editor: Editor in editor_nodes:
		var tab_idx = SingletonObject.editor_pane.Tabs.get_tab_idx_from_control(editor)
		SingletonObject.editor_pane.Tabs.set_tab_title(tab_idx, editor.tab_title)
		if editor.file:
			SingletonObject.editor_pane.Tabs.set_tab_tooltip(tab_idx, editor.file)
	var active_editor: Editor
	for editor: Editor in editor_nodes:
		await EditorContainer.restore_project_web_panel(editor)
		if editor.has_meta(EditorContainer.PROJECT_ACTIVE_EDITOR):
			active_editor = editor
	if active_editor != null:
		var prefer_panel: bool = data.get("active_editor_panel", false)
		EditorContainer.focus_project_editor(active_editor, SingletonObject.editor_pane, prefer_panel)

	# Restore triggers (per-project)
	if SingletonObject.trigger_manager:
		SingletonObject.trigger_manager.deserialize(data.get("Triggers", []))

	# Restore ledger (per-project)
	if SingletonObject.ledger_manager:
		SingletonObject.ledger_manager.deserialize(data.get("Ledger", []))

	if SingletonObject.Chats:
		_initialize_chat_pane()

	# Initialize notes pane with histories
	# if SingletonObject.Notes:
		# _initialize_notes_pane()

	# Restore tab indices with bounds checking
	SingletonObject.last_tab_index = data.get("last_tab_index", 0)

	# Restore notes container tab
	var current_notes_tab = data.get("active_notes_index", 0)
	if SingletonObject.notes_container.get_tab_count() > current_notes_tab:
		SingletonObject.notes_container.current_tab = current_notes_tab

	var saved_chat_tab: Variant = data.get("active_chatindex", 0)
	if SingletonObject.Chats and (saved_chat_tab is int or saved_chat_tab is float):
		if saved_chat_tab >= 0 and saved_chat_tab < SingletonObject.Chats.get_tab_count():
			var current_chat_tab: int = saved_chat_tab
			SingletonObject.Chats.current_tab = current_chat_tab

	# Restore notes pane tab
	var current_notes_history_tab = data.get("active_notes_history_index", 0)
	if SingletonObject.Notes and SingletonObject.Notes.get_tab_count() > current_notes_history_tab:
		SingletonObject.Notes.current_tab = current_notes_history_tab

	update_buffer_controls()
	
	return OK

func _get_fallback_provider() -> BaseProvider:
	"""Get a fallback provider when deserialization fails"""
	if SingletonObject.API_MODEL_PROVIDER_SCRIPTS.size() > 1:
		# Skip human provider (index 0), use second provider
		var provider_enum = SingletonObject.API_MODEL_PROVIDER_SCRIPTS.keys()[1]
		return SingletonObject.API_MODEL_PROVIDER_SCRIPTS[provider_enum].new()
	elif SingletonObject.API_MODEL_PROVIDER_SCRIPTS.size() > 0:
		# Fallback to first available provider
		var provider_enum = SingletonObject.API_MODEL_PROVIDER_SCRIPTS.keys()[0]
		return SingletonObject.API_MODEL_PROVIDER_SCRIPTS[provider_enum].new()
	else:
		push_error("No providers available for fallback")
		return null

func _initialize_chat_pane():
	"""Initialize chat pane with existing chat histories"""
	if not SingletonObject.Chats:
		return

	SingletonObject.Chats._initializing_pane = true

	for i in SingletonObject.ChatList.size():
		var chat_history: = SingletonObject.ChatList[i]
		print(chat_history)

		if not is_instance_valid(chat_history.provider):
			chat_history.provider = _get_fallback_provider()

		SingletonObject.Chats.render_history(chat_history)

	SingletonObject.Chats._initializing_pane = false

	# Loaded chats carry their own group/archived/deleted state, so the strip
	# must be re-filtered and the dock re-rendered — _ready's deferred pass only
	# covers the boot project.
	SingletonObject.Chats.prune_empty_groups()
	SingletonObject.Chats._apply_tab_filters()
	SingletonObject.Chats._refresh_group_dock()
	# The loaded project's group count — not the previous project's dock state —
	# decides whether the dock opens expanded.
	SingletonObject.Chats.apply_default_dock_state()

func _initialize_notes_pane():
	"""Initialize notes pane with existing notes histories"""
	if not SingletonObject.Notes:
		return
		
	SingletonObject.Notes.clear_all_notes()
	
	print("NOTES")
	for notes_history in SingletonObject.NotesList:
		print(notes_history)
		# Ensure provider is valid before rendering
		if not is_instance_valid(notes_history.provider):
			notes_history.provider = _get_fallback_provider()
		
		SingletonObject.Notes.render_history(notes_history)

#endregion Serialize/Deserialize Project

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	get_tree().set_auto_accept_quit(false)
	(%ExitConfirmationDialog as ConfirmationDialog).add_button("Exit", true, "exit")
	# Keep this prompt independent of the editor selection used by the active save.
	_exit_during_save_dialog = ConfirmationDialog.new()
	_exit_during_save_dialog.title = "Save in progress"
	_exit_during_save_dialog.dialog_text = "The project is still saving. Exit without waiting?"
	_exit_during_save_dialog.ok_button_text = "Exit"
	_exit_during_save_dialog.exclusive = false
	_exit_during_save_dialog.confirmed.connect(_quit)
	add_child(_exit_during_save_dialog)
	
	(%fdgSaveAs as FileDialog).canceled.connect(func() -> void: save_as_path_selected.emit(""))
	var hbox_save_as: HBoxContainer = %fdgSaveAs.get_vbox().get_child(0)
	hbox_save_as.set("theme_override_constants/separation", 14)
	
	var hbox_open_proj: HBoxContainer = %fdgOpenProject.get_vbox().get_child(0)
	hbox_open_proj.set("theme_override_constants/separation", 14)
	
	# Connect signals
	SingletonObject.NewProject.connect(self._new_project)
	SingletonObject.SaveProject.connect(self.save_project)
	SingletonObject.SaveProjectAs.connect(self.save_project_as)
	SingletonObject.PackageProject.connect(self.package_project)
	SingletonObject.UnpackageProject.connect(self.unpackage_project)
	SingletonObject.OpenProject.connect(self.open_project)
	SingletonObject.OpenRecentProject.connect(self._on_open_recent_project_selected)
	SingletonObject.SaveOpenEditorTabs.connect(save_editor_panes.bind(true))
	SingletonObject.UpdateLastSavePath.connect(update_last_save_path)

#region FDG Dialog

func _on_fdg_save_as_file_selected(path: String) -> void:
	save_as_path_selected.emit(path)

func _on_fdg_open_project_file_selected(path):
	open_project_given_path(path)

func _on_fdg_open_file_tree_entered():
	var openProjectHbox: HBoxContainer = %fdgOpenProject.get_vbox().get_child(0)
	openProjectHbox.set("theme_override_constants/separation", 12)

#endregion FDG Dialog

func _on_open_recent_project_selected(project_name: String):
	var project_path = SingletonObject.get_project_path(project_name)
	var status = await open_project_given_path(project_path)
	if status != OK and status != ERR_BUSY:
		SingletonObject.ErrorDisplay("Project file not found", "The project was not found at the saved path.\nMaybe it was moved or deleted")

func open_project_given_path(project_path: String) -> int:
	if _project_change_blocked():
		return ERR_BUSY
	var proj_file = FileAccess.open(project_path, FileAccess.READ)
	
	if proj_file == null:
		push_error("Couldn't open the project file at %s. Error code: %s" % [project_path, FileAccess.get_open_error()])
		return ERR_FILE_NOT_FOUND
	
	var json: Variant = JSON.parse_string(proj_file.get_as_text())
	proj_file.close()
	
	if not json is Dictionary:
		push_error("Couldn't parse the project file at %s" % project_path)
		return ERR_FILE_CORRUPT
	var project_data: Dictionary = json
	SingletonObject.project_opening = true
	_start_chat_directory_replacement()

	# Clear existing content
	for i in SingletonObject.notes_container.get_tab_count():
		SingletonObject.notes_container.remove_tab(i, false)

	await get_tree().process_frame

	# don't clear registered object, at least not all of them
	# if project is opened and there are remote notes, this will get messed up
	# because them we cant see if some note if already present.
	# instead, when get_registered_object, it checks if the object is valid or not
	# and returns null of it's deleted, so it's safe to leave them not deleted
	# SingletonObject.clear_registered_objects()

	# Deserialize with error handling
	var deserialize_result := await deserialize_project(project_data)
	SingletonObject.project_opening = false
	if is_instance_valid(SingletonObject.chat):
		SingletonObject.chat.refresh_left_view()
	if deserialize_result != OK:
		push_error("Error during project deserialization")
		return deserialize_result
	
	# Mark as saved
	SingletonObject.save_state(true)
	SingletonObject.updated_save_state.emit(project_path.get_file(), true)
	self.save_path = project_path
	SingletonObject.current_project_path = project_path
	if SingletonObject.Chats:
		SingletonObject.Chats.emit_directory_reset()
	return OK

func _notification(what):
	if what == NOTIFICATION_WM_CLOSE_REQUEST and not _quitting:
		if _saving_project or _saving_before_quit:
			_exit_during_save_dialog.popup_centered()
			_exit_during_save_dialog.get_cancel_button().grab_focus()
		elif await save_editor_panes():
			_quit()


func _quit() -> void:
	if _quitting:
		return
	_quitting = true
	SingletonObject.undo.free_deleted_tabs()
	# Queued frees run at the end of a frame, so the second signal comes after them.
	await get_tree().process_frame
	await get_tree().process_frame
	get_tree().quit()


func _on_exit_confirmation_dialog_canceled():
	var item_list: ItemList = %ExitConfirmationDialog.get_node("v/ItemList")
	item_list.clear()
	%ExitConfirmationDialog.hide()

func _on_exit_confirmation_dialog_confirmed() -> void:
	_saving_before_quit = true
	var saved := await save_project()
	_saving_before_quit = false
	if saved and not SingletonObject.has_unsaved_project_work():
		_quit()

func _on_exit_confirmation_dialog_custom_action(action: StringName):
	if action == "exit":
		_quit()

func update_buffer_controls() -> void:
	# Update chat pane buffer
	if SingletonObject.Chats:
		if SingletonObject.Chats.get_tab_count() > 0:
			SingletonObject.Chats.buffer_control_chats.hide()
		else:
			SingletonObject.Chats.buffer_control_chats.show()
	
	# Update notes pane buffer
	# if SingletonObject.Notes:
	# 	if SingletonObject.Notes.get_tab_count() > 0:
	# 		SingletonObject.Notes.buffer_control_notes.hide()
	# 	else:
	# 		SingletonObject.Notes.buffer_control_notes.show()
	
	# Update editor buffer
	if SingletonObject.editor_pane.Tabs.get_tab_count() > 0:
		SingletonObject.editor_pane.buffer_control_editor.hide()
	else:
		SingletonObject.editor_pane.buffer_control_editor.show()

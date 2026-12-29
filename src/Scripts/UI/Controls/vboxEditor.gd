class_name EditorContainer
extends VBoxContainer

const SpreadsheetSession := preload("res://Scripts/Services/Plugins/SpreadsheetSession.gd")
const GraphicsProjectEntry := preload("res://Scripts/Services/Plugins/GraphicsProjectEntry.gd")
const PROJECT_TEXT_DRAFT := &"project_text_draft"
const PROJECT_ACTIVE_EDITOR := &"project_active_editor"

@export var editor_pane: EditorPane
@export var editor_scene: PackedScene

func _ready() -> void:
	editor_pane.enable_editor_action_buttons.connect(_toggle_enable_action_buttons)


func _toggle_enable_action_buttons(enable: bool) -> void:
	if is_inside_tree():
		var editor_action_buttons = get_tree().get_nodes_in_group("editor_action_button")
		if editor_action_buttons:
			for button: Button in editor_action_buttons:
				button.disabled = !enable
		_update_undo_redo_visibility()
		# Again once the frame's deferred work has landed: a tab added through
		# call_deferred is not yet the current control when the signal fires.
		call_deferred("_update_undo_redo_visibility")


## Hide the ribbon's Undo/Redo pair while the current tab says it has no undo
## (Editor.supports_undo — opted-in HTML panels or scene panels with both hooks).
## Runs on every tab select/close/add and on a plugin
## reload, all of which arrive through enable_editor_action_buttons.
func _update_undo_redo_visibility() -> void:
	if editor_pane == null or editor_pane.Tabs == null:
		return
	var current_tab: Control = editor_pane.Tabs.get_current_tab_control()
	var show_buttons := true
	if current_tab is Editor:
		show_buttons = (current_tab as Editor).supports_undo()
	for button: Button in get_tree().get_nodes_in_group("editor_undo_redo_button"):
		button.visible = show_buttons


func serialize(saved_panels: Array[Dictionary] = [], selection: Dictionary = {}) -> Array:
	var editors_serialized: Array[Dictionary] = []
	var editors := editor_pane.get_open_editors()
	var active := editor_pane.Tabs.get_current_tab_control() as Editor
	var active_source := active.paired_web_source() if active != null else null
	if active != null and active.project_web_panel_source != null:
		active_source = active.project_web_panel_source.get_ref()
	if active_source in editors:
		active = active_source
		selection["panel"] = true
	var paired_views: Dictionary = {}
	var panel_links: Dictionary = {}
	for editor: Editor in editors:
		if editor.type == Editor.Type.TEXT and not editor.project_web_panel_link.is_empty():
			panel_links[editor] = editor.project_web_panel_link
	for renderer: Editor in editors:
		if not renderer.is_paired_web_view():
			continue
		var source := renderer.paired_web_source()
		if source == null or source not in editors:
			continue
		paired_views[renderer] = true
		panel_links[source] = {"plugin_id": renderer.plugin_id, "panel_name": renderer.panel_name,
			"file_kind": source.source_extension()}
	for editor: Editor in editors:
		if paired_views.has(editor) or editor.project_web_panel_source != null:
			continue
		var tab_idx := editor_pane.Tabs.get_tab_idx_from_control(editor)
		if editor == active:
			selection["index"] = editors_serialized.size()
		if not editor.pending_plugin_entry.is_empty():
			editors_serialized.append(editor.pending_plugin_entry.duplicate(true))
			continue
		var content
		match editor.type:
			Editor.Type.TEXT:
				content = editor.code_edit.document_text(editor.get_document_buffer())
			Editor.Type.KANBAN:
				# Serialize kanban board
				if editor.kanban_board and editor.kanban_board.task_store:
					content = editor.kanban_board.task_store.serialize()
				else:
					content = {"session_id": "", "version": 1, "next_id": 1, "tasks": []}
			Editor.Type.IMAGE_VIEWER:
				if editor.file.is_empty() and editor.image_viewer.has_image():
					content = Marshalls.raw_to_base64(editor.image_viewer.image.save_png_to_buffer())
		# PLUGIN_SCENE editors are serialised via async MCP dispatch below.
		# We handle them after the match block so we can use await cleanly.
		if editor.type == Editor.Type.PLUGIN_SCENE:
			var plugin_entry: Dictionary = await _serialize_plugin_scene_editor(
				editor,
				editor_pane.Tabs.get_tab_title(tab_idx),
				saved_panels
			)
			if editor.plugin_id == "sheets" and editor.has_meta("legacy_spreadsheet_reference"):
				plugin_entry["legacy_spreadsheet_reference"] = editor.get_meta("legacy_spreadsheet_reference")
			editors_serialized.append(plugin_entry)
			continue

		var editor_data = {
			"name": editor_pane.Tabs.get_tab_title(tab_idx),
			"file": editor.file,
			"type": editor.type,
			"content": content,
			"associated_object": SingletonObject.registered_object_get_uuid(editor.associated_object),
		}
		if editor.type == Editor.Type.TEXT:
			if not editor.file.is_empty():
				var baseline := editor.document_saved_text()
				editor_data["text_draft_base"] = baseline.sha256_text() if content != baseline else ""
			if panel_links.has(editor):
				editor_data["paired_web_panel"] = panel_links[editor]
		editors_serialized.append(editor_data)
	
	return editors_serialized


static func deserialize(editors_array: Array, active_index: int = -1) -> Array[Editor]:
	var editor_instances: Array[Editor] = []
	var original_entries: Array = editors_array
	editors_array = SpreadsheetSession.convert_entries(editors_array)
	for index: int in range(editors_array.size()):
		var entry: Dictionary = editors_array[index]
		editors_array[index] = GraphicsProjectEntry.for_restore(entry)
	var graphics_install := {"offered": false}

	# Pre-pass: any plugin referenced by a PLUGIN_SCENE tab must be RUNNING
	# before its tab deserializes, so the deserialize_channel dispatch finds
	# a live connection.  This wires plugin lifecycle to project state — a
	# project that was saved with plugin X running comes back with plugin X
	# running, regardless of the manifest's autostart flag.
	await _ensure_plugins_running_for_entries(editors_array)

	for entry_index: int in editors_array.size():
		var editor_ser: Dictionary = editors_array[entry_index]
		var original_entry: Dictionary = original_entries[entry_index]
		var saved_type: Variant = editor_ser.get("type")
		var ser_type: int = Editor.Type.UNAVAILABLE
		if (saved_type is int or saved_type is float) and saved_type == int(saved_type):
			ser_type = int(saved_type)
		# Type 13 was the retired Docket tab. Project layouts omit it.
		if ser_type == 13:
			continue
		var known_type: bool = ser_type != Editor.Type.UNAVAILABLE and ser_type in Editor.Type.values()
		var file: Variant = editor_ser.get("file")
		var associated_object: Object = SingletonObject.get_registered_object(editor_ser.get("associated_object"))
		var text_draft := {}
		if ser_type == Editor.Type.TEXT and file is String:
			var linked_path: String = file
			if not linked_path.is_empty():
				text_draft = _linked_text_draft(editor_ser, linked_path)
				if text_draft.get("missing", false):
					file = null
					associated_object = null
		var editor_inst: Editor
		if ser_type == Editor.Type.PLUGIN_SCENE:
			editor_inst = Editor.create_plugin_scene(
				editor_ser.get("plugin_id", ""),
				editor_ser.get("panel_name", ""),
				file if file is String else null,
				null,
				associated_object,
				"",
				false,
			)
		else:
			var editor_type := (ser_type as Editor.Type) if known_type else Editor.Type.UNAVAILABLE
			editor_inst = Editor.create(
				editor_type,
				file if file is String else null,
				null,
				associated_object,
				false
			)
		if SpreadsheetSession.is_sheet(editor_ser):
			var reference: Variant = editor_ser.get("legacy_spreadsheet_reference")
			if reference is String:
				var legacy_reference: String = reference
				if not legacy_reference.is_empty():
					editor_inst.set_meta("legacy_spreadsheet_reference", legacy_reference)
		editor_inst.tab_title = str(editor_ser.get("name", "Unavailable tab"))
		if entry_index == active_index:
			editor_inst.set_meta(PROJECT_ACTIVE_EDITOR, true)
		if editor_inst.is_graphics_panel():
			editor_inst.pending_plugin_entry = original_entry.duplicate(true)
			editor_inst.has_project_graphics = true # Embedded layers always outrank the linked file.
		
		await SingletonObject.editor_container.get_tree().process_frame

		if not known_type:
			editor_inst.show_project_placeholder(original_entry, "This build cannot open this tab type.")

		elif editor_inst.type == Editor.Type.TEXT:
			if text_draft.is_empty():
				editor_inst.code_edit.text = editor_ser.get("content")
			else:
				editor_inst.set_meta(PROJECT_TEXT_DRAFT, text_draft)
			var saved_link: Variant = editor_ser.get("paired_web_panel")
			if saved_link is Dictionary:
				var link: Dictionary = saved_link
				editor_inst.project_web_panel_link = link.duplicate(true)
		
		elif editor_inst.type == Editor.Type.KANBAN:
			# Deserialize kanban board
			var content = editor_ser.get("content")
			if content and editor_inst.kanban_board:
				var AutocoderTaskStoreClass = load("res://Scripts/UI/Controls/Autocoder/AutocoderTaskStore.gd")
				var task_store = AutocoderTaskStoreClass.deserialize(content)
				editor_inst.kanban_board.set_task_store(task_store)

		elif editor_inst.type == Editor.Type.IMAGE_VIEWER and editor_inst.file.is_empty():
			_restore_embedded_image(editor_inst, original_entry)

		elif editor_inst.type == Editor.Type.PLUGIN_SCENE:
			if editor_inst.is_graphics_panel():
				_restore_graphics_panel(editor_inst, editor_ser, graphics_install)
			else:
				await _deserialize_plugin_scene_editor(editor_inst, editor_ser, original_entry)

		editor_instances.append(editor_inst)
	
	return editor_instances


static func restore_project_web_panel(source: Editor, fallback: Editor = null) -> void:
	if not is_instance_valid(source) or source.is_queued_for_deletion() or not source.is_inside_tree() \
			or source.project_web_panel_link.is_empty():
		return
	if fallback != null:
		if fallback.plugin_restore_busy:
			return
		fallback.plugin_restore_busy = true
	var handoff: PluginEditorHandoff = SingletonObject._editor_handoff()
	var result := await handoff.restore_project_web_panel(source, source.project_web_panel_link)
	if result.ok or not is_instance_valid(source) or source.is_queued_for_deletion():
		return
	var tabs := source.get_parent() as TabContainer
	if tabs == null:
		return
	if not is_instance_valid(fallback):
		var title := "%s · %s" % [source.tab_title, source.project_web_panel_link.get("panel_name", "Unavailable panel")]
		fallback = Editor.create(Editor.Type.UNAVAILABLE, null, title, null, false)
		fallback.project_web_panel_source = weakref(source)
		source.project_web_panel_placeholder = weakref(fallback)
		handoff.pane.adopt_editor(fallback, tabs)
		var buttons: Control = fallback.get_node("VBoxContainer/ButtonsHBoxContainer")
		buttons.hide()
		tabs.move_child(fallback, source.get_index() + 1)
		tabs.set_tab_title(tabs.get_tab_idx_from_control(fallback), title)
		source.tree_exiting.connect(fallback.queue_free, CONNECT_ONE_SHOT)
	fallback.plugin_restore_busy = false
	var content := fallback.get_node("VBoxContainer")
	var previous := content.get_node_or_null("PairedWebPlaceholder")
	if previous != null:
		content.remove_child(previous)
		previous.queue_free()
	var retry := func() -> void: await restore_project_web_panel(source, fallback)
	var errors: Array = result.errors
	var message := "%s\nYour document and panel link will be kept when you save the project." % ", ".join(PackedStringArray(errors))
	var surface := PluginScenePanelHost._build_placeholder(message, retry, true)
	surface.name = "PairedWebPlaceholder"
	content.add_child(surface)


static func focus_project_editor(editor: Editor, pane: EditorPane, prefer_panel: bool) -> void:
	editor.remove_meta(PROJECT_ACTIVE_EDITOR)
	if prefer_panel:
		for view: Editor in pane.get_open_editors():
			var placeholder_source: Object = view.project_web_panel_source.get_ref() if view.project_web_panel_source != null else null
			if view.paired_web_source() == editor or placeholder_source == editor:
				pane.focus_editor(view)
				return
	pane.focus_editor(editor)


static func _linked_text_draft(entry: Dictionary, path: String) -> Dictionary:
	var content: Variant = entry.get("content")
	if not content is String:
		return {}
	var disk := DiskAccess.read(path)
	var fingerprint: String = entry.get("text_draft_base", "") if entry.get("text_draft_base") is String else ""
	if disk.ok and fingerprint.is_empty():
		return {}
	return {"base": fingerprint, "text": content, "name": path.get_file(), "missing": not disk.ok}


static func restore_project_text(editor: Editor, pane: EditorPane) -> void:
	if not editor.has_meta(PROJECT_TEXT_DRAFT):
		return
	var draft: Dictionary = editor.get_meta(PROJECT_TEXT_DRAFT)
	editor.remove_meta(PROJECT_TEXT_DRAFT)
	var text: String = draft.text
	var buffer := editor.get_document_buffer()
	var missing: bool = draft.missing
	var live_draft := false
	if not missing:
		var disk := DiskAccess.read(editor.file)
		missing = not disk.ok
		if not missing and buffer != null:
			var disk_text: String = disk.text
			if buffer.text == text:
				return
			live_draft = buffer.dirty
			if not live_draft and disk_text.sha256_text() == draft.base:
				buffer.apply_edit(text)
				return

	var title: String = "%s, unsaved text from the project" % draft.name
	var recovered := editor
	if missing:
		recovered.unbind_document_buffer()
		recovered.file = ""
	else:
		recovered = Editor.create(Editor.Type.TEXT, null, title, null, false)
		pane.adopt_editor(recovered)
		pane.Tabs.move_child(recovered, editor.get_index() + 1)
	recovered.tab_title = title
	var untitled: DocumentBuffer = DocumentRegistry.get_instance().create_unbacked_buffer("", title).buffer
	recovered.bind_to_buffer_path(untitled.file_path)
	untitled.apply_edit(text)
	untitled.mark_dirty()
	pane.Tabs.set_tab_title(pane.Tabs.get_tab_idx_from_control(recovered), title)
	var reason := "could not be read" if missing else "changed on disk"
	if live_draft:
		reason = "has unsaved edits"
	SingletonObject.create_toast_notification("%s %s. Its unsaved project text is in an untitled tab." %
		[draft.name, reason], ToastNotification.Type.WARNING)


static func _restore_embedded_image(editor: Editor, entry: Dictionary) -> void:
	var stored_image: Variant = entry.get("content")
	var image := Image.new()
	if stored_image is String:
		var encoded: String = stored_image
		if image.load_png_from_buffer(Marshalls.base64_to_raw(encoded)) == OK and not image.is_empty():
			editor.image_viewer.set_image(image)
			return
	editor.image_viewer.free()
	editor.image_viewer = null
	editor.type = Editor.Type.UNAVAILABLE
	editor.show_project_placeholder(entry, "Couldn't read the image saved in this project.")


static func _restore_graphics_panel(editor: Editor, entry: Dictionary, install: Dictionary) -> void:
	var original := editor.pending_plugin_entry
	if not SingletonObject.graphics_installed():
		_show_graphics_placeholder(editor, install, "Install Graphics to open these layers.")
		return
	var manager: PluginManager = SingletonObject.plugin_manager
	if not manager.get_plugin_status("graphics").get("ready", false):
		_show_graphics_placeholder(editor, install, "Graphics could not start. Choose Retry to try again.")
		return
	var legacy_file: bool = original.get("type") == Editor.Type.GRAPHICS and original.get("content") == null
	var saved: Variant = SpreadsheetSession.payload(entry).get("__panel_state")
	if not legacy_file and (not saved is Dictionary or SpreadsheetSession.state(entry).get("version") != 1):
		_show_graphics_placeholder(editor, install, "The saved Graphics data is missing or uses an unsupported format.")
		return
	var snapshot: Dictionary = saved if saved is Dictionary else {}
	editor.retire_plugin_surface()
	editor.mount_plugin_scene(manager)
	var panel := editor.plugin_scene_root
	if not is_instance_valid(panel) or not panel.get_meta("_minerva_plugin_panel_load_ok", false):
		_show_graphics_placeholder(editor, install, "The Graphics panel could not open. Choose Retry after checking the plugin.")
		return
	editor.plugin_restore_busy = true
	var editor_ref: WeakRef = weakref(editor)
	var apply := func() -> void:
		var current := _editor_from_ref(editor_ref)
		if not is_instance_valid(current) or current.is_queued_for_deletion() or current.plugin_scene_root != panel:
			return
		var accepted := false
		var picture_preview := {}
		if legacy_file:
			var image := GraphicsProjectEntry.linked_picture(original.get("file"))
			picture_preview = GraphicsProjectEntry.linked_preview(image)
			accepted = PluginScenePanelHost.open_image(panel, image, current.tab_title)
		else:
			accepted = PluginScenePanelHost.restore_project_state(panel, snapshot)
		if accepted:
			current.pending_plugin_entry = {}
			current.plugin_restore_busy = false
			current.file_saved_in_disc = FileAccess.file_exists(current.file) if not legacy_file else true
			current.mark_plugin_scene_saved()
			if current.is_node_ready():
				current.refresh_plugin_surface_actions()
		else:
			_refuse_graphics_panel.call_deferred(editor_ref, panel, install, picture_preview)
	if panel.is_node_ready():
		apply.call()
	else:
		panel.ready.connect(apply, CONNECT_ONE_SHOT)


static func _refuse_graphics_panel(editor_ref: WeakRef, panel: Control, install: Dictionary, preview: Dictionary) -> void:
	var editor := _editor_from_ref(editor_ref)
	if is_instance_valid(editor) and not editor.is_queued_for_deletion() and editor.plugin_scene_root == panel:
		_show_graphics_placeholder(editor, install, "Graphics could not read the saved layers. Choose Retry after checking the plugin.", preview)


static func _show_graphics_placeholder(editor: Editor, install: Dictionary, reason: String, preview: Dictionary = {}) -> void:
	var original := editor.pending_plugin_entry
	if preview.is_empty():
		preview = GraphicsProjectEntry.preview(original)
	var detail: String = preview["message"]
	if not detail.is_empty():
		reason += "\n" + detail
	if not SingletonObject.graphics_installed() and install.offered and not editor.has_meta("graphics_install_offer"):
		reason += "\nYou can install it from File → New → Graphics Editor, then choose Retry."
	editor.plugin_restore_busy = false
	editor.show_project_placeholder(original, reason, _retry_graphics_entry.bind(weakref(editor), install))
	var root := editor.plugin_scene_root as VBoxContainer
	var image: Image = preview["image"]
	if image != null and not image.is_empty():
		var picture := TextureRect.new()
		picture.texture = ImageTexture.create_from_image(image)
		picture.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		picture.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		picture.size_flags_vertical = Control.SIZE_EXPAND_FILL
		picture.mouse_filter = Control.MOUSE_FILTER_IGNORE
		root.add_child(picture)
		root.move_child(picture, 1)
	if not SingletonObject.graphics_installed() and (not install.offered or editor.has_meta("graphics_install_offer")):
		install.offered = true
		editor.set_meta("graphics_install_offer", true)
		var button := Button.new()
		button.text = "Install Graphics"
		button.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		button.pressed.connect(SingletonObject.offer_graphics_install)
		root.add_child(button)
		root.move_child(button, root.get_child_count() - 2)


static func _retry_graphics_entry(editor_ref: WeakRef, install: Dictionary) -> void:
	var editor := _editor_from_ref(editor_ref)
	if not is_instance_valid(editor) or editor.is_queued_for_deletion() or not editor.is_inside_tree() \
			or editor.plugin_restore_busy or editor.pending_plugin_entry.is_empty():
		return
	editor.plugin_restore_busy = true
	await SingletonObject.ensure_graphics_running()
	editor = _editor_from_ref(editor_ref)
	if not is_instance_valid(editor):
		return
	editor.plugin_restore_busy = false
	if editor.is_queued_for_deletion() or not editor.is_inside_tree():
		return
	_restore_graphics_panel(editor, GraphicsProjectEntry.for_restore(editor.pending_plugin_entry), install)


## Serialise a PLUGIN_SCENE editor into a project-file manifest entry (design §8.1).
##
## Dispatches the plugin's declared project_file.serialize_channel as an MCP tool call
## and returns the complete editor manifest entry Dictionary.
##
## Fallback cases (no IPC dispatch):
##   - No project_file.serialize_channel declared → skipped silently, entry omitted.
##   - Plugin not running / connection unavailable → entry with plugin_unavailable:true.
##
## tab_title is the display name of the tab (taken from Tabs.get_tab_title).
func _serialize_plugin_scene_editor(editor: Editor, tab_title: String, saved_panels: Array[Dictionary]) -> Dictionary:
	var plugin_id: String = editor.plugin_id
	var panel_name: String = editor.panel_name
	var raw_editor_id = SingletonObject.registered_object_get_uuid(editor.associated_object)
	var editor_id: String = str(raw_editor_id) if raw_editor_id != null else ""

	# Resolve PluginDefinition — need project_file_serialize_channel.
	var def: PluginDefinition = _get_plugin_def(plugin_id)

	# Platform-managed panel-state capture runs in ALL paths (no MCP channel
	# declared, plugin not running, or MCP success). Reuses the host_owned
	# _on_panel_save_request hook so panels round-trip through the project
	# file without each plugin author wiring their own MCP serialize channel.
	var tab_state: Dictionary = {}
	var file_state: Dictionary = {}
	var panel_root: Control = editor.plugin_scene_root
	if panel_root != null and panel_root.has_method("_on_panel_save_request"):
		var captured_state: Variant = panel_root._on_panel_save_request()
		if captured_state is Dictionary:
			var panel_state: Dictionary = captured_state
			tab_state["__panel_state"] = panel_state
			if editor.tracks_plugin_file_state(editor.file):
				tab_state["__panel_state"] = panel_state.duplicate(true)
				file_state["file_behind"] = editor.is_plugin_file_behind(panel_state)
			saved_panels.append({"editor": weakref(editor), "panel": weakref(panel_root),
				"revision": editor.plugin_content_revision})

	if def == null or def.project_file_serialize_channel.is_empty():
		# No project_file hook declared for this plugin — skip MCP dispatch.
		# Platform-managed __panel_state already captured above is preserved.
		if tab_state.is_empty():
			push_warning(
				("[EditorContainer] serialize: PLUGIN_SCENE editor for plugin '%s' panel '%s' " +
				"has no project_file.serialize_channel and no _on_panel_save_request — " +
				"tab state will not be restored.") %
				[plugin_id, panel_name]
			)
		return {
			"name": tab_title,
			"file": editor.file,
			"type": Editor.Type.PLUGIN_SCENE,
			"plugin_id": plugin_id,
			"panel_name": panel_name,
			"plugin_version": def.version if def != null else "",
			"plugin_state": {"version": 1, "plugin_id": plugin_id,
				"plugin_version": def.version if def != null else "",
				"panel_name": panel_name, "payload": tab_state},
			"sidecar_paths": [],
			"associated_object": editor_id,
		}.merged(file_state)

	# Attempt MCP dispatch.
	var conn: MCPServerConnection = _get_plugin_connection(plugin_id)
	if conn == null:
		push_warning(
			("[EditorContainer] serialize: PLUGIN_SCENE plugin '%s' is not running; " +
			"saving with plugin_unavailable flag (panel-managed state preserved).") % plugin_id
		)
		return {
			"name": tab_title,
			"file": editor.file,
			"type": Editor.Type.PLUGIN_SCENE,
			"plugin_id": plugin_id,
			"panel_name": panel_name,
			"plugin_version": def.version,
			"plugin_state": {"version": 1, "plugin_id": plugin_id,
				"plugin_version": def.version, "panel_name": panel_name, "payload": tab_state},
			"sidecar_paths": [],
			"plugin_unavailable": true,
			"associated_object": editor_id,
		}.merged(file_state)

	var call_result = await conn.call_tool(
		def.project_file_serialize_channel,
		{
			"file_path": editor.file,
			"panel_name": panel_name,
			"editor_id": editor_id,
		}
	)

	var sidecar_paths: Array = []

	if call_result is Dictionary:
		# Merge plugin's tab_state OVER the panel-managed state, but keep
		# __panel_state so server-independent restore still works.
		var server_tab_state: Dictionary = call_result.get("tab_state", {})
		for k in server_tab_state.keys():
			if k == "__panel_state" and file_state.has("file_behind"):
				continue
			tab_state[k] = server_tab_state[k]
		var raw_paths = call_result.get("sidecar_paths", [])
		if raw_paths is Array:
			for p in raw_paths:
				sidecar_paths.append(str(p))
	else:
		push_warning(
			("[EditorContainer] serialize: plugin '%s' serialize_channel returned " +
			"unexpected result; saving panel-managed state only.") % plugin_id
		)

	return {
		"name": tab_title,
		"file": editor.file,
		"type": Editor.Type.PLUGIN_SCENE,
		"plugin_id": plugin_id,
		"panel_name": panel_name,
		"plugin_version": def.version,
		"plugin_state": {
			"version": 1,
			"plugin_id": plugin_id,
			"plugin_version": def.version,
			"panel_name": panel_name,
			"payload": tab_state,
		},
		"sidecar_paths": sidecar_paths,
		"associated_object": editor_id,
	}.merged(file_state)


## Deserialise a PLUGIN_SCENE entry from a project-file manifest back into
## an already-created Editor node (design §8.1, §8.3).
##
## Mount a saved panel and apply the panel snapshot before contacting its backend.
static func _deserialize_plugin_scene_editor(
		editor: Editor,
		entry: Dictionary,
		original_entry: Dictionary,
		retrying: bool = false
) -> void:
	var plugin_id: String = editor.plugin_id
	var definition: PluginDefinition = _get_plugin_def_static(plugin_id)
	if definition == null:
		_show_plugin_placeholder(editor, original_entry, "Install '%s' to open this tab, then Retry." % plugin_id)
		return

	var sheet: bool = SpreadsheetSession.is_sheet(entry)
	var payload: Dictionary = SpreadsheetSession.payload(entry)
	var snapshot: Variant = payload.get("__panel_state")
	if sheet and (SpreadsheetSession.state(entry).get("version") != 1 or not snapshot is Dictionary):
		_show_plugin_placeholder(editor, original_entry, "The saved Sheets data is malformed or unsupported.")
		return
	if payload.has("__panel_state") and not snapshot is Dictionary:
		_show_plugin_placeholder(editor, original_entry, "The saved panel data is malformed.")
		return

	var manager: PluginManager = SingletonObject.get("plugin_manager")
	editor.mount_plugin_scene(manager)
	var panel: Control = editor.plugin_scene_root
	if panel == null or not panel.get_meta("_minerva_plugin_panel_load_ok", false):
		_show_plugin_placeholder(editor, original_entry, "The '%s' panel could not load. After fixing the plugin, choose Retry." % plugin_id)
		return

	var has_restore_hook := snapshot is Dictionary and PluginScenePanelHost.can_restore_project_state(panel)
	var file_behind: Variant = entry.get("file_behind")
	var tracks_file := file_behind is bool and editor.tracks_plugin_file_state(editor.file) and snapshot is Dictionary
	if tracks_file and (file_behind == true or FileAccess.open(editor.file, FileAccess.READ) == null):
		editor.has_project_graphics = true
		editor.mark_plugin_scene_changed()
		var saved_state: Dictionary = snapshot
		snapshot = saved_state.duplicate(true)
		snapshot["file_path"] = editor.file

	if retrying and not has_restore_hook and not tracks_file and not editor.file.is_empty():
		editor.load_plugin_scene_file(editor.file)

	if snapshot is Dictionary:
		var saved_snapshot: Dictionary = snapshot
		_restore_panel_state(editor, panel, saved_snapshot, sheet, original_entry)

	if retrying and tracks_file and not has_restore_hook and not editor.has_project_graphics:
		editor.load_plugin_scene_file(editor.file)

	if retrying and not editor.plugin_restore_busy:
		editor.refresh_plugin_surface_actions()

	# Backend state is independent of panel state. A backend failure leaves
	# the working panel available and its next save uses the panel's live data.
	if definition.project_file_deserialize_channel.is_empty():
		var server_side: Dictionary = payload.duplicate()
		server_side.erase("__panel_state")
		if not server_side.is_empty():
			push_warning(("[EditorContainer] deserialize: plugin '%s' carries server-side " +
				"state but declares no project_file.deserialize_channel — not restored.") % plugin_id)
		return

	var connection: MCPServerConnection = _get_plugin_connection_static(plugin_id)
	if connection == null:
		push_warning(("[EditorContainer] deserialize: plugin '%s' is not running; " +
			"server-side state not restored.") % plugin_id)
		return

	var result: Variant = await connection.call_tool(definition.project_file_deserialize_channel, {
		"tab_state": payload,
		"stored_version": str(entry.get("plugin_version", "")),
	})
	if result is Dictionary and result.get("isError", false):
		push_warning("[EditorContainer] deserialize: plugin '%s' returned an error: %s" % [plugin_id, str(result)])


static func _show_plugin_placeholder(editor: Editor, entry: Dictionary, reason: String) -> void:
	editor.show_project_placeholder(entry, reason, _retry_plugin_entry.bind(weakref(editor)))


static func _retry_plugin_entry(editor_ref: WeakRef) -> void:
	var editor: Editor = _editor_from_ref(editor_ref)
	if not is_instance_valid(editor) or editor.is_queued_for_deletion() or not editor.is_inside_tree():
		return
	if editor.plugin_restore_busy or editor.pending_plugin_entry.is_empty():
		return

	var manager: PluginManager = SingletonObject.get("plugin_manager")
	if manager != null and _get_plugin_def_static(editor.plugin_id) != null:
		editor.plugin_restore_busy = true
		var plugin_id: String = editor.plugin_id
		editor = null
		await manager.start_plugin(plugin_id)
		editor = _editor_from_ref(editor_ref)
		if not is_instance_valid(editor):
			return
		editor.plugin_restore_busy = false
		if editor.is_queued_for_deletion() or not editor.is_inside_tree():
			return

	var original_entry: Dictionary = editor.pending_plugin_entry
	var converted: Array = SpreadsheetSession.convert_entries([original_entry])
	var entry: Dictionary = converted[0]
	editor.retire_plugin_surface()
	editor.pending_plugin_entry = {}
	await _deserialize_plugin_scene_editor(editor, entry, original_entry, true)


static func _editor_from_ref(editor_ref: WeakRef) -> Editor:
	var referenced: Variant = editor_ref.get_ref()
	return referenced if referenced is Editor else null


## Ensure that every plugin referenced by a PLUGIN_SCENE entry in `entries`
## is RUNNING.  Plugins not yet running are started; the function awaits each
## one's handshake (with a per-plugin timeout) so subsequent deserialize_channel
## dispatches find a live connection.
##
## Plugins not installed are skipped with a warning — the per-tab deserialize
## will surface its own placeholder for missing plugins.  Plugins in CRASH_LOOP
## are also skipped (start_plugin would refuse anyway).
static func _ensure_plugins_running_for_entries(entries: Array) -> void:
	var pm = SingletonObject.get("plugin_manager") if "plugin_manager" in SingletonObject else null
	if pm == null:
		return
	var db = pm.get_db()
	if db == null:
		return

	var plugins_needed: Dictionary = {}
	for entry in entries:
		if not (entry is Dictionary):
			continue
		if entry.get("type") != Editor.Type.PLUGIN_SCENE:
			continue
		var pid: String = entry.get("plugin_id", "")
		if not pid.is_empty():
			plugins_needed[pid] = true

	for pid: String in plugins_needed:
		if pid == "graphics":
			await SingletonObject.ensure_graphics_running()
			continue
		var def: PluginDefinition = db.get_by_id(pid)
		if def == null:
			push_warning(
				("[EditorContainer] deserialize: plugin '%s' referenced by a tab " +
				"is not installed; tab will show install placeholder.") % pid
			)
			continue
		var manager: PluginManager = pm
		if manager.get_plugin_status(pid).get("ready", false):
			continue
		if def.state in [PluginDefinition.State.STARTING, PluginDefinition.State.RUNNING]:
			await _wait_for_plugin_ready(pid, 5000)
			continue
		var result: Dictionary = await pm.start_plugin(pid)
		if result.has("error"):
			push_warning(
				("[EditorContainer] deserialize: failed to start plugin '%s': %s") %
				[pid, str(result.get("error", ""))]
			)
			continue
		await _wait_for_plugin_ready(pid, 5000)


## Await lifecycle events with the existing restore budget; no state polling.
static func _wait_for_plugin_ready(plugin_id: String, timeout_ms: int) -> bool:
	var manager: PluginManager = SingletonObject.get("plugin_manager")
	if manager == null:
		return false
	var readiness := PluginReadiness.new(manager, manager.tool_registry)
	var result := await readiness.wait_for_provider(plugin_id, float(timeout_ms) / 1000.0)
	if not result.get("ok", false):
		push_warning(str(result.get("error", "Provider is not ready")))
	return result.get("ok", false) == true


## Restore only on the surface this snapshot was prepared for.
static func _restore_panel_state(
		editor: Editor,
		panel: Control,
		snapshot: Dictionary,
		sheet: bool,
		original_entry: Dictionary
) -> void:
	var editor_ref: WeakRef = weakref(editor)
	var apply := func() -> void:
		var current: Editor = _editor_from_ref(editor_ref)
		if not is_instance_valid(current) or current.is_queued_for_deletion() or not is_instance_valid(panel) or current.plugin_scene_root != panel:
			return
		var refusal := ""
		if PluginScenePanelHost.can_restore_project_state(panel):
			if PluginScenePanelHost.restore_project_state(panel, snapshot):
				current.has_project_graphics = true
			else:
				refusal = "The plugin refused the saved state."
		elif sheet:
			if not PluginScenePanelHost.invoke_restore_from_note(panel, snapshot):
				refusal = "Sheets refused the saved snapshot."
		elif panel.has_method("_on_panel_load_request"):
			panel._on_panel_load_request(snapshot)
		if not refusal.is_empty():
			# Child readiness can run before the editor finishes entering the tree.
			current.plugin_restore_busy = true
			_refuse_panel_snapshot.call_deferred(editor_ref, panel, original_entry, refusal)

	if panel.is_node_ready():
		apply.call()
	else:
		panel.ready.connect(apply, CONNECT_ONE_SHOT)


static func _refuse_panel_snapshot(editor_ref: WeakRef, panel: Control, entry: Dictionary, reason: String) -> void:
	var editor: Editor = _editor_from_ref(editor_ref)
	if not is_instance_valid(editor) or editor.is_queued_for_deletion():
		return
	editor.plugin_restore_busy = false
	if is_instance_valid(panel) and editor.plugin_scene_root == panel:
		_show_plugin_placeholder(editor, entry, reason)


## Return a PluginDefinition for the given plugin_id, or null.
## Delegates to the static variant so it can be called from the instance context too.
func _get_plugin_def(plugin_id: String) -> PluginDefinition:
	return _get_plugin_def_static(plugin_id)


## Return a PluginDefinition for the given plugin_id via the singleton's plugin_manager.
## Null-safe at every step — returns null when the plugin system is not initialised.
static func _get_plugin_def_static(plugin_id: String) -> PluginDefinition:
	var pm = SingletonObject.get("plugin_manager") if "plugin_manager" in SingletonObject else null
	if pm == null:
		return null
	var db = pm.get_db()
	if db == null:
		return null
	return db.get_by_id(plugin_id)


## Return the live MCPServerConnection for a plugin, or null.
func _get_plugin_connection(plugin_id: String) -> MCPServerConnection:
	return _get_plugin_connection_static(plugin_id)


## Return the live MCPServerConnection for a plugin, or null.
## Only returns non-null when the plugin is in RUNNING state.
static func _get_plugin_connection_static(plugin_id: String) -> MCPServerConnection:
	var pm = SingletonObject.get("plugin_manager") if "plugin_manager" in SingletonObject else null
	if pm == null:
		return null
	var db = pm.get_db()
	if db == null:
		return null
	var def: PluginDefinition = db.get_by_id(plugin_id)
	if def == null or def.state != PluginDefinition.State.RUNNING:
		return null
	return pm.get_connection(plugin_id)


func clear_editor_tabs():
	for editor in editor_pane.get_open_editors():
		editor.queue_free()


func _on_open_files(files: PackedStringArray):
	for filename in files:
		await open_file(filename, PluginReadiness.OpenIntent.FILE_MENU)
	SingletonObject.save_state(false)


# func create_editor(node_type: node, name: String):
# 	var new_control = node_type.new()
# 	new_control.size_flags_horizontal = Control.SIZE_EXPAND_FILL
# 	new_control.size_flags_vertical = Control.SIZE_EXPAND_FILL

# 	editor_pane.add(new_control, name)


func open_file(filename: String, intent: PluginReadiness.OpenIntent = PluginReadiness.OpenIntent.NONE) -> void:
	## Delegate all type-resolution and editor-creation to the singleton helper
	## open_file_at_path(), which is also called by the minerva_open_file MCP tool.
	## This keeps the dispatch logic in a single place (design §7.3).
	if PluginEditorRegistry.is_spreadsheet_extension("." + filename.get_extension()):
		await SingletonObject.request_spreadsheet_gui("open", {"path": filename}, intent)
		return
	var opened: Dictionary
	if ImageViewer.supports_path(filename):
		opened = await SingletonObject.open_image_interactively(filename)
	else:
		opened = await SingletonObject.open_file_when_ready(filename, "open", null, intent)
	if not opened.get("ok", false):
		var message: String = opened.get("message", ", ".join(PackedStringArray(opened.get("errors", []))))
		SingletonObject.create_toast_notification(message, ToastNotification.Type.WARNING)


func _on_h_button_pressed():
	if not editor_pane: return

	editor_pane.toggle_horizontal_split()


func _on_v_button_pressed():
	if not editor_pane: return

	editor_pane.toggle_vertical_split()


func _on_new_line_button_pressed() -> void:
	var current_tab = %EditorPane.Tabs.get_current_tab_control()
	if current_tab:
		if current_tab.get_class() == "ScrollContainer":
			current_tab.get_node("NoteEditor").add_new_line()
		else:
			current_tab.add_new_line()
	SingletonObject.UpdateUnsavedTabIcon.emit()


func _on_back_space_button_pressed() -> void:
	var current_tab = %EditorPane.Tabs.get_current_tab_control()
	if current_tab:
		if current_tab.get_class() == "ScrollContainer":
			current_tab.get_node("NoteEditor").delete_chars()
		else:
			current_tab.delete_chars()
	SingletonObject.UpdateUnsavedTabIcon.emit()


func _on_clear_button_pressed():
	var current_tab = %EditorPane.Tabs.get_current_tab_control()
	if current_tab:
		if current_tab.get_class() == "ScrollContainer":
			current_tab.get_node("NoteEditor").clear_text()
		else:
			current_tab.clear_text()
	SingletonObject.UpdateUnsavedTabIcon.emit()


func _on_undo_button_pressed():
	var current_tab = %EditorPane.Tabs.get_current_tab_control()
	if current_tab:
		if current_tab.get_class() == "ScrollContainer":
			current_tab.get_node("NoteEditor").undo_action()
		else:
			current_tab.undo_action()
	SingletonObject.UpdateUnsavedTabIcon.emit()


func _on_redo_button_pressed():
	var current_tab = %EditorPane.Tabs.get_current_tab_control()
	if current_tab:
		if current_tab.get_class() == "ScrollContainer":
			current_tab.get_node("NoteEditor").redo_action()
		else:
			current_tab.redo_action()
	SingletonObject.UpdateUnsavedTabIcon.emit()


func _on_add_file_editor_pressed() -> void:
	## Show a popup menu of all registered creatable items near the mouse cursor.
	var items := SingletonObject.creatable_item_registry.get_items_alphabetical()
	if items.is_empty():
		return

	var popup := PopupMenu.new()
	add_child(popup)
	for item in items:
		if item.icon:
			popup.add_icon_item(item.icon, item.display_name)
		else:
			popup.add_item(item.display_name)
		popup.set_item_metadata(popup.item_count - 1, item.id)

	popup.index_pressed.connect(func(index: int) -> void:
		if index < 0 or index >= popup.item_count:
			return
		var item_id := str(popup.get_item_metadata(index))
		var current_item = SingletonObject.creatable_item_registry.get_item(item_id)
		# A plugin may unregister while its popup is open. Resolve the stable ID
		# at click time so another item can never inherit the stale row's action.
		if current_item != null:
			current_item.create_callback.call()
	)
	popup.popup_hide.connect(popup.queue_free)

	var mouse_pos := get_viewport().get_mouse_position()
	popup.popup(Rect2i(int(mouse_pos.x), int(mouse_pos.y), 0, 0))


func _on_add_package_editor_pressed() -> void:
	SingletonObject.editor_container.editor_pane.add(Editor.Type.PACKAGE)


func _on_add_many_new_files_editor_pressed() -> void:
	%ManyNewFilesDialogWindow.popup()

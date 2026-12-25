class_name PluginEditorNotes
extends RefCounted
## Generic snapshot-note operation. The host injects current editor/notes services.

const IMAGE_NOTE_OWNER: StringName = &"minerva_plugin_image_note_owner"

static func create_from_editor(plugin_id: String, args: Dictionary, service_context: Callable,
		context: MCPExecutionContext, image_only: bool = false) -> Dictionary:
	var allowed := ["editor_name", "thread", "title"]
	if image_only:
		allowed.append("uuid")
	for key: Variant in args:
		if key not in allowed or not args[key] is String:
			return PluginErrors.schema_validation_failed(plugin_id, "Expected string arguments: " + ", ".join(allowed))
	var locator: String = str(args.get("editor_name", "")).strip_edges()
	if locator.is_empty():
		return PluginErrors.schema_validation_failed(plugin_id, "editor_name is required")
	if not service_context.is_valid():
		return PluginErrors.backend_error(plugin_id, "Notes services are unavailable")
	var services: Dictionary = service_context.call()
	var broker: Variant = services.get("broker")
	var editors: Array = services.get("editors", [])
	var resolved: Dictionary = PanelServices.resolve(locator, broker, editors, true)
	if not resolved.get("ok", false):
		return PluginErrors.editor_not_found(plugin_id, locator)
	var raw_editor: Variant = resolved.get("editor")
	var editor: Editor = raw_editor if raw_editor is Editor else null
	var panel: Variant = resolved.get("panel")
	if editor == null or resolved.get("plugin_id") != plugin_id or editor.plugin_id != plugin_id:
		return PluginErrors.permission_denied(plugin_id, "Snapshot notes require an editor owned by this plugin")
	var raw_notes: Variant = services.get("notes")
	var notes: NotesContainer = raw_notes if raw_notes is NotesContainer else null
	if not is_instance_valid(notes):
		return PluginErrors.backend_error(plugin_id, "Notes container is unavailable")
	var raw_tabs: Variant = services.get("tabs")
	var tabs: TabContainer = raw_tabs if raw_tabs is TabContainer else null
	if not is_instance_valid(tabs) or editor.get_parent() != tabs:
		return PluginErrors.backend_error(plugin_id, "Editor tabs are unavailable")
	# The existing note hook captures the selected panel's actual viewport.
	var previous: Control = tabs.get_current_tab_control()
	tabs.current_tab = tabs.get_tab_idx_from_control(editor)
	# TabContainer applies child visibility on its next layout pass.
	if previous != editor:
		await tabs.get_tree().process_frame
	var thread: String = str(args.get("thread", "Notes")).strip_edges()
	if thread.is_empty():
		thread = "Notes"
	var title: String = str(args.get("title", ""))
	var note: Note = null
	var image_payload: Variant
	if is_instance_valid(editor) and is_instance_valid(tabs) and editor.get_parent() == tabs and not context.is_stopped():
		if image_only:
			image_payload = await PluginScenePanelHost.invoke_create_note(editor.plugin_scene_root, {
				"kind": "image", "plugin_id": plugin_id, "panel_name": editor.panel_name,
				"tab_title": editor.tab_title,
			})
		else:
			note = await editor._create_plugin_scene_note()
	# Snapshot capture can suspend. Re-resolve ownership before publishing a note.
	var latest: Dictionary = service_context.call() if service_context.is_valid() else {}
	if is_instance_valid(tabs) and is_instance_valid(previous) and latest.get("tabs") == tabs and previous != editor and previous.get_parent() == tabs:
		tabs.current_tab = tabs.get_tab_idx_from_control(previous)
	var latest_editors: Array = latest.get("editors", [])
	var current: Dictionary = PanelServices.resolve(locator, latest.get("broker"), latest_editors, true)
	if context.is_stopped() or not is_instance_valid(editor) or not is_instance_valid(notes) \
			or latest.get("notes") != notes or latest.get("broker") != broker or latest.get("tabs") != tabs \
			or not current.get("ok", false) or current.get("plugin_id") != plugin_id \
			or current.get("editor") != editor or current.get("panel") != panel:
		if is_instance_valid(note):
			note.free()
		return context.stopped_result() if context.is_stopped() else PluginErrors.backend_error(plugin_id, "Editor closed or changed during snapshot capture")
	if image_only:
		return _publish_image(plugin_id, notes, image_payload, str(args.get("uuid", "")), thread, title, editor.tab_title)
	if note == null or note._error:
		if is_instance_valid(note):
			note.free()
		return PluginErrors.backend_error(plugin_id, "Editor could not create a snapshot note")
	if not title.is_empty():
		note.title = title
	notes.find_or_create_tab(thread).add_note(note)
	return PluginErrors.success({"note_uuid": note.uuid, "note_title": note.title, "thread_name": thread,
		"editor_name": editor.tab_title, "snapshot": true})


static func _publish_image(plugin_id: String, notes: NotesContainer, payload: Variant,
		uuid: String, thread: String, title: String, tab_title: String) -> Dictionary:
	var data: Dictionary = payload if payload is Dictionary else {}
	if data.get("kind") != "image":
		return PluginErrors.backend_error(plugin_id, "Editor did not provide an image note")
	var value: Variant = data.get("image")
	var image: Image = value if value is Image else null
	if image == null or image.is_empty():
		return PluginErrors.backend_error(plugin_id, "Editor did not provide a picture")
	var pixels := image.duplicate() as Image
	var existing: Note = SingletonObject.get_registered_object(uuid) as Note if not uuid.is_empty() else null
	if existing != null and notes.is_ancestor_of(existing) and not existing.is_queued_for_deletion() \
			and existing.get_meta(IMAGE_NOTE_OWNER, "") == plugin_id and existing.type == Note.Type.IMAGE:
		var controls := existing.get_controls_container() as NoteImageControls
		if controls != null:
			controls.image = pixels
			return PluginErrors.success({"note_uuid": existing.uuid, "updated": true})
	var note_title := title if not title.is_empty() else str(data.get("title", tab_title))
	var note := Note.create_image_note(note_title, pixels)
	note.set_meta(IMAGE_NOTE_OWNER, plugin_id)
	notes.find_or_create_tab(thread).add_note(note)
	return PluginErrors.success({"note_uuid": note.uuid, "updated": false})

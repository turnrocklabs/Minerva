class_name PluginEditorHandoff
extends RefCounted
## File opening and anonymous document creation share this orchestration owner.
## The host supplies live UI/services; this object owns no global lifecycle.
const PairedWeb := preload("res://Scripts/Services/Plugins/PairedWebPanelHandoff.gd")

var pane: EditorPane
var manager: PluginManager
var registry: PluginEditorRegistry
var scene_broker: PluginScenePanelBroker
var webview_broker: PluginWebviewBroker
var documents: Callable
var open_paired: Callable
var type_name: Callable


func _init(editor_pane: EditorPane, plugin_manager: PluginManager, editor_registry: PluginEditorRegistry,
		broker: PluginScenePanelBroker, document_registry: Callable,
		paired_open: Callable, editor_type_name: Callable, web_broker: PluginWebviewBroker = null) -> void:
	pane = editor_pane
	manager = plugin_manager
	registry = editor_registry
	scene_broker = broker
	webview_broker = web_broker
	documents = document_registry
	open_paired = paired_open
	type_name = editor_type_name


func handoff(action: String, arguments: Dictionary) -> Dictionary:
	if action == "create":
		return create_plugin_editor(arguments)
	if action not in ["open", "import"]:
		return _failure("Unsupported document action: " + action)
	var path: Variant = arguments.get("path", "")
	if not path is String:
		return _failure("path must be a String")
	var requested_path: String = path
	return open_file_at_path(requested_path, action)


func _failure(message: String) -> Dictionary:
	return {"ok": false, "errors": [message]}


func _created(data: Dictionary) -> Dictionary:
	var result := {"ok": true}
	result.merge(data)
	return result


func preview_text(source: Editor) -> Dictionary:
	var claim := registry.resolve_file(source.source_extension()) if registry != null else {}
	if claim.get("panel_kind") != "html" or claim.get("render_mode") != "paired_dsl":
		var preview := EditorPane.request_html_preview(source.code_edit.text,
			"%s · HTML Preview" % source.tab_title, source)
		return {"ok": preview.success}
	if pane == null:
		return _failure("Editor pane is unavailable.")
	if not SingletonObject.web_panel_startup_error.is_empty():
		return _failure(SingletonObject.web_panel_startup_error)
	var owner := str(claim.plugin_id)
	var readiness_error := _provider_error(owner)
	if not readiness_error.is_empty():
		return _failure(readiness_error)
	var database: PluginDB = manager.get_db()
	var document_registry: DocumentRegistry = documents.call()
	var seeded := false
	if not source.file.is_empty():
		var resolved := document_registry.get_or_create_buffer(source.file)
		if not resolved.ok:
			return _failure(str(resolved.error))
		var buffer: DocumentBuffer = resolved.buffer
		var binding_error := PairedWeb.bind_file_source(source, buffer)
		if not binding_error.is_empty():
			return _failure(binding_error)
	elif source.get_document_buffer() == null:
		var minted := document_registry.create_unbacked_buffer(source.code_edit.text, source.tab_title)
		var buffer: DocumentBuffer = minted.buffer
		source.bind_to_buffer_path(buffer.file_path)
		seeded = true
	var mounted := PairedWeb.open_source(pane, database.get_by_id(owner), webview_broker, claim, source)
	if seeded and not mounted.ok:
		source.unbind_document_buffer()
	return mounted


func restore_project_web_panel(source: Editor, link: Dictionary) -> Dictionary:
	var owner := str(link.get("plugin_id", ""))
	var panel_name := str(link.get("panel_name", ""))
	var extension := PluginEditorRegistry.normalize_extension(str(link.get("file_kind", "")))
	if source.file.is_empty():
		var document_registry: DocumentRegistry = documents.call()
		PairedWeb.bind_untitled_source(source, document_registry, extension)
	var database: PluginDB = manager.get_db() if is_instance_valid(manager) else null
	if database == null or database.get_by_id(owner) == null:
		return _failure("The '%s' plugin is missing. Install it in Tools to restore this panel." % owner)
	if not source.file.is_empty() and source.source_extension() != extension:
		return _failure("This file no longer matches the saved panel's file kind.")
	var claim := _project_panel_claim(owner, panel_name, extension)
	if claim.is_empty():
		return _failure("The '%s' plugin no longer claims %s for the '%s' panel." % [owner, extension, panel_name])
	var readiness := PluginReadiness.new(manager, null)
	var admitted := await readiness.admit_file_provider(owner, PluginReadiness.OpenIntent.PROJECT)
	if not is_instance_valid(source) or source.is_queued_for_deletion() or not source.is_inside_tree():
		return _failure("The source tab was closed.")
	if not admitted.ok:
		return _failure(str(admitted.get("message", "The '%s' plugin is unavailable." % owner)))
	claim = _project_panel_claim(owner, panel_name, extension)
	if claim.is_empty() or (not source.file.is_empty() and source.source_extension() != extension):
		return _failure("The document or its panel claim changed while the plugin was starting.")

	if not source.file.is_empty() and source.get_document_buffer() == null:
		var document_registry: DocumentRegistry = documents.call()
		var resolved := document_registry.get_or_create_buffer(source.file)
		if not resolved.ok:
			return _failure(str(resolved.error))
		var buffer: DocumentBuffer = resolved.buffer
		var binding_error := PairedWeb.bind_file_source(source, buffer)
		if not binding_error.is_empty():
			return _failure(binding_error)
	if not SingletonObject.web_panel_startup_error.is_empty():
		return _failure(SingletonObject.web_panel_startup_error)
	return PairedWeb.open_source(pane, database.get_by_id(owner), webview_broker, claim, source)


func _project_panel_claim(owner: String, panel_name: String, extension: String) -> Dictionary:
	if registry == null or extension.is_empty():
		return {}
	var database: PluginDB = manager.get_db()
	var definition := database.get_by_id(owner)
	if definition == null:
		return {}
	var panel := PluginEditorRegistry.editor_item_panel(definition.ui_panels, panel_name)
	var claim := registry.resolve_extension(extension)
	if claim.get("plugin_id") != owner or claim.get("panel_name") != panel_name \
			or claim.get("panel_kind") != "html" or claim.get("render_mode") != "paired_dsl" \
			or panel.get("kind", "html") != "html" or panel.get("render_mode") != "paired_dsl":
		return {}
	for manifest_extension: Variant in panel.get("file_extensions", []):
		if PluginEditorRegistry.normalize_extension(str(manifest_extension)) == extension:
			return claim
	return {}


func _provider_error(owner: String) -> String:
	var status := manager.get_plugin_status(owner) if manager != null else {}
	if not status.get("running", false):
		return "plugin_not_running: " + owner
	if not status.get("ready", false):
		return "provider_not_ready: " + owner + ". " + str(status.get("notice", ""))
	return ""


func open_file_at_path(path: String, action: String = "open") -> Dictionary:
	# --- Path validation ---
	var abs_path: String = path
	if not abs_path.is_absolute_path():
		# Resolve via ProjectSettings as best-effort; warn in response.
		var globalized: String = ProjectSettings.globalize_path(abs_path)
		abs_path = globalized
		push_warning("[open_file_at_path] path was relative; resolved to: %s" % abs_path)

	if not FileAccess.file_exists(abs_path):
		if DirAccess.dir_exists_absolute(abs_path):
			return {"ok": false, "errors": ["not_a_file: %s" % abs_path]}
		return {"ok": false, "errors": ["file_not_found: %s" % abs_path]}

	if pane == null:
		return {"ok": false, "errors": ["editor_pane not available"]}

	var ext: String = "." + abs_path.get_extension().to_lower()
	var native_image: bool = action != "import" and ImageViewer.supports_path(abs_path)
	var panel_info := registry.resolve_file(ext) if registry != null and not native_image else {}
	if panel_info.has("plugin_id"):
		if panel_info.get("panel_kind") == "html" and not SingletonObject.web_panel_startup_error.is_empty():
			return _failure(SingletonObject.web_panel_startup_error)
		var owner := str(panel_info.plugin_id)
		var readiness_error := _provider_error(owner)
		if not readiness_error.is_empty():
			return _failure(readiness_error)
		if action not in panel_info.get("file_actions", ["open", "create"]):
			return _failure("Plugin '%s' does not support '%s' for '%s'" % [owner, action, ext])
		if panel_info.get("panel_kind") == "html":
			var document_registry: DocumentRegistry = documents.call()
			var database: PluginDB = manager.get_db()
			return PairedWeb.open_file(
				pane, document_registry, database.get_by_id(owner), webview_broker, panel_info, abs_path)
	elif action == "import":
		return _failure("no_import_handler_for_extension: " + ext)

	# Reuse a tab only while its actual editor (or shared pair) owns this path.
	var existing_editors: Array[Editor] = pane.get_open_editors()
	if panel_info.get("render_mode") == "paired_dsl":
		# Tab rearrangement/restoration must not change a pair's canonical source.
		# Only reorder this local lookup array, preserving the visible tab order.
		for candidate: Editor in existing_editors:
			if candidate.file == abs_path and candidate.type == Editor.Type.TEXT:
				existing_editors.erase(candidate)
				existing_editors.push_front(candidate)
				break
	for editor: Editor in existing_editors:
		if editor.file == abs_path:
			if native_image and editor.is_graphics_panel():
				continue # An explicit image open still targets the viewer.
			if editor.type == Editor.Type.PLUGIN_SCENE and (editor.plugin_scene_root == null
					or not editor.plugin_scene_root.get_meta("_minerva_plugin_panel_load_ok", false)):
				return _failure("provider_scene_unavailable: use Retry in the existing tab before reopening '%s'" % abs_path)
			var expected_owner := str(panel_info.get("plugin_id", ""))
			if not _matches_file_owner(editor, panel_info, abs_path):
				return _failure("document_owner_changed: close the existing tab before reopening '%s' with '%s'" % [abs_path, expected_owner])
			var kind_name: String = type_name.call(editor.type)
			# Explicit Variant locals so null branches type-check (incompatible ternary).
			var existing_plugin_id: Variant = null
			if not editor.plugin_id.is_empty():
				existing_plugin_id = editor.plugin_id
			var existing_panel_name: Variant = null
			if not editor.panel_name.is_empty():
				existing_panel_name = editor.panel_name
			var selected: Control = pane.Tabs.get_current_tab_control()
			var same_document := false
			if selected is Editor:
				var selected_editor: Editor = selected
				same_document = selected_editor.file == abs_path and _matches_file_owner(selected_editor, panel_info, abs_path)
			if not same_document:
				pane.focus_editor(editor)
			return {
				"ok": true,
				"editor_kind": kind_name,
				"editor_name": editor.tab_title,
				"plugin_id": existing_plugin_id,
				"panel_name": existing_panel_name,
			}

	# --- Extension resolution ---
	var lower: String = abs_path.to_lower()

	var result_editor: Editor = null
	var editor_kind: String = ""
	var p_id: String = ""
	var p_name: String = ""

	if native_image:
		result_editor = pane.add(Editor.Type.IMAGE_VIEWER, abs_path)
		editor_kind = "IMAGE"
	# .minpcb routing removed at cutover 2026-07-07. Until the plugin's legacy
	# .minpcb importer lands (fast-follow), .minpcb falls through to the plugin
	# registry → TEXT fallback (its JSON is readable). The pcb plugin owns .pcbskel.
	elif lower.ends_with(".minkb"):
		result_editor = pane.add(Editor.Type.KANBAN, abs_path)
		editor_kind = "KANBAN"
	else:

		if panel_info.has("plugin_id"):
			p_id = panel_info.get("plugin_id", "")
			p_name = panel_info.get("panel_name", "")
			# DCR 019dfa66 §T5: render_mode "paired_dsl" routes to a paired
			# text-editor + render-panel layout, both sharing the same
			# DocumentBuffer. The text editor is the canonical edit surface;
			# the render panel subscribes via the broker.
			var render_mode: String = panel_info.get("render_mode", "single")
			if render_mode == "paired_dsl":
				result_editor = open_paired.call(abs_path, p_id, p_name, action)
				editor_kind = "PLUGIN_SCENE_PAIRED_DSL"
			else:
				result_editor = pane.add_plugin_scene_editor(p_id, p_name, abs_path, "", action, true)
				editor_kind = "PLUGIN_SCENE"
		else:
			result_editor = pane.add(Editor.Type.TEXT, abs_path)
			editor_kind = "TEXT"

	if result_editor == null:
		return {"ok": false, "errors": ["no_handler_for_extension: %s" % ext]}

	# Explicit Variant locals so null branches type-check (incompatible ternary).
	var plugin_id_out: Variant = null
	if not p_id.is_empty():
		plugin_id_out = p_id
	var panel_name_out: Variant = null
	if not p_name.is_empty():
		panel_name_out = p_name
	return {
		"ok": true,
		"editor_kind": editor_kind,
		"editor_name": result_editor.tab_title,
		"plugin_id": plugin_id_out,
		"panel_name": panel_name_out,
	}



func _matches_file_owner(editor: Editor, claim: Dictionary, path: String) -> bool:
	var owner := str(claim.get("plugin_id", ""))
	var panel := str(claim.get("panel_name", ""))
	if editor.plugin_id == owner and editor.panel_name == panel:
		return true
	if claim.get("render_mode") != "paired_dsl" or editor.type != Editor.Type.TEXT or scene_broker == null:
		return false
	var buffer := editor.get_document_buffer()
	if buffer == null:
		return false
	for sibling: Editor in pane.get_open_editors():
		if sibling.file == path and sibling.plugin_id == owner and sibling.panel_name == panel \
				and scene_broker.get_attached_buffer(owner, sibling.plugin_panel_key) == buffer:
			return true
	return false


func create_plugin_editor(args: Dictionary) -> Dictionary:
	var plugin_id: String = str(args.get("plugin_id", "")).strip_edges()
	var editor_item_id: String = str(args.get("editor_item_id", "")).strip_edges()
	var tab_title: String = str(args.get("tab_title", "")).strip_edges()
	if plugin_id.is_empty() or editor_item_id.is_empty():
		return _failure("plugin_id and editor_item_id are required")

	var pm: PluginManager = manager
	if pm == null:
		return _failure("plugin_manager_not_available")
	var database: PluginDB = pm.get_db()
	var def := database.get_by_id(plugin_id)
	if def == null:
		return _failure("plugin_not_found: %s" % plugin_id)

	var registration_error := registry.registration_error(plugin_id) if registry != null else ""
	if not registration_error.is_empty():
		return _failure(registration_error)

	# Look up the editor_items entry by its declared id.
	var editor_item: Dictionary = {}
	for ei: Dictionary in def.editor_items:
		if ei is Dictionary and str(ei.get("id", "")) == editor_item_id:
			editor_item = ei
			break
	if editor_item.is_empty():
		return _failure("editor_item_not_found: %s" % editor_item_id)

	var panel_name: String = str(editor_item.get("panel", ""))
	if panel_name.is_empty():
		return _failure("editor_item_missing_panel: %s" % editor_item_id)

	# Default tab_title to the editor_items entry's name field if the caller
	# didn't supply one.
	if tab_title.is_empty():
		tab_title = str(editor_item.get("name", editor_item_id))

	var panel := PluginEditorRegistry.editor_item_panel(def.ui_panels, panel_name)
	var panel_kind: String = panel.get("kind", "html")
	var render_mode: String = panel.get("render_mode", "single")

	var editor_pane: EditorPane = pane
	if editor_pane == null:
		return _failure("editor_pane_not_available")

	if panel_kind != "godot_scene" and (panel_kind != "html" or render_mode != "paired_dsl"):
		return _failure("html_panel_anonymous_create_unsupported: kind=%s" % panel_kind)

	var claim := registry.resolve_editor_kind(editor_item_id) if registry != null else {}
	if claim.get("plugin_id") != plugin_id or claim.get("panel_name") != panel_name:
		return _failure("editor_item_not_owned: " + editor_item_id)
	if panel_kind == "html" and not SingletonObject.web_panel_startup_error.is_empty():
		return _failure(SingletonObject.web_panel_startup_error)
	var readiness_error := _provider_error(plugin_id)
	if not readiness_error.is_empty():
		return _failure(readiness_error)
	if "create" not in claim.get("file_actions", ["open", "create"]):
		return _failure("Plugin '%s' does not support 'create'" % plugin_id)
	var picture: Image = null
	var picture_path: String = ""
	if args.has("file_path"):
		var requested: Variant = args["file_path"]
		picture_path = requested if requested is String else ""
		if not picture_path.is_absolute_path() or not FileAccess.file_exists(picture_path):
			return _failure("file_path must name an existing absolute local image file.")
		if panel_kind != "godot_scene" or render_mode == "paired_dsl":
			return _failure("This editor item does not accept a source image.")
		picture = Image.load_from_file(picture_path)
		if picture == null or picture.is_empty():
			return _failure("Could not read the source image.")
	if panel_kind == "html":
		var extension: String = claim.get("source_extension", "")
		var file_claim := registry.resolve_file(extension)
		if file_claim.get("plugin_id") != plugin_id or file_claim.get("panel_name") != panel_name:
			return _failure("Plugin '%s' does not own the source extension '%s'." % [plugin_id, extension])
		var document_registry: DocumentRegistry = documents.call()
		return PairedWeb.create_untitled(editor_pane, document_registry, def, webview_broker,
			file_claim, extension, tab_title)

	# paired_dsl panels (e.g. cad) expect a sibling TEXT editor sharing a
	# DocumentBuffer with the render panel. The file-open path
	# (SingletonObject._open_paired_dsl) handles this for path-bound .mcad —
	# the anonymous-create path mirrors that shape using an unbacked buffer
	# (DocumentRegistry mints a synthetic identity that survives Save-As).
	if render_mode == "paired_dsl":
		var document_registry: DocumentRegistry = documents.call()
		var unbacked_r := document_registry.create_unbacked_buffer()
		if not unbacked_r.ok:
			return _failure("unbacked_buffer_creation_failed: %s" % unbacked_r.get("error", "?"))
		var unbacked_buf: DocumentBuffer = unbacked_r.buffer
		var unbacked_path: String = unbacked_buf.file_path

		# Text editor: anonymous (no `file`), bind to unbacked buffer manually.
		# Distinct title from the render tab — when both share the same name,
		# find_editor_by_name returns whichever is first in the list, breaking
		# minerva_doc_write's resolver: it picks the TEXT editor and skips the
		# PLUGIN_SCENE branch where invoke_apply_sync lives, so doc_write reply
		# arrives without last_eval. F2's buffer routing keeps both tabs in sync
		# via the shared DocumentBuffer regardless of which name the agent uses.
		var text_tab: String = "%s (source)" % tab_title
		var text_editor: Editor = editor_pane.add(Editor.Type.TEXT, null, text_tab)
		if text_editor == null:
			return _failure("text_editor_creation_failed")
		text_editor.bind_to_buffer_path(unbacked_path)

		# Render editor: anonymous plugin scene, broker attaches the unbacked
		# buffer so text_changed signals from the TEXT editor flow to the panel
		# via the substrate-reserved attach_buffer / text_changed channels.
		var render_editor: Editor = editor_pane.add_plugin_scene_editor(plugin_id, panel_name, null, tab_title, "create", true)
		if render_editor == null:
			text_editor.free()
			return _failure("render_editor_creation_failed")
		var broker: PluginScenePanelBroker = scene_broker
		if broker != null:
			broker.attach_buffer_to_panel(plugin_id, render_editor.plugin_panel_key, unbacked_buf)
		else:
			push_warning("[minerva_create_plugin_editor] plugin_scene_panel_broker missing; text_changed will not flow to render panel")

		return _created({
			"editor_name": str(render_editor.tab_title),
			"text_editor_name": str(text_editor.tab_title),
			"plugin_id": plugin_id,
			"panel_name": panel_name,
			"panel_kind": panel_kind,
			"render_mode": render_mode,
			"buffer_path": unbacked_path,
		})

	# Non-paired_dsl (single-render) anonymous panel: same as before.
	var previous: Control = editor_pane.Tabs.get_current_tab_control()
	var editor: Editor = editor_pane.add_plugin_scene_editor(plugin_id, panel_name, null, tab_title, "create", true)
	if editor == null:
		return _failure("editor_creation_failed")
	if picture != null:
		if not PluginScenePanelHost.open_image(editor.plugin_scene_root, picture, picture_path.get_file()):
			editor.get_parent().remove_child(editor)
			editor.queue_free()
			if is_instance_valid(previous) and previous.get_parent() == editor_pane.Tabs:
				editor_pane.Tabs.current_tab = editor_pane.Tabs.get_tab_idx_from_control(previous)
			return _failure("This editor could not accept the source image.")
		editor.file = picture_path
		editor.file_saved_in_disc = true
		editor_pane.Tabs.set_tab_tooltip(editor_pane.Tabs.get_tab_idx_from_control(editor), picture_path)
	return _created({
		"editor_name": str(editor.tab_title),
		"plugin_id": plugin_id,
		"panel_name": panel_name,
		"panel_kind": panel_kind,
		"render_mode": render_mode,
	}.merged(DocumentIdentity.describe(editor, scene_broker)))

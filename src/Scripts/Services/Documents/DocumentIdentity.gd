class_name DocumentIdentity extends RefCounted
## Handles identify live objects, not mutable titles or persisted files.
## Re-enumerate after close/reopen or session restore; paths remain durable locators.
static var _session: String = Crypto.new().generate_random_bytes(16).hex_encode()

static func handle(object: Object, kind: String) -> String:
	return "%s:%s:%d" % [kind, _session, object.get_instance_id()]

static func buffer_for(editor: Object, broker: Object = null) -> DocumentBuffer:
	if editor.has_method("get_document_buffer"):
		var buffer: DocumentBuffer = editor.get_document_buffer()
		if buffer != null:
			return buffer
	if broker != null and "plugin_id" in editor and "plugin_panel_key" in editor:
		return broker.get_attached_buffer(str(editor.plugin_id), str(editor.plugin_panel_key))
	return null

static func describe(editor: Object, broker: Object = null) -> Dictionary:
	var buffer := buffer_for(editor, broker)
	return {"view_id": handle(editor, "view"),
		"document_id": buffer.document_id if buffer != null else handle(editor, "document"),
		"identity_lifetime": "live_document"}


## Document operations are advertised from the canonical document, not merely
## the selected tab. A paired CAD text/render view still names one structured
## document and therefore uses whole-document writes.
static func owning_plugin_view(editor: Object, broker: Object = null,
		open_editors: Array = [], canonical_buffer: DocumentBuffer = null) -> Object:
	if editor != null and is_instance_valid(editor) and "type" in editor \
			and int(editor.type) == Editor.Type.PLUGIN_SCENE:
		return editor
	var buffer := canonical_buffer
	if buffer == null and editor != null:
		buffer = buffer_for(editor, broker)
	if buffer == null:
		return null
	var matches: Array[Object] = []
	for candidate: Object in open_editors:
		if is_instance_valid(candidate) and "type" in candidate \
				and int(candidate.type) == Editor.Type.PLUGIN_SCENE \
				and buffer_for(candidate, broker) == buffer:
			matches.append(candidate)
	return matches[0] if matches.size() == 1 else null


static func operation_profile(editor: Object, broker: Object = null,
		open_editors: Array = [], canonical_buffer: DocumentBuffer = null) -> Dictionary:
	var buffer := canonical_buffer
	if buffer == null and editor != null:
		buffer = buffer_for(editor, broker)
	var plugin_view := owning_plugin_view(editor, broker, open_editors, buffer)
	var structured_plugin := ""
	if plugin_view != null:
		structured_plugin = str(plugin_view.plugin_id) \
			if "plugin_id" in plugin_view and not str(plugin_view.plugin_id).is_empty() \
			else "plugin"
	var operations: Array[String] = ["minerva_doc_read", "minerva_doc_write"]
	if structured_plugin.is_empty():
		operations.append("minerva_doc_edit")
	var save_supported := plugin_view == null or not "plugin_save_mode" in plugin_view \
		or str(plugin_view.plugin_save_mode) == "host_owned"
	if save_supported:
		operations.append("minerva_doc_save")
	var profile := {"supported_operations": operations}
	if plugin_view != null and "plugin_write_guidance" in plugin_view:
		var guidance := str(plugin_view.get("plugin_write_guidance"))
		if not guidance.is_empty():
			profile["write_guidance"] = guidance
	return profile

## Explicit handles never fall back to titles. A document can have several
## views; only the operation's plugin filter or an explicit view can select one.
static func resolve(args: Dictionary, editors: Array, broker: Object = null,
		plugin_id: String = "") -> Dictionary:
	var document_id := str(args.get("document_id", ""))
	var view_id := str(args.get("view_id", ""))
	if document_id.is_empty() and view_id.is_empty():
		return {"ok": false, "error": "document_id or view_id is required"}
	var matches: Array[Dictionary] = []
	for editor: Object in editors:
		if not is_instance_valid(editor):
			continue
		var identity := describe(editor, broker)
		if not document_id.is_empty() and identity.document_id != document_id:
			continue
		if not view_id.is_empty() and identity.view_id != view_id:
			continue
		var target := editor
		if not plugin_id.is_empty() and (not "plugin_id" in target \
				or str(target.plugin_id) != plugin_id):
			target = owning_plugin_view(editor, broker, editors,
				buffer_for(editor, broker))
		if target == null or (not plugin_id.is_empty() \
				and (not "plugin_id" in target or str(target.plugin_id) != plugin_id)):
			continue
		var target_identity := describe(target, broker)
		var already_added := false
		for match: Dictionary in matches:
			if match.editor == target:
				already_added = true
				break
		if not already_added:
			matches.append({"editor": target, "identity": target_identity})
	if matches.size() == 1:
		return {"ok": true, "editor": matches[0].editor, "identity": matches[0].identity}
	var candidates: Array = []
	for candidate in matches:
		candidates.append(candidate.identity)
	return {"ok": false, "error": "ambiguous_document_view" if matches.size() > 1 else "document_view_not_found",
		"candidates": candidates}

## Only select HTML views here. Native scene aliases remain with their
## existing resolver, including a native tab sharing an HTML tab's title.
static func resolve_html_panel(args: Dictionary, editors: Array[Editor],
		broker: Object = null) -> Dictionary:
	var title := str(args.get("editor_name", ""))
	var view_id := str(args.get("view_id", ""))
	var document_id := str(args.get("document_id", ""))
	var by_handle := not view_id.is_empty() or not document_id.is_empty()
	if by_handle and not title.is_empty():
		return {}
	if not by_handle and title.is_empty():
		return {}
	var matches: Array[Editor] = []
	var webviews: Array[Editor] = []
	for editor: Editor in editors:
		if not is_instance_valid(editor):
			continue
		if by_handle:
			if not view_id.is_empty() and handle(editor, "view") != view_id:
				continue
			if not document_id.is_empty() and str(describe(editor, broker).document_id) != document_id:
				continue
		elif editor.tab_title != title and editor.plugin_panel_key != title:
			continue
		if editor.type == Editor.Type.PLUGIN_SCENE:
			return {}
		matches.append(editor)
		var page: CefWebViewEditor = editor.webview_editor
		if is_instance_valid(page) and not page.plugin_id.is_empty():
			webviews.append(editor)
	if webviews.is_empty():
		return {}
	if webviews.size() > 1 or (not by_handle and matches.size() > 1):
		return {"error_result": {"success": false, "error_code": "ambiguous_document_view",
			"error_message": "Several views match. Use the HTML panel's view_id from minerva_list_editors."}}
	return {"editor": webviews[0]}


## The host resolves an omitted locator before dispatch when one panel can run the tool.
static func panel_schema(schema: Dictionary) -> Dictionary:
	var result := schema.duplicate(true)
	var properties: Dictionary = result.get("properties", {})
	if not properties.has("editor_name"):
		properties["editor_name"] = {"type": "string"}
	if properties["editor_name"] is Dictionary:
		properties["editor_name"]["description"] = "Open tab name. Omit all locators when exactly one panel can run the tool."
	properties["document_id"] = {"type": "string", "description": "Live document handle from minerva_list_editors. Selects this plugin's unique view."}
	properties["view_id"] = {"type": "string", "description": "Live view handle from minerva_list_editors; stable through tab rename."}
	result["properties"] = properties
	var required: Array = result.get("required", [])
	required.erase("editor_name")
	required.erase("document_id")
	required.erase("view_id")
	return result

extends RefCounted
## Mounts or focuses a claimed HTML renderer beside its canonical text editor.


static func open_file(pane: EditorPane, documents: DocumentRegistry, def: PluginDefinition,
		broker: PluginWebviewBroker, claim: Dictionary, path: String) -> Dictionary:
	var resolved := documents.get_or_create_buffer(path)
	if not resolved.ok:
		return {"ok": false, "errors": [str(resolved.error)]}
	var buffer: DocumentBuffer = resolved.buffer
	var source: Editor
	for editor: Editor in pane.get_open_editors():
		if editor.is_queued_for_deletion():
			continue
		if editor.file == buffer.file_path and editor.type != Editor.Type.TEXT:
			return {"ok": false, "errors": ["Close the existing editor before opening this file with another plugin."]}
		if editor.type == Editor.Type.TEXT and editor.get_document_buffer() == buffer:
			source = editor
	if source == null:
		source = pane.add(Editor.Type.TEXT, buffer.file_path)
	if source == null or source.type != Editor.Type.TEXT:
		return {"ok": false, "errors": ["Could not bind the source text tab for %s." % path]}
	var binding_error := bind_file_source(source, buffer)
	if not binding_error.is_empty():
		return {"ok": false, "errors": [binding_error]}
	var result := open_source(pane, def, broker, claim, source)
	result.erase("renderer_name")
	return result


## A restored text tab can still hold edits and undo history after leaving the tree.
static func bind_file_source(source: Editor, buffer: DocumentBuffer) -> String:
	if source.get_document_buffer() == buffer:
		return ""
	if source.code_edit.text != buffer.text:
		return ("The tab's text differs from the current document for %s. " +
			"Save the tab under another name or close and reopen the file, then preview.") % buffer.file_path
	source.unbind_document_buffer()
	source.bind_to_buffer_path(buffer.file_path)
	if source.get_document_buffer() != buffer:
		return "Could not bind the source text tab for %s." % buffer.file_path
	return ""


static func bind_untitled_source(source: Editor, documents: DocumentRegistry, extension: String) -> void:
	source.declared_source_extension = extension
	if source.get_document_buffer() != null:
		return
	var buffer: DocumentBuffer = documents.create_unbacked_buffer(source.code_edit.text, source.tab_title).buffer
	source.bind_to_buffer_path(buffer.file_path)
	if not source.is_content_saved():
		buffer.mark_dirty()


static func create_untitled(pane: EditorPane, documents: DocumentRegistry, def: PluginDefinition,
		broker: PluginWebviewBroker, claim: Dictionary, extension: String, title: String) -> Dictionary:
	var previous_focus := pane.get_viewport().gui_get_focus_owner()
	var source := pane.add(Editor.Type.TEXT, null, "%s (source)" % title)
	if source == null:
		return {"ok": false, "errors": ["Could not create the source text tab."]}
	bind_untitled_source(source, documents, extension)
	var buffer := source.get_document_buffer()
	var mounted := open_source(pane, def, broker, claim, source, title)
	if not mounted.ok:
		source.queue_free()
		return mounted
	if is_instance_valid(previous_focus) and previous_focus.is_visible_in_tree():
		previous_focus.grab_focus()
	return {
		"ok": true, "editor_name": mounted.renderer_name, "text_editor_name": source.tab_title,
		"plugin_id": claim.plugin_id, "panel_name": claim.panel_name,
		"panel_kind": "html", "render_mode": "paired_dsl", "buffer_path": buffer.file_path,
	}


static func open_source(pane: EditorPane, def: PluginDefinition, broker: PluginWebviewBroker,
		claim: Dictionary, source: Editor, title: String = "") -> Dictionary:
	var startup_error := SingletonObject.web_panel_startup_error
	if not startup_error.is_empty():
		return {"ok": false, "errors": [startup_error]}
	var source_tabs := source.get_parent() as TabContainer
	if source_tabs == null:
		return {"ok": false, "errors": ["The source editor is not in an editor tab strip."]}
	var buffer := source.get_document_buffer()
	var plugin_id := str(claim.plugin_id)
	var panel_name := str(claim.panel_name)
	for editor: Editor in EditorPane.editors_in_tab_container(source_tabs):
		if editor.is_queued_for_deletion() or not editor.is_paired_web_view() or editor.get_document_buffer() != buffer:
			continue
		if editor.paired_web_source() != source:
			continue
		if editor.plugin_id != plugin_id or editor.panel_name != panel_name:
			return {"ok": false, "errors": ["Close the existing preview before opening it with another plugin."]}
		pane.focus_editor(editor)
		return _opened(source, editor)

	var html := PluginWebviewBroker.read_manifest_html_panel(def, panel_name)
	if broker != null and not html.is_empty():
		broker.register_plugin_panel(plugin_id, panel_name)
		if title.is_empty():
			title = "%s · %s" % [source.tab_title, panel_name]
		var renderer := pane.add_plugin_panel_editor(plugin_id, panel_name, html, title, broker, source, true)
		var view: CefWebViewEditor = renderer.webview_editor if renderer != null else null
		if view != null and view.has_loaded_document():
			return _opened(source, renderer)
		if renderer != null:
			renderer.queue_free()
	pane.focus_editor(source)
	var reason := "embedded browser could not load the document"
	if html.is_empty():
		reason = "the manifest's HTML entry is unavailable or empty"
	elif broker == null:
		reason = "the plugin webview broker is unavailable"
	return {"ok": false, "errors": ["Could not open paired HTML panel '%s' (%s)." % [panel_name, reason]]}


static func _opened(source: Editor, renderer: Editor) -> Dictionary:
	source.project_web_panel_link = {}
	if source.project_web_panel_placeholder != null:
		var placeholder: Editor = source.project_web_panel_placeholder.get_ref()
		source.project_web_panel_placeholder = null
		if is_instance_valid(placeholder):
			placeholder.queue_free()
	return {
		"ok": true, "editor_kind": "PLUGIN_HTML_PAIRED_DSL", "editor_name": source.tab_title,
		"renderer_name": renderer.tab_title, "plugin_id": renderer.plugin_id, "panel_name": renderer.panel_name,
	}

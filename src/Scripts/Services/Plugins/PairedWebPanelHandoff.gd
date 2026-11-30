extends RefCounted
## Mounts a claimed file's HTML renderer beside its canonical text editor.


static func open_file(pane: EditorPane, documents: DocumentRegistry, def: PluginDefinition,
		broker: PluginWebviewBroker, claim: Dictionary, path: String) -> Dictionary:
	var resolved := documents.get_or_create_buffer(path)
	if not resolved.ok:
		return {"ok": false, "errors": [str(resolved.error)]}
	var buffer: DocumentBuffer = resolved.buffer
	var plugin_id := str(claim.plugin_id)
	var panel_name := str(claim.panel_name)
	var source: Editor
	for editor: Editor in pane.get_open_editors():
		if editor.file == buffer.file_path and editor.type != Editor.Type.TEXT:
			return {"ok": false, "errors": ["Close the existing editor before opening this file with another plugin."]}
		if editor.get_document_buffer() != buffer or editor.is_queued_for_deletion():
			continue
		if editor.type == Editor.Type.TEXT:
			source = editor
		elif editor.is_paired_web_view():
			if editor.plugin_id != plugin_id or editor.panel_name != panel_name:
				return {"ok": false, "errors": ["Close the existing preview before opening it with another plugin."]}
			var origin := editor.paired_web_source()
			if origin != null:
				pane.focus_editor(editor)
				return _opened(origin, plugin_id, panel_name)
	if source == null:
		source = pane.add(Editor.Type.TEXT, buffer.file_path)
	if source == null or source.type != Editor.Type.TEXT or source.get_document_buffer() != buffer:
		return {"ok": false, "errors": ["Could not bind the source text tab for %s." % path]}
	var html := _read_panel(def, panel_name)
	if broker != null and not html.is_empty():
		broker.register_plugin_panel(plugin_id, panel_name)
		var title := "%s · %s" % [source.tab_title, panel_name]
		var renderer := pane.add_plugin_panel_editor(plugin_id, panel_name, html, title, broker, source)
		var view := renderer.webview_editor as CefWebViewEditor if renderer != null else null
		if view != null and view.has_loaded_document():
			return _opened(source, plugin_id, panel_name)
		if renderer != null:
			renderer.queue_free()
	pane.focus_editor(source)
	var reason := "embedded browser could not load the document"
	if html.is_empty():
		reason = "the manifest's HTML entry is unavailable or empty"
	elif broker == null:
		reason = "the plugin webview broker is unavailable"
	return {"ok": false, "errors": ["Could not open paired HTML panel '%s' (%s). The source tab is still open." % [panel_name, reason]]}


static func _read_panel(def: PluginDefinition, panel_name: String) -> String:
	if def == null:
		return ""
	for panel: Dictionary in def.ui_panels:
		if panel.get("name") != panel_name or panel.get("kind") != "html":
			continue
		var entry := str(panel.get("entry", ""))
		var path := PluginScenePanelHost._resolve_plugin_relative_path(def.data_directory, entry)
		if path.is_empty():
			return ""
		if not FileAccess.file_exists(path) and entry == "ui/%s.html" % panel_name:
			path = def.data_directory.path_join("ui/panel.html")
		return FileAccess.get_file_as_string(path) if FileAccess.file_exists(path) else ""
	return ""


static func _opened(source: Editor, plugin_id: String, panel_name: String) -> Dictionary:
	return {
		"ok": true, "editor_kind": "PLUGIN_HTML_PAIRED_DSL", "editor_name": source.tab_title,
		"plugin_id": plugin_id, "panel_name": panel_name,
	}

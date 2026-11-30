extends SceneTree
## M-1b. Drive the real bridge admission without launching a browser.

const WebView = preload("res://Scripts/UI/Controls/WebViewEditor/CefWebViewEditor.gd")
const Lifetime = preload("res://Scripts/UI/Controls/WebViewEditor/WebDocumentLifetime.gd")
const Fixture := "res://test/fixtures/paired_web_plugin/manifest.json"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var definition := PluginDefinition.from_manifest(Fixture)
	if definition == null:
		printerr("FAIL: could not load the paired HTML fixture")
		quit(1)
		return
	var registry := PluginEditorRegistry.new()
	var warnings := registry.register_plugin(definition)
	var claim := registry.resolve_file(".webpairtest")
	if not warnings.is_empty() or claim.get("panel_kind") != "html":
		printerr("FAIL: fixture did not register its paired HTML claim")
		quit(1)
		return
	var broker := PluginWebviewBroker.new()
	broker.register_plugin_panel(definition.id, claim.panel_name)
	var tabs := TabContainer.new()
	root.add_child(tabs)
	var first := DocumentBuffer.new("/m1a-first.webpairtest", "first")
	var other := DocumentBuffer.new("/m1a-other.webpairtest", "other")
	var view := _add_pair(tabs, first, definition.id, claim.panel_name, broker)
	var other_view := _add_pair(tabs, other, definition.id, claim.panel_name, broker)
	tabs.current_tab = tabs.get_tab_idx_from_control(other_view)
	var before := first.version
	await _send_edit(view, "one page edit", before, "edit")
	var isolated := first.text == "one page edit" and first.version == before + 1 \
		and other.text == "other" and other.version == 0 and tabs.get_current_tab_control() == other_view
	await _send_edit(view, "different stale text", before, "stale")
	var refused := first.text == "one page edit" and first.version == before + 1 \
		and other.text == "other" and other.version == 0
	if not isolated or not refused:
		printerr("FAIL: isolated edit=%s, stale edit refused=%s" % [isolated, refused])
	for web_view: WebView in [view, other_view]:
		web_view._document.dispose()
	tabs.free()
	quit(0 if isolated and refused else 1)


func _add_pair(tabs: TabContainer, buffer: DocumentBuffer, plugin_id: String,
		panel_name: String, broker: PluginWebviewBroker) -> WebView:
	var source := Control.new()
	tabs.add_child(source)
	var view := WebView.new()
	tabs.add_child(view)
	view.configure_plugin_panel(plugin_id, panel_name, broker)
	view.bind_paired_source(source, buffer, func(_redo: bool) -> void: pass)
	view._document_generation = 1
	view._document = Lifetime.create("__MINERVA_DOCUMENT_CAPABILITY__", 1)
	return view


func _send_edit(view: WebView, text: String, version: int, id: String) -> void:
	var frame := JSON.stringify({"capability": view._document.capability, "id": id,
		"type": "minerva.document.edit", "payload": {"text": text, "version": version}})
	await view._validate_and_dispatch_ipc(frame, view._document_generation)

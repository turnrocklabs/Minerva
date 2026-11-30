extends SceneTree
## M-1b. Drive the real bridge admission without launching a browser.

const FIXTURE := "res://test/fixtures/paired_web_plugin/manifest.json"


func _initialize() -> void:
	create_timer(45.0).timeout.connect(func() -> void:
		printerr("FAIL: paired page edit stalled")
		quit(1))
	_run.call_deferred()


func _run() -> void:
	await process_frame
	# Load the host scripts once the test runner's autoloads exist.
	var definition = load("res://Scripts/Services/Plugins/PluginDefinition.gd").from_manifest(FIXTURE)
	if definition == null:
		printerr("FAIL: could not load the paired HTML fixture")
		quit(1)
		return
	var registry = load("res://Scripts/Services/Plugins/PluginEditorRegistry.gd").new()
	var warnings: Array[String] = registry.register_plugin(definition)
	var claim: Dictionary = registry.resolve_file(".webpairtest")
	if not warnings.is_empty() or claim.get("panel_kind") != "html":
		printerr("FAIL: fixture did not register its paired HTML claim")
		quit(1)
		return
	var broker = load("res://Scripts/Services/Plugins/PluginWebviewBroker.gd").new()
	broker.register_plugin_panel(definition.id, claim.panel_name)
	var tabs := TabContainer.new()
	root.add_child(tabs)
	var buffer_script: GDScript = load("res://Scripts/Services/Documents/DocumentBuffer.gd")
	var first = buffer_script.new("/m1a-first.webpairtest", "first")
	var other = buffer_script.new("/m1a-other.webpairtest", "other")
	var view := _add_pair(tabs, first, definition.id, claim.panel_name, broker)
	var other_view := _add_pair(tabs, other, definition.id, claim.panel_name, broker)
	tabs.current_tab = tabs.get_tab_idx_from_control(other_view)
	var before: int = first.version
	await _send_edit(view, "one page edit", before, "edit")
	var isolated: bool = first.text == "one page edit" and first.version == before + 1 \
		and other.text == "other" and other.version == 0 and tabs.get_current_tab_control() == other_view
	await _send_edit(view, "different stale text", before, "stale")
	var refused: bool = first.text == "one page edit" and first.version == before + 1 \
		and other.text == "other" and other.version == 0
	if not isolated or not refused:
		printerr("FAIL: isolated edit=%s, stale edit refused=%s" % [isolated, refused])
	for web_view: Control in [view, other_view]:
		web_view._document.dispose()
	tabs.free()
	quit(0 if isolated and refused else 1)


func _add_pair(tabs: TabContainer, buffer: RefCounted, plugin_id: String,
		panel_name: String, broker: RefCounted) -> Control:
	var source := Control.new()
	tabs.add_child(source)
	var view: Control = load("res://Scripts/UI/Controls/WebViewEditor/CefWebViewEditor.gd").new()
	tabs.add_child(view)
	view.configure_plugin_panel(plugin_id, panel_name, broker)
	view.bind_paired_source(source, buffer, func(_redo: bool) -> void: pass)
	view._document_generation = 1
	view._document = load("res://Scripts/UI/Controls/WebViewEditor/WebDocumentLifetime.gd").create(
		"__MINERVA_DOCUMENT_CAPABILITY__", 1)
	return view


func _send_edit(view: Control, text: String, version: int, id: String) -> void:
	var frame := JSON.stringify({"capability": view._document.capability, "id": id,
		"type": "minerva.document.edit", "payload": {"text": text, "version": version}})
	await view._validate_and_dispatch_ipc(frame, view._document_generation)

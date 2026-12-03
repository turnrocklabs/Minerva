extends SceneTree
## One rewrite round trip on a large paired buffer, without page-supplied text.

const FIXTURE := "res://test/fixtures/paired_document_roundtrip/"
const PANEL := "Paired Document"
const MESSAGE := "paired_document.rewrite"
const SAVED := "Saved outline\n"

var _failures := 0


func _initialize() -> void:
	create_timer(45.0).timeout.connect(func() -> void:
		printerr("FAIL: paired document roundtrip stalled")
		quit(1))
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var definition = load("res://Scripts/Services/Plugins/PluginDefinition.gd").from_manifest(
		FIXTURE + "manifest.json")
	if not _check(definition != null, "fixture manifest loads through the host reader"):
		quit(1)
		return
	definition.state = PluginDefinition.State.RUNNING
	var plugin_id: String = definition.id
	var manager = load("res://Scripts/Services/Plugins/PluginManager.gd").new()
	var db = load("res://Scripts/Services/Plugins/PluginDB.gd").new()
	db._plugins[plugin_id] = definition
	manager._db = db

	var connection = load("res://Scripts/Services/MCP/MCPServerConnection.gd").new(plugin_id)
	connection.configure_stdio("python3", [ProjectSettings.globalize_path(FIXTURE + "backend.py")])
	if _check(await connection.connect_to_server() == OK, "real stdio backend connected"):
		manager._runtime[plugin_id] = {"connection": connection}
		var broker = load("res://Scripts/Services/Plugins/PluginWebviewBroker.gd").new(manager)
		broker.register_plugin_panel(plugin_id, PANEL)
		await _rewrite(broker, plugin_id)

	connection.disconnect_from_server()
	manager._runtime.clear()
	manager.free()
	quit(0 if _failures == 0 else 1)


func _rewrite(broker: RefCounted, plugin_id: String) -> void:
	var saved_path := "user://paired-document-roundtrip.webpairtest"
	var file := FileAccess.open(saved_path, FileAccess.WRITE)
	if not _check(file != null, "saved fixture file opened"):
		return
	file.store_string(SAVED)
	file.close()
	var buffer: RefCounted = load("res://Scripts/Services/Documents/DocumentBuffer.gd").new(
		saved_path, FileAccess.get_file_as_string(saved_path))
	var unsaved := "Page not yet saved ☃\n".repeat(9000)
	buffer.apply_edit(unsaved)
	var before: int = buffer.version
	var byte_length := unsaved.to_utf8_buffer().size()
	_check(buffer.dirty and byte_length > 200000 and byte_length < 220000
		and FileAccess.get_file_as_string(saved_path) == SAVED, "about 200 KB is live and unsaved")

	var source := Control.new()
	root.add_child(source)
	var document: RefCounted = load("res://Scripts/UI/Controls/WebViewEditor/PairedWebDocument.gd").new(
		source, buffer, Callable())
	var reply: RefCounted = await broker.handle_page_ipc_message(
		PANEL, MESSAGE, {"intent": "rewrite"}, null, plugin_id, document)
	var payload: Dictionary = reply.payload
	var result: Dictionary = payload.get("result", {})
	_check(payload.get("success") == true, "small page request returns a backend result")
	_check(result.get("digest") == unsaved.sha256_text() and result.get("length") == byte_length
		and result.get("version") == before, "backend received the exact UTF-8 live buffer and version")
	_check(result.get("document_id") == buffer.document_id and result.get("path") == saved_path,
		"backend received the paired buffer identity and path")
	_check(result.get("document_edit") == {"applied": true, "version": before + 1},
		"page receives the edit outcome without replacement text")
	_check(buffer.text == "Updated outline ✓\n".repeat(5000) and buffer.version == before + 1,
		"backend replacement became the current buffer")
	source.free()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(saved_path))


func _check(ok: bool, label: String) -> bool:
	if not ok:
		_failures += 1
	print("%s: %s" % ["PASS" if ok else "FAIL", label])
	return ok

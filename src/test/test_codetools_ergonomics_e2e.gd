extends SceneTree
## Approved E2Es #6–#8, using the real plugin manager, Go plugin and Python worker.

const PREFIX := "minerva_codetools_"
var _mcp
var _passed := 0
var _failed := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var host: Node = root.get_node("SingletonObject")
	_mcp = host.get_mcp_manager()
	_mcp.connect_minerva_server()
	var plugin := OS.get_environment("MINERVA_ERGONOMICS_CODETOOLS_DIR")
	var manifest := plugin.path_join("manifest.json")
	_check("candidate Codetools manifest staged", FileAccess.file_exists(manifest))
	if not FileAccess.file_exists(manifest):
		_finish()
		return
	var work := ProjectSettings.globalize_path("user://codetools-ergonomics")
	DirAccess.make_dir_recursive_absolute(work)
	var seed_script := ProjectSettings.globalize_path("res://test/fixtures/codetools_ergonomics_seed.py")
	var seed_log: Array = []
	var seeded := OS.execute("python3", [seed_script, plugin.path_join("worker"), work], seed_log, true)
	_check("distinct SQLite stores seeded through CodeMagicStore", seeded == 0, seed_log)
	OS.set_environment("CODETOOLS_DB", work.path_join("env.sqlite"))
	var manager = host.plugin_manager
	if not await _start_docket(host):
		_finish()
		return
	var installed: Dictionary = await manager.install_plugin(manifest, true)
	var started: Dictionary = await manager.start_plugin("codetools") if installed.get("ok", false) else installed
	_check("real Codetools plugin installed and started", started.get("ok", false), started)
	if started.get("ok", false):
		var chat_a := _chat(host, "Codetools A", work.path_join("a"))
		var chat_b := _chat(host, "Codetools B", work.path_join("b"))
		var blank := _chat(host, "Codetools fallback", "")
		await _e2e_6(work, chat_a)
		await _e2e_7(work, chat_a, chat_b, blank)
		await _e2e_8(work, chat_a)
		await manager.stop_plugin("codetools", true)
	await manager.stop_plugin("docket", true)
	_finish()


func _start_docket(host: Node) -> bool:
	var archive := OS.get_environment("MINERVA_ERGONOMICS_DOCKET_ARCHIVE")
	if not FileAccess.file_exists(archive):
		_check("released Docket archive supplied", false)
		return false
	var helper = load("res://test/marketplace_test_helpers.gd").new(self)
	var port: int = helper.random_high_port()
	if not await helper.start_http_server(archive.get_base_dir(), port):
		_check("Docket fixture server started", false)
		return false
	var client: Node = load("res://Scripts/Services/Plugins/MarketplaceClient.gd").new()
	root.add_child(client)
	var manager = host.plugin_manager
	var installed: Dictionary = await client.install_from_url(
		"http://127.0.0.1:%d/%s" % [port, archive.get_file()], manager, true)
	var started: Dictionary = await manager.start_plugin("docket") if not installed.has("error") else installed
	var deadline := Time.get_ticks_msec() + 20000
	while not host.docket_host.state in ["ready", "degraded"] and Time.get_ticks_msec() < deadline:
		await create_timer(0.05).timeout
	var ready: bool = not started.has("error") and not host.docket_host.master_project().is_empty()
	_check("actual Docket policy service and master opened", ready, started)
	client.queue_free()
	helper.teardown()
	return ready


func _chat(host: Node, label: String, directory: String) -> String:
	var script: Script = load("res://Scripts/Models/ChatHistory.gd")
	var history = script.new(null)
	history.HistoryName = label
	history.WorkspaceDirectory = directory
	host.ChatList.append(history)
	return str(history.HistoryId)


func _e2e_6(work: String, chat: String) -> void:
	print("E2E #6 — buffered range and conditional write")
	var path := work.path_join("buffered.txt")
	_write_fixture(path, "disk only")
	var unsaved: Dictionary = await _mcp.execute_tool("minerva_doc_write", {
		"path": path, "text": "first\r\nunsaved middle\r\nlast"}, chat)
	var version: int = unsaved.get("version", -1)
	var ranged: Dictionary = (await _call("file_read", {"path": path, "start_line": 2, "end_line": 20}, chat)).get("result", {})
	_check("#6 read sees unsaved text, real bounds, clamp and version",
		FileAccess.get_file_as_string(path) == "disk only" and version > 0
		and ranged.get("text") == "unsaved middle\r\nlast"
		and ranged.get("total_lines") == 3 and ranged.get("start_line") == 2
		and ranged.get("end_line") == 3 and ranged.get("clamped") == true
		and ranged.get("version") == version, ranged)
	var whole: Dictionary = (await _call("file_read", {"path": path}, chat)).get("result", {})
	_check("#6 omitted bounds retain the existing whole-file contract",
		whole.get("text") == "first\r\nunsaved middle\r\nlast" and not whole.has("total_lines"), whole)
	var invalid := await _call("file_read", {"path": path, "start_line": 3, "end_line": 1}, chat)
	_check("#6 preserves core range validation", invalid.get("status") == "error"
		and str(invalid.get("summary", "")).contains("end_line"), invalid)
	var write := await _call("file_write", {"path": path, "content": "saved once", "if_match_version": version}, chat)
	_check("#6 ranged-read version authorizes the real conditional write",
		write.get("status") == "ok" and FileAccess.get_file_as_string(path) == "saved once", write)
	var stale := await _call("file_write", {"path": path, "content": "must not replace", "if_match_version": version}, chat)
	var failure: Variant = stale.get("error", {})
	var error: Dictionary = failure if failure is Dictionary else {}
	var actual_version: int = error.get("got", -1)
	_check("#6 stale version returns code and actual version without changing disk",
		stale.get("status") == "error" and error.get("code") == "version_mismatch"
		and error.get("want") == version and actual_version > version
		and FileAccess.get_file_as_string(path) == "saved once", stale)


func _e2e_7(work: String, chat_a: String, chat_b: String, blank: String) -> void:
	print("E2E #7 — workspace-scoped listing and interleaved cwd")
	var a := work.path_join("a")
	var b := work.path_join("b")
	_write_fixture(a.path_join("00-sub/nested/deeper.txt"), "below depth")
	_write_fixture(a.path_join("00-sub/leaf.txt"), "A leaf")
	_write_fixture(b.path_join("leaf.txt"), "B leaf")
	for noisy: String in [".git", "node_modules", "__pycache__", "dist", "target"]:
		_write_fixture(a.path_join(noisy).path_join("noise.txt"), "ignored")
	_write_fixture(a.path_join(".secret-fixture"), "hidden")
	for i: int in range(55):
		_write_fixture(a.path_join("item-%02d.txt" % i), "fixture")
	var listing := _artifact(await _call("ls", {"max_depth": 2, "limit": 50}, chat_a))
	var paths: Array[String] = []
	for item: Dictionary in listing.get("entries", []):
		paths.append(str(item.path))
	var sorted := paths.duplicate()
	sorted.sort()
	_check("#7 omitted path respects workspace, depth, deterministic order and limit",
		listing.get("base") == a and paths == sorted and paths.size() == 50
		and paths.has("00-sub/leaf.txt") and not paths.has("00-sub/nested/deeper.txt")
		and listing.get("truncated") == true and listing.get("omitted_at_least") == 1, listing)
	_check("#7 default ignores omit hidden and generated entries", not paths.any(func(path: String) -> bool:
		return path.begins_with(".") or path.get_slice("/", 0) in ["node_modules", "__pycache__", "dist", "target"]))
	var changed := _artifact(await _call("cwd", {"path": "00-sub"}, chat_a))
	_check("#7 cwd override is resolved relative to chat A", changed.get("directory") == a.path_join("00-sub")
		and changed.get("source") == "chat_cwd", changed)
	var b_list := _artifact(await _call("ls", {"path": "."}, chat_b))
	var a_list := _artifact(await _call("ls", {}, chat_a))
	_check("#7 interleaving preserves both effective directories", b_list.get("base") == b
		and a_list.get("base") == a.path_join("00-sub"), {"a": a_list, "b": b_list})
	var b_file: Dictionary = (await _call("file_read", {"path": "leaf.txt"}, chat_b)).get("result", {})
	var a_file: Dictionary = (await _call("file_read", {"path": "leaf.txt"}, chat_a)).get("result", {})
	_check("#7 relative buffered reads resolve independently", b_file.get("text") == "B leaf"
		and a_file.get("text") == "A leaf", {"a": a_file, "b": b_file})
	var b_pwd := _artifact(await _call("bash", {"command": "pwd"}, chat_b))
	var a_pwd := _artifact(await _call("bash", {"command": "pwd"}, chat_a))
	_check("#7 each real subprocess gets its own explicit cwd", str(b_pwd.get("stdout", "")).strip_edges() == b
		and str(a_pwd.get("stdout", "")).strip_edges() == a.path_join("00-sub"), {"a": a_pwd, "b": b_pwd})
	var a_store := _artifact(await _call("inspect", {"op": "list"}, chat_a))
	var b_store := _artifact(await _call("inspect", {"op": "list"}, chat_b))
	_check("#7 inspection stores use their own effective directory", b_store.get("root") == b
		and a_store.get("root") == a.path_join("00-sub"), {"a": a_store, "b": b_store})
	var fallback := _artifact(await _call("cwd", {}, blank))
	_check("#7 unconfigured chat reports its home fallback", fallback.get("source") == "home"
		and fallback.get("directory") == OS.get_environment("HOME"), fallback)


func _e2e_8(work: String, chat: String) -> void:
	print("E2E #8 — CODETOOLS_DB fallback and explicit precedence")
	var default_graph := _artifact(await _call("get_graph", {}, chat))
	var explicit := _artifact(await _call("get_graph", {"db_path": work.path_join("explicit.sqlite")}, chat))
	_check("#8 omitted db_path passes live schemas and reads the environment store",
		_has_node(default_graph, "env_marker"), default_graph)
	_check("#8 an explicit db_path still takes precedence", _has_node(explicit, "explicit_marker")
		and not _has_node(explicit, "env_marker"), explicit)


func _has_node(graph: Dictionary, label: String) -> bool:
	var nodes: Array = graph.get("nodes", [])
	return nodes.any(func(node: Dictionary) -> bool: return node.get("name") == label)


func _call(tool: String, args: Dictionary, chat: String) -> Dictionary:
	var result: Dictionary = await _mcp.execute_tool(PREFIX + tool, args, chat)
	return _unwrap(result)


func _unwrap(value: Dictionary) -> Dictionary:
	if value.has("status"):
		return value
	var content: Array = value.get("content", [])
	if not content.is_empty() and content[0] is Dictionary:
		var parsed: Variant = JSON.parse_string(str(content[0].get("text", "")))
		if parsed is Dictionary:
			return _unwrap(parsed)
	if value.get("result") is Dictionary:
		return _unwrap(value.result)
	return value


func _artifact(reply: Dictionary) -> Dictionary:
	var artifacts: Array = reply.get("artifacts", [])
	return artifacts[0] if not artifacts.is_empty() else reply


func _write_fixture(path: String, content: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()


func _check(label: String, condition: bool, detail: Variant = null) -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label, " ", detail)


func _finish() -> void:
	print("=== Codetools ergonomics E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 or _passed == 0 else 0)

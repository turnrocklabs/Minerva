extends SceneTree
## Approved E2E #4. Run against a packaged Docket and the real Minerva host.

var _passed := 0
var _failed := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var node: Node = root.get_node("SingletonObject")
	var mcp = node.get_mcp_manager()
	mcp.connect_minerva_server()
	var archive := OS.get_environment("MINERVA_ERGONOMICS_DOCKET_ARCHIVE")
	_check("Docket release archive supplied", not archive.is_empty() and FileAccess.file_exists(archive))
	if not archive.is_empty() and FileAccess.file_exists(archive):
		await _skills(node, mcp, archive)
	print("=== Skills and buffered range E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 or _passed == 0 else 0)


func _buffered_reads(mcp) -> void:
	var path := ProjectSettings.globalize_path("user://buffered-ranges.txt")
	var initial := FileAccess.open(path, FileAccess.WRITE)
	initial.store_string("disk text")
	initial.close()

	var write: Dictionary = await mcp.execute_tool("minerva_doc_write", {
		"path": path, "text": "alpha\r\nunsaved\r\nlast\n"})
	var version: int = int(write.get("version", -1))
	_check("write changed the buffer only", version > 0 and FileAccess.get_file_as_string(path) == "disk text")
	var whole: Dictionary = await mcp.execute_tool("minerva_doc_read", {"path": path})
	_check("omitted bounds keep the original read contract",
		whole.get("text") == "alpha\r\nunsaved\r\nlast\n" and not whole.has("total_lines"))
	var range_read: Dictionary = await mcp.execute_tool("minerva_doc_read", {
		"path": path, "start_line": 2, "end_line": 99})
	_check("range sees unsaved text, original terminators and buffer version",
		range_read.get("text") == "unsaved\r\nlast\n" and range_read.get("version") == version
		and range_read.get("start_line") == 2 and range_read.get("end_line") == 4
		and range_read.get("total_lines") == 4 and range_read.get("clamped") == true)
	var prefix: Dictionary = await mcp.execute_tool("minerva_doc_read", {"path": path, "end_line": 1})
	var suffix: Dictionary = await mcp.execute_tool("minerva_doc_read", {"path": path, "start_line": 3})
	_check("one-bound reads preserve original line content", prefix.get("text") == "alpha"
		and suffix.get("text") == "last\n" and suffix.get("clamped") == false)
	for bounds: Dictionary in [{"start_line": 0}, {"start_line": 2, "end_line": 1}, {"start_line": 5}]:
		var arguments := {"path": path}
		arguments.merge(bounds)
		var invalid: Dictionary = await mcp.execute_tool("minerva_doc_read", arguments)
		_check("invalid bounds return an error %s" % str(bounds), invalid.has("error"))
	var cleared: Dictionary = await mcp.execute_tool("minerva_doc_write", {
		"path": path, "text": "", "if_match_version": version})
	var empty: Dictionary = await mcp.execute_tool("minerva_doc_read", {"path": path, "end_line": 1})
	_check("conditional write still works and empty range has zero lines",
		not cleared.has("error") and empty.get("text") == "" and empty.get("total_lines") == 0
		and empty.get("start_line") == 0 and empty.get("end_line") == 0)


func _skills(node: Node, mcp, archive: String) -> void:
	var pm = node.plugin_manager
	var host = node.docket_host
	var helper = load("res://test/marketplace_test_helpers.gd").new(self)
	var directory := archive.get_base_dir()
	var port: int = helper.random_high_port()
	if not await helper.start_http_server(directory, port):
		_check("Docket release fixture server started", false)
		return
	var client: Node = load("res://Scripts/Services/Plugins/MarketplaceClient.gd").new()
	root.add_child(client)
	var installed: Dictionary = await client.install_from_url(
		"http://127.0.0.1:%d/%s" % [port, archive.get_file()], pm, true)
	var started: Dictionary = await pm.start_plugin("docket") if not installed.has("error") else installed
	var deadline := Time.get_ticks_msec() + 20000
	while not host.state in ["ready", "degraded"] and Time.get_ticks_msec() < deadline:
		await create_timer(0.05).timeout
	_check("actual Docket process and master opened",
		not started.has("error") and not host.master_project().is_empty())
	client.queue_free()
	helper.teardown()
	if started.has("error") or host.master_project().is_empty():
		printerr("Docket setup: ", started)
		return
	await _buffered_reads(mcp)

	var seeder: Script = load("res://Scripts/Services/Plugins/PluginSkillSeeder.gd")
	var caller_script: Script = load("res://Scripts/Services/Plugins/PluginSeedingDocket.gd")
	var caller = caller_script.new(host)
	var browser_skill: Dictionary = await caller.call_tool("docket_get", {
		"id": "019d5c00000000000000000000000005", "include": []})
	var browser_deps: Array = browser_skill.get("tool_deps", [])
	_check("the installed browser skill includes tab listing, reading and closing",
		"cobrowser_tab_list" in browser_deps and "cobrowser_read" in browser_deps
		and "cobrowser_tab_close" in browser_deps)
	for skill_id: String in ["019d5c00000000000000000000000006", "019d8ad9047579b59256247bfc129822"]:
		var shipped: Dictionary = await caller.call_tool("docket_get", {"id": skill_id, "include": []})
		var steps: String = shipped.get("steps", "")
		_check("installed document skill names the native range arguments: " + skill_id,
			steps.contains("start_line/end_line") and not steps.contains("offset/limit"))
	var relay_manifest: Dictionary = JSON.parse_string(
		FileAccess.get_file_as_string("res://plugins/agent-relay/manifest.json"))
	var relay: Dictionary = relay_manifest.skills[0]
	var fixture: Array[Dictionary] = [
		{"skill": relay, "unsatisfied": []},
		{"skill": {"id": "legacy", "title": "Legacy skill", "summary": "Legacy fixture summary"}, "unsatisfied": []},
		{"skill": {"id": "custom", "title": "Custom skill", "summary": "Original summary"}, "unsatisfied": []},
	]
	var seeded: Dictionary = await seeder.materialize("agent_relay", fixture, caller)
	_check("real bootstrap seeds all manifest skills", seeded.get("seeded", 0) == 3)
	var legacy: Dictionary = await seeder.find_existing_record("agent_relay", "legacy", caller)
	var custom: Dictionary = await seeder.find_existing_record("agent_relay", "custom", caller)
	var relay_seed: Dictionary = await seeder.find_existing_record("agent_relay", relay.id, caller)
	if legacy.is_empty() or custom.is_empty() or relay_seed.is_empty():
		_check("seeded records are retrievable through Docket", false)
		await pm.stop_plugin("docket", true)
		return
	var cleared: Dictionary = await caller.call_tool("docket_update", {"id": legacy.id, "description": ""})
	var edited: Dictionary = await caller.call_tool("docket_update", {"id": custom.id, "description": "My custom description", "customised": true})
	_check("real Docket contains old blank and custom records", not cleared.has("error") and not edited.has("error"))
	await seeder.backfill_descriptions(caller)
	var restored: Dictionary = await seeder.find_existing_record("agent_relay", "legacy", caller)
	var preserved: Dictionary = await seeder.find_existing_record("agent_relay", "custom", caller)
	var reseeded: Dictionary = await seeder.materialize("agent_relay", fixture, caller)
	_check("backfill and reseed preserve existing custom text and populate old blank text",
		restored.get("description") == "Legacy fixture summary" and preserved.get("description") == "My custom description"
		and reseeded.get("skipped", 0) == 3)
	var wake: Dictionary = await mcp.execute_tool("minerva_list_skills", {"query": "wake"})
	var matches: Array = wake.get("skills", [])
	_check("real discovery returns the intended relay skill and not the whole catalog",
		matches.any(func(item: Dictionary) -> bool: return item.id == relay_seed.id and str(item.description).contains("wake"))
		and not matches.any(func(item: Dictionary) -> bool: return item.id == custom.id))
	await pm.stop_plugin("docket", true)


func _check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label)

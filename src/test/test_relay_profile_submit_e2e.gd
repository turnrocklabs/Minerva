extends SceneTree
## Approved E2E #5. Real Minerva PTYs, relay plugin and CLI harnesses.
## The harnesses talk to a local model fixture. The hold case withholds Enter
## from a real Codex composer to exercise the bounded recovery path.

const RESPONSE := "RELAY_E2E_POST_SUBMIT"
const RELAY := "minerva_agent_relay_"
var _passed := 0
var _failed := 0
var _mcp
var _registry
var _active_terminals: Array[String] = []
var _endpoint_pid := -1
var _port := 0
var _receipt := ""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var node: Node = root.get_node("SingletonObject")
	var pm = node.plugin_manager
	_registry = node.plugin_tool_registry
	_mcp = node.get_mcp_manager()
	_mcp.connect_minerva_server()
	_mcp.minerva_server.policy_engine = load("res://test/helpers/hosted_policy_fixture.gd").new()
	var manifest := OS.get_environment("MINERVA_AGENT_RELAY_PLUGIN_DIR").path_join("manifest.json")
	var codex := OS.get_environment("MINERVA_ERGONOMICS_CODEX")
	var claude := OS.get_environment("MINERVA_ERGONOMICS_CLAUDE")
	var ready := FileAccess.file_exists(manifest) and FileAccess.file_exists(codex) and FileAccess.file_exists(claude)
	_check("review candidate and both CLI executables are staged", ready)
	if not ready:
		_finish()
		return
	OS.set_environment("AGENT_RELAY_STATE_FILE", "")
	var installed: Dictionary = await pm.install_plugin(manifest, true)
	var started: Dictionary = await pm.start_plugin("agent_relay") if not installed.has("error") else installed
	_check("actual relay plugin starts", not started.has("error"), started)
	if started.has("error"):
		_finish()
		return
	var helper = load("res://test/marketplace_test_helpers.gd").new(self)
	_port = helper.random_high_port()
	_receipt = ProjectSettings.globalize_path("user://relay-ergonomics-input.jsonl")
	_endpoint_pid = OS.create_process("python3", [
		ProjectSettings.globalize_path("res://test/fixtures/relay_ergonomics_model.py"),
		str(_port), _receipt,
	])
	_check("local model endpoint starts", _endpoint_pid > 0)
	if _endpoint_pid > 0:
		await _exercise(codex, claude)
	for terminal_id: String in _active_terminals:
		await _mcp.execute_tool("minerva_terminal_close", {"terminal_id": terminal_id})
	await pm.stop_plugin("agent_relay", true)
	_finish()


func _exercise(codex: String, claude: String) -> void:
	var url := "http://127.0.0.1:%d" % _port
	var codex_command := """env RELAY_FIXTURE_KEY=fixture %s -s read-only -a never -m gpt-6-sol -C /tmp -c 'model_provider="e2e"' -c 'model_providers.e2e={name="Local",base_url="%s/v1",env_key="RELAY_FIXTURE_KEY",wire_api="responses"}' -c 'projects."/tmp".trust_level="trusted"'""" % [codex, url]
	var terminal_id := await _launch("codex-e2e", codex_command, "›")
	if terminal_id.is_empty():
		return
	var long_prompt := "relay-fixture-long " + "exact text from the terminal ".repeat(120).strip_edges()
	var operation := {"reply": {}}
	_ask(terminal_id, long_prompt, "codex", operation)
	var marker_seen: bool = await _wait_for_paste(terminal_id, operation)
	_check("real Codex showed a pending paste without a completed relay operation", marker_seen)
	var long_result := await _wait_for_reply(operation)
	_check("unwatched relay_ask uses Codex and returns post-submit output",
		str(long_result.get("answer", "")).contains(_marker(long_prompt))
		and (await _relay("watch_status", {"terminal_id": terminal_id})).get("status", {}).get("profile_id") == "codex",
		long_result)
	_check("long prompt reaches the model once, byte for byte", _submissions(long_prompt, "codex") == 1)

	var short := "relay-fixture-short Codex"
	var short_result := await _relay("relay_ask", {"terminal_id": terminal_id, "text": short,
		"profile": "claude", "timeout_ms": 15000})
	_check("short Codex turn preserves an existing profile",
		str(short_result.get("answer", "")).contains(_marker(short)) and _submissions(short, "codex") == 1
		and (await _relay("watch_status", {"terminal_id": terminal_id})).get("status", {}).get("profile_id") == "codex",
		short_result)

	var hold := ProjectSettings.globalize_path("res://test/fixtures/relay_ergonomics_hold.py")
	var held_id := await _launch("codex-held", codex_command.replace(codex, "python3 %s %s" % [hold, codex]), "›")
	if not held_id.is_empty():
		var stuck := "relay-fixture-stuck " + "pending paste ".repeat(250).strip_edges()
		var refused := await _relay("relay_ask", {"terminal_id": held_id, "text": stuck,
			"profile": "codex", "timeout_ms": 12000})
		_check("stuck paste returns an explicit bounded refusal and never submits",
			str(refused).contains("stuck_in_composer") and _submissions(stuck, "codex") == 0, refused)

	var claude_config := ProjectSettings.globalize_path("user://relay-claude-config")
	DirAccess.make_dir_recursive_absolute(claude_config)
	var settings := FileAccess.open(claude_config.path_join(".claude.json"), FileAccess.WRITE)
	settings.store_string(JSON.stringify({"hasCompletedOnboarding": true, "numStartups": 3,
		"projects": {"/tmp": {"hasTrustDialogAccepted": true}}}))
	settings.close()
	var claude_command := "cd /tmp && env CLAUDE_CONFIG_DIR='%s' ANTHROPIC_BASE_URL=%s ANTHROPIC_AUTH_TOKEN=fixture CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 %s --model claude-sonnet-4-6 --permission-mode plan" % [claude_config, url, claude]
	var claude_id := await _launch("claude-e2e", claude_command, "❯")
	if not claude_id.is_empty():
		var text := "relay-fixture-short Claude"
		var claude_result := await _relay("relay_ask", {"terminal_id": claude_id, "text": text,
			"profile": "claude", "timeout_ms": 15000})
		_check("short Claude turn returns the model result once",
			str(claude_result.get("answer", "")).contains(_marker(text)) and _submissions(text, "claude") == 1,
			claude_result)


func _launch(label: String, command: String, prompt: String) -> String:
	var terminal: Dictionary = await _mcp.execute_tool("minerva_terminal_create", {
		"name": label, "background": true})
	var id := str(terminal.get("id", ""))
	_check("real terminal for " + label, not id.is_empty(), terminal)
	if id.is_empty():
		return ""
	_active_terminals.append(id)
	await create_timer(0.4).timeout
	await _mcp.execute_tool("minerva_terminal_write", {"terminal_id": id, "text": command + "\r", "raw": true})
	var deadline := Time.get_ticks_msec() + 12000
	var screen := ""
	while Time.get_ticks_msec() < deadline:
		screen = await _screen(id)
		if screen.contains("Use existing model"):
			await _mcp.execute_tool("minerva_terminal_write", {"terminal_id": id, "text": "\u001b", "raw": true})
		elif Array(screen.split("\n")).any(func(line: String) -> bool: return line.begins_with(prompt)):
			return id
		await create_timer(0.1).timeout
	_check(label + " reached the composer", false, screen.right(500))
	return ""


func _relay(tool: String, args: Dictionary) -> Dictionary:
	var result: Dictionary = await _registry.handle_tool_call(RELAY + tool, args)
	var content: Array = result.get("content", [])
	if not content.is_empty():
		var parsed: Variant = JSON.parse_string(str(content[0].get("text", "")))
		if parsed is Dictionary:
			return parsed
	return result


func _ask(id: String, text: String, profile: String, operation: Dictionary) -> void:
	operation.reply = await _relay("relay_ask", {"terminal_id": id, "text": text, "profile": profile, "timeout_ms": 15000})
	operation["done"] = true


func _wait_for_paste(id: String, operation: Dictionary) -> bool:
	var limit := Time.get_ticks_msec() + 2500
	while not operation.get("done", false) and Time.get_ticks_msec() < limit:
		if (await _screen(id)).contains("[Pasted Content "):
			return not operation.get("done", false)
		await create_timer(0.02).timeout
	return false


func _wait_for_reply(operation: Dictionary) -> Dictionary:
	var limit := Time.get_ticks_msec() + 25000
	while not operation.get("done", false) and Time.get_ticks_msec() < limit:
		await create_timer(0.05).timeout
	return operation.reply


func _screen(id: String) -> String:
	var read: Dictionary = await _mcp.execute_tool("minerva_terminal_read", {"terminal_id": id})
	return str(read.get("content", ""))


func _marker(prompt: String) -> String:
	return RESPONSE + "_" + prompt.sha256_text().left(10)


func _submissions(prompt: String, harness: String) -> int:
	var expected := prompt.sha256_text()
	var count := 0
	if not FileAccess.file_exists(_receipt):
		return 0
	for line: String in FileAccess.get_file_as_string(_receipt).split("\n", false):
		var row: Variant = JSON.parse_string(line)
		if row is Dictionary and row.get("hash") == expected and row.get("harness") == harness:
			count += 1
	return count


func _check(label: String, condition: bool, detail: Variant = "") -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label, " ", str(detail).left(650))


func _finish() -> void:
	if _endpoint_pid > 0:
		OS.kill(_endpoint_pid)
	print("=== Relay profile and submit E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 or _passed == 0 else 0)

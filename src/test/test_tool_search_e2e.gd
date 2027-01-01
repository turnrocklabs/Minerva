extends SceneTree
## Approved E2E #3. The scripted model calls the live tools through ChatPane.

const PROVIDER := """
extends "res://Scripts/Services/Providers/PluginProvider.gd"

var schemas: Array[String] = []
var tools_enabled := false
var requests: Array[Array] = []

func set_tools(tools: Array[Dictionary]) -> void:
	schemas.assign(tools.map(func(tool: Dictionary) -> String: return str(tool.get("name", ""))))
	tools_enabled = not schemas.is_empty()

func generate_content(_prompt: Array[Variant], _params: Dictionary = {}) -> BotResponse:
	requests.append(schemas.duplicate())
	var response := BotResponse.new()
	response.provider = self
	response.text = "Finished"
	match requests.size():
		1:
			response.tool_calls.append(_search("batch", {"names": ["minerva_create_note",
				"minerva_list_note_tabs", "missing_fixture_tool", "minerva_delete_note",
				"minerva_create_note"]}))
		2:
			response.tool_calls.assign([
				_search("browse-names", {"names": ["minerva_create_note_tab"], "activate": false}),
				_search("ranking", {"query": "create_note", "names": [], "category": "notes", "activate": false}),
				_search("wake", {"query": "wake", "activate": false}),
				_search("invalid", {"category": "e2e_missing_category"}),
				_search("explicit-categories", {"category": "notes", "include_categories": true, "activate": false}),
				_search("browse-all", {"limit": 1}),
			])
	return response

func _search(id: String, args: Dictionary) -> Dictionary:
	return {"id": id, "name": "minerva_tool_search", "arguments": args}
"""

var _passed := 0
var _failed := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var host: Node = root.get_node("SingletonObject")
	var host_render := preload("res://test/helpers/chat_host_render_fixture.gd").new()
	host_render.install(host)
	var scene: Node = load("res://Scenes/Chat.tscn").instantiate()
	root.add_child(scene)
	await process_frame
	var pane: Node = scene.find_child("tcChats", true, false)
	var manager = host.get_mcp_manager()
	manager.connect_minerva_server()
	manager.minerva_server.auto_tool_management = true
	manager.minerva_server.policy_engine = load("res://test/helpers/hosted_policy_fixture.gd").new()
	var script := GDScript.new()
	script.source_code = PROVIDER
	if script.reload() != OK:
		printerr("FAIL: provider fixture failed to load")
		quit(1)
		return
	var provider: Node = script.new()
	var history = load("res://Scripts/Models/ChatHistory.gd").new(provider)
	history.HistoryName = "Discovery"
	history.AgentModeEnabled = true
	history.AgenticSystemPromptEnabled = false
	history.DisabledTools.append("minerva_delete_note")
	host.ChatList.append(history)
	pane.render_history(history)
	pane.current_tab = host.ChatList.find(history)
	var replies: Array[Dictionary] = []
	manager.tool_executed.connect(func(_server: String, tool: String, result: Dictionary) -> void:
		if tool == "minerva_tool_search":
			replies.append(result))
	await pane.execute_regular_chat("Discover note and wake tools")
	_check("all discovery calls reached real MCP dispatch", replies.size() == 7)
	var requests: Array = provider.requests
	_check("batched tools are exposed in the next model request", requests.size() >= 2
		and "minerva_create_note" in requests[1] and "minerva_list_note_tabs" in requests[1])
	if replies.size() == 7:
		var statuses: Dictionary[String, String] = {}
		for result: Dictionary in replies[0].get("results", []):
			statuses[result.name] = result.status
		_check("named batch is lean and distinguishes unavailable from unknown", statuses.size() == 4
			and statuses.get("missing_fixture_tool") == "not_found"
			and statuses.get("minerva_delete_note") == "unavailable" and not replies[0].has("categories"))
		_check("names browse does not activate tools or emit the global map",
			replies[1].get("activated", [null]).is_empty() and not replies[1].has("categories")
			and requests.size() >= 3 and "minerva_create_note_tab" not in requests[2])
		var ranked: Array = replies[2].get("tools", []).map(func(tool: Dictionary) -> String: return tool.name)
		_check("short exact name ranks before related names and description matches",
			ranked.size() > 2 and ranked[0] == "minerva_create_note"
			and ranked.find("minerva_create_note_tab") == 1 and not replies[2].has("categories"))
		var wake: Array = replies[3].get("tools", []).map(func(tool: Dictionary) -> String: return tool.name)
		_check("wake discovers the notification and chat handoff tools",
			"minerva_terminal_notify" in wake and "minerva_send_message" in wake)
		_check("invalid, explicit and browse-all requests expose category counts",
			replies[4].has("categories") and replies[5].has("categories") and replies[6].has("categories"))
	var context_script: Script = load("res://Scripts/Services/MCP/MCPExecutionContext.gd")
	var reply: Dictionary = await manager.execute_tool("minerva_tool_search",
		{"names": ["minerva_create_note_tab"]}, "", context_script.create("http"))
	var before_switch := _tool_names(manager, history)
	history.DisabledTools.append("minerva_tool_search")
	var remaining := _tool_names(manager, history)
	var query := {"names": ["minerva_create_note", "minerva_delete_note"]}
	var discovery: Dictionary = await manager.execute_tool("minerva_tool_search", query, history.HistoryId)
	var refused: Dictionary = await manager.execute_tool("minerva_delete_note", {}, history.HistoryId)
	_check("disabling search keeps the released discovery set and the disabled tool remains refused",
		before_switch == remaining and "minerva_tool_search" in remaining and "minerva_create_note" in remaining
		and discovery.get("success", false) and discovery.get("results", []).size() == 2
		and discovery["results"][1].get("status") == "unavailable"
		and not refused.get("success", true) and str(refused.get("error", "")).contains("disabled for this chat")
		and reply.get("activated", [null]).is_empty()
		and str(reply.get("results", [])).contains("Activation requires a live Minerva chat"))

	var agent_definition = load("res://Scripts/Services/Agents/AgentDefinition.gd").new()
	agent_definition.name = "Allow-listed discovery"
	agent_definition.provider_enum_id = host.API_MODEL_PROVIDERS.GPT_NANO
	agent_definition.enabled_tools.assign(["minerva_create_note"])
	var spawner: Script = load("res://Scripts/Services/Agents/AgentSpawner.gd")
	var openai: int = host.provider_from_key("openai")
	var was_enabled: bool = host.is_provider_enabled(openai)
	host.set_provider_enabled(openai, true)
	var spawned: Dictionary = await spawner.spawn_agent(agent_definition)
	var fresh = spawned.get("history")
	if fresh == null:
		printerr("Could not spawn fixture agent: ", spawned.get("error"))
	var restorer: Script = load("res://Scripts/Models/ServiceHistory.gd")
	var fresh_ok := await _gets_allowed_note_tool(manager, fresh)
	var restored = restorer.Deserialize(fresh.Serialize()) if fresh != null else null
	host.set_provider_enabled(openai, was_enabled)
	if fresh != null:
		host.ChatList.erase(fresh)
	var restored_ok := false
	if restored != null:
		host.ChatList.append(restored)
		restored_ok = await _gets_allowed_note_tool(manager, restored)
		host.ChatList.erase(restored)
		if is_instance_valid(restored.provider):
			restored.provider.free()
	_check("fresh and restored allow-listed agents discover only their allowed tool", fresh_ok and restored_ok)

	scene.queue_free()
	await process_frame
	host_render.restore()
	print("=== Tool discovery E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 or _passed == 0 else 0)


func _tool_names(manager, history) -> Array:
	var schemas: Array[Dictionary] = manager.get_tools_for_chat(history, "anthropic", false)
	return schemas.map(func(schema: Dictionary) -> String: return schema.get("name", ""))


func _gets_allowed_note_tool(manager, history) -> bool:
	if history == null or history.StaticToolMode or _tool_names(manager, history) != ["minerva_tool_search"]:
		return false
	var reply: Dictionary = await manager.execute_tool("minerva_tool_search",
		{"names": ["minerva_create_note", "minerva_delete_note"]}, history.HistoryId)
	var results: Array = reply.get("results", [])
	return results.size() == 2 and results[1].get("status") == "unavailable" \
		and _tool_names(manager, history) == ["minerva_tool_search", "minerva_create_note"]


func _check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label)

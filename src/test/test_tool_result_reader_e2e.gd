extends SceneTree
## Approved E2E #2. The real chat, tool budget, notes, and MCP handlers run
## unchanged. A scripted provider replaces the remote model at its boundary.

const READER := "minerva_read_agent_note"
const MARKER := "archived-content-beyond-the-preview"

enum ReaderPolicy { ALLOWED, CHAT_DISABLED, DOCKET_BLOCKED }

const PROVIDER_SOURCE := """
extends "res://Scripts/Services/Providers/PluginProvider.gd"

var source_note_id: String
var tools_enabled := false
var tools: Array[String] = []
var requests: Array[Dictionary] = []
var check_pin: Callable

func set_tools(schemas: Array[Dictionary]) -> void:
	tools.assign(schemas.map(func(schema: Dictionary) -> String: return str(schema.get("name", ""))))
	tools_enabled = not tools.is_empty()

func generate_content(prompt: Array[Variant], _params: Dictionary = {}) -> BotResponse:
	var request := {"tools": tools.duplicate(), "prompt": str(prompt)}
	requests.append(request)
	var response := BotResponse.new()
	response.provider = self
	response.text = "Finished."
	if requests.size() == 1 and "minerva_get_note" in tools:
		response.tool_calls.append({"id": "oversized-note", "name": "minerva_get_note",
			"arguments": {"note_id": source_note_id}})
	elif requests.size() == 2 and "minerva_read_agent_note" in tools:
		request["pin_probe"] = check_pin.call()
		var hint := RegEx.create_from_string(
			"more:minerva_read_agent_note note_id=([^ ]+) offset=([0-9]+) limit=([0-9]+)")
		var match_result := hint.search(str(request.prompt))
		if match_result != null:
			response.tool_calls.append({"id": "retrieve-archive", "name": "minerva_read_agent_note",
				"arguments": {"note_id": match_result.get_string(1),
					"offset": int(match_result.get_string(2)), "limit": int(match_result.get_string(3))}})
	return response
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
	host.config_file.set_value("ToolMemoryManager", "enabled", true)
	host.config_file.set_value("ToolMemoryManager", "dehydrate_after_n_rounds", 3)

	var previous_agent_notes: Node = host.agent_notes_container
	var agent_notes: TabContainer = load("res://Scenes/note/NotesContainer.gd").new()
	var popup: Node = load("res://Scenes/windows/new_thread_popup.tscn").instantiate()
	agent_notes.add_child(popup)
	popup.unique_name_in_owner = true
	popup.owner = agent_notes
	root.add_child(agent_notes)
	host.agent_notes_container = agent_notes

	var source: Node = load("res://Scripts/UI/Controls/Note.gd").create_text_note(
		"Large fixture note", "a".repeat(5500) + MARKER + "b".repeat(5000))
	root.add_child(source)
	var scene: Node = load("res://Scenes/Chat.tscn").instantiate()
	root.add_child(scene)
	await process_frame
	var pane: Node = scene.find_child("tcChats", true, false)
	var manager = host.get_mcp_manager()
	manager.connect_minerva_server()
	manager.minerva_server.auto_tool_management = true
	# Use the repository's readable empty policy source for this offline run.
	manager.minerva_server.policy_engine = load("res://test/helpers/hosted_policy_fixture.gd").new()

	var provider_script := GDScript.new()
	provider_script.source_code = PROVIDER_SOURCE
	if provider_script.reload() != OK:
		printerr("FAIL: provider fixture failed to load")
		quit(1)
		return

	var dispatched: Array[Dictionary] = []
	manager.tool_executed.connect(func(_server: String, tool: String, result: Dictionary) -> void:
		dispatched.append({"tool": tool, "result": result}))
	await _exercise_chat(host, pane, manager, provider_script, str(source.uuid), dispatched, ReaderPolicy.ALLOWED)
	await _exercise_chat(host, pane, manager, provider_script, str(source.uuid), dispatched, ReaderPolicy.CHAT_DISABLED)
	var block_reader: Array[Dictionary] = [{
		"id": "fixture-block-reader", "title": "Block recovery reads", "status": "active",
		"description": "---policy-rule---\n%s\n---end-rule---" % JSON.stringify({
			"tool_pattern": "^minerva_read_agent_note$", "effect": "block", "priority": 1,
			"arg_predicates": {"note_id": ".+"},
		}),
	}]
	manager.minerva_server.policy_engine.set_policy_items(block_reader)
	await _exercise_chat(host, pane, manager, provider_script, str(source.uuid), dispatched, ReaderPolicy.DOCKET_BLOCKED)

	scene.queue_free()
	await process_frame
	host.agent_notes_container = previous_agent_notes
	agent_notes.free()
	source.free()
	host_render.restore()
	print("=== Truncation recovery E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 or _passed == 0 else 0)


func _exercise_chat(host: Node, pane: Node, manager, provider_script: GDScript,
		source_note_id: String, dispatched: Array[Dictionary], reader_policy: ReaderPolicy) -> void:
	dispatched.clear()
	var provider: Node = provider_script.new()
	provider.source_note_id = source_note_id
	var history = load("res://Scripts/Models/ChatHistory.gd").new(provider)
	var policy_name: String = ReaderPolicy.keys()[reader_policy]
	history.HistoryName = "Reader " + policy_name
	history.AgentModeEnabled = true
	history.AgenticSystemPromptEnabled = false
	var note_tool_sets: Array[String] = ["notes"]
	history.ToolSetOverride = note_tool_sets
	if reader_policy == ReaderPolicy.CHAT_DISABLED:
		history.DisabledTools.append(READER)
	host.ChatList.append(history)
	pane.render_history(history)
	pane.current_tab = host.ChatList.find(history)

	var budget = manager.minerva_server.get_tool_budget(history)
	var seed_usage: int = budget.get_token_usage()
	provider.check_pin = func() -> bool: return not bool(budget.set_budget(seed_usage).applied)
	var source_tools: Array[String] = ["minerva_get_note"]
	manager.activate_tools_for_workflow(source_tools, history)
	_check("reader starts inactive", not budget.is_active(READER))

	await pane.execute_regular_chat("Read the large fixture note")
	_check("the real note tool dispatched", not dispatched.is_empty()
		and dispatched[0].tool == "minerva_get_note" and dispatched[0].result.get("success", false))
	var requests: Array = provider.requests
	_check("chat reached the continuation after truncation", requests.size() >= 2)
	if requests.size() < 2:
		return
	var continuation: Dictionary = requests[1]
	var hinted: bool = str(continuation.prompt).contains("more:" + READER)
	var advertised: bool = READER in continuation.tools
	if reader_policy != ReaderPolicy.ALLOWED:
		_check("%s reader is neither hinted nor advertised" % policy_name, not hinted and not advertised)
		_check("%s reader is not activated" % policy_name, not budget.is_active(READER))
	else:
		_check("the hint arrives with a callable reader schema", hinted and advertised)
		_check("the reader remains pinned during the continuation", continuation.get("pin_probe", false))
		_check("the next call reads archived content through MCP without tool search",
			dispatched.size() == 2 and dispatched[1].tool == READER
			and dispatched[1].result.get("success", false)
			and dispatched[1].result.get("evidence_provenance", "") == "archive"
			and str(dispatched[1].result.get("content", "")).contains(MARKER))


func _check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label)

extends SceneTree
## Approved E2E #1. Only the model boundary is scripted.

const CAP := 100
const PROVIDER := """
extends "res://Scripts/Services/Providers/PluginProvider.gd"

var requests: Array[Array] = []
var history: ServiceHistory
var artifact_id := ""
var retained_after_reorder: Array = []

func Format(item: ChatHistoryItem) -> Variant:
	return {"text": item.Message, "id": item.ToolCallId, "calls": item.ToolCalls.duplicate(true)}

func generate_content(prompt: Array[Variant], _params: Dictionary = {}) -> BotResponse:
	requests.append(prompt.duplicate(true))
	var response := BotResponse.new()
	response.provider = self
	response.text = "Finished"
	match requests.size():
		1:
			response.tool_calls.assign([_note("old-a"), _note("old-b")])
		2:
			# Imported chat results can arrive in a different order from the calls.
			# Reorder the real persisted rows before the next batch runs.
			var items: Array[ChatHistoryItem] = history.HistoryItemList
			var last := items.size() - 1
			artifact_id = items[last - 1].ToolArtifactNoteId
			var result := items[last]
			items[last] = items[last - 1]
			items[last - 1] = result
			for item: ChatHistoryItem in history.tool_memory_manager.project(history, self):
				if item.Role == ChatHistoryItem.ChatRole.TOOL:
					retained_after_reorder.append(item.ToolCallId)
			response.tool_calls.assign([_note("live-a"), _note("live-b")])
		3:
			response.tool_calls.append({"id": "retrieve", "name": "minerva_read_agent_note",
				"arguments": {"note_id": artifact_id, "limit": 4000}})
	return response

func _note(id: String) -> Dictionary:
	return {"id": id, "name": "minerva_create_note", "arguments": {
		"title": id, "content": ("large-payload-" + id + " ").repeat(180), "tab": "Batch E2E"}}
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
	host.config_file.set_value("ToolMemoryManager", "dehydrate_after_n_rounds", 1)
	host.config_file.set_value("ToolMemoryManager", "max_floating_summary_chars", CAP)

	var previous_agent_notes: Node = host.agent_notes_container
	var previous_notes: Node = host.notes_container
	var agent_notes: TabContainer = load("res://Scenes/note/NotesContainer.gd").new()
	var popup: Node = load("res://Scenes/windows/new_thread_popup.tscn").instantiate()
	agent_notes.add_child(popup)
	popup.unique_name_in_owner = true
	popup.owner = agent_notes
	root.add_child(agent_notes)
	host.agent_notes_container = agent_notes
	host.notes_container = agent_notes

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
	provider.history = history
	history.HistoryName = "Batch projection"
	history.AgentModeEnabled = true
	history.AgenticSystemPromptEnabled = false
	var note_sets: Array[String] = ["notes"]
	history.ToolSetOverride = note_sets
	host.ChatList.append(history)
	pane.render_history(history)
	pane.current_tab = host.ChatList.find(history)
	var legacy := "legacy-replay-of-live-a"
	history.AgentFloatingSummaryNoteId = pane._upsert_agent_note(history, "", "Old floating summary", legacy)
	_check("resumed history has a real legacy note", not str(history.AgentFloatingSummaryNoteId).is_empty())

	var tools: Array[String] = ["minerva_create_note", "minerva_read_agent_note"]
	manager.activate_tools_for_workflow(tools, history)
	var receipts: Array[Dictionary] = []
	manager.tool_executed.connect(func(_server: String, tool: String, result: Dictionary) -> void:
		receipts.append({"tool": tool, "result": result}))
	await pane.execute_regular_chat("Create two batches of notes")
	var requests: Array = provider.requests
	_check("both continuations and the archive read ran", requests.size() == 4 and receipts.size() == 5)
	if requests.size() >= 3:
		_check("out-of-order persisted results both stay retained before retirement",
			provider.retained_after_reorder == ["old-b", "old-a"])
		var first: Array = requests[1]
		var second: Array = requests[2]
		_check("first batch survives once and legacy summary is ignored",
			_has_pair_once(first, "old-a") and _has_pair_once(first, "old-b")
			and not str(first).contains("[tm]") and not str(first).contains(legacy))
		_check("second batch survives once after retirement",
			_has_pair_once(second, "live-a") and _has_pair_once(second, "live-b")
			and not _has_pair_once(second, "old-a") and not _has_pair_once(second, "old-b"))
		var floating := ""
		for row: Dictionary in second:
			var message: String = row.get("text", "")
			if message.begins_with("[tm]\n"):
				floating = message.trim_prefix("[tm]\n").get_slice("\n\n[cur]\n", 0)
		_check("archived summary is bounded and excludes raw payloads and live siblings",
			not floating.is_empty() and floating.length() <= CAP
			and not floating.contains("large-payload-") and not floating.contains("live-"))
	if receipts.size() == 5:
		_check("real artifact reader retrieves the original archived arguments",
			receipts[4].tool == "minerva_read_agent_note"
			and str(receipts[4].result.get("content", "")).contains("large-payload-old-a"))

	scene.queue_free()
	await process_frame
	host.agent_notes_container = previous_agent_notes
	host.notes_container = previous_notes
	agent_notes.free()
	host_render.restore()
	print("=== Parallel tool memory E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 or _passed == 0 else 0)


func _has_pair_once(prompt: Array, call_id: String) -> bool:
	var calls := 0
	var results := 0
	for row: Dictionary in prompt:
		for tool_call: Dictionary in row.get("calls", []):
			if tool_call.id == call_id:
				calls += 1
		if row.get("id", "") == call_id:
			results += 1
	return calls == 1 and results == 1


func _check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label)

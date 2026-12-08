extends SceneTree
## E2E-B. Only the model boundary is scripted.

const READER := "minerva_read_agent_note"
const PROVIDER := """
extends "res://Scripts/Services/Providers/PluginProvider.gd"

var requests: Array[Array] = []
var history: ServiceHistory
var notes: Dictionary[String, String] = {}
var retired_artifact := ""

func Format(item: ChatHistoryItem) -> Variant:
	return {"text": item.Message, "id": item.ToolCallId, "calls": item.ToolCalls.duplicate(true)}

func generate_content(prompt: Array[Variant], _params: Dictionary = {}) -> BotResponse:
	requests.append(prompt.duplicate(true))
	var response := BotResponse.new()
	response.provider = self
	match requests.size():
		1:
			response.tool_calls.assign([_read("old-a", notes["old-a"]), _read("old-b", notes["old-b"])])
		2:
			for item: ChatHistoryItem in history.HistoryItemList:
				if item.ToolCallId == "old-a":
					retired_artifact = item.ToolArtifactNoteId
					break
			response.tool_calls.assign([_read("middle-a", notes["middle-a"]), _read("middle-b", notes["middle-b"])])
		3:
			response.tool_calls.assign([_read("new-a", notes["new-a"]), _read("new-b", notes["new-b"])])
		4:
			response.tool_calls.append(_read("recovered", retired_artifact))
		_:
			response.text = "Finished"
	return response

func _read(call_id: String, note_id: String) -> Dictionary:
	return {"id": call_id, "name": "minerva_read_agent_note", "arguments": {"note_id": note_id}}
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
	var provider = script.new()
	var gen = load("res://Scripts/Services/Providers/GenerationOptions.gd")
	var settings: Dictionary = gen.save_model(provider, {"context_window": 16000, "auto_compact_at": 3800})
	if not settings.success:
		printerr("FAIL: could not configure the fixture context")
		quit(1)
		return

	var history = load("res://Scripts/Models/ChatHistory.gd").new(provider)
	provider.history = history
	history.HistoryName = "Budget retirement"
	history.AgentModeEnabled = true
	history.AgenticSystemPromptEnabled = false
	var note_sets: Array[String] = ["notes"]
	history.ToolSetOverride = note_sets
	host.ChatList.append(history)
	pane.render_history(history)
	pane.current_tab = host.ChatList.find(history)
	var tools: Array[String] = [READER]
	manager.activate_tools_for_workflow(tools, history)

	for key: String in ["old-a", "old-b", "middle-a", "middle-b", "new-a", "new-b"]:
		var size := 2800 if key.begins_with("new-") else 2480
		var content := "x".repeat(64) + _marker(key) + "x".repeat(size - 64)
		provider.notes[key] = pane._upsert_agent_note(history, "", key, content, false)

	await pane.execute_regular_chat("Read the batches, then recover the first archived result")
	var requests: Array = provider.requests
	_check("the chat completed in five model requests", requests.size() == 5)
	if requests.size() == 5:
		_check("older evidence is verbatim while under budget", _result(requests[2], "old-a").contains(_marker("old-a")))
		var first_stub := _result(requests[3], "old-a")
		var second_stub := _result(requests[3], "old-b")
		_check("retirement stubs both oldest siblings and retains the newest batch",
			first_stub.contains("[note_id=") and not first_stub.contains(_marker("old-a"))
			and second_stub.contains("[note_id=") and not second_stub.contains(_marker("old-b"))
			and _result(requests[3], "new-a").contains(_marker("new-a"))
			and _result(requests[3], "new-b").contains(_marker("new-b")))
		_check("the re-read's original marker reaches the final model request",
			_result(requests[4], "recovered").contains(_marker("old-a")))

	scene.queue_free()
	await process_frame
	host.agent_notes_container = previous_agent_notes
	host.notes_container = previous_notes
	agent_notes.free()
	host_render.restore()
	print("=== Budget retirement E2E: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed > 0 else 0)


func _marker(key: String) -> String:
	return "verbatim-evidence-%s|" % key


func _result(prompt: Array, call_id: String) -> String:
	for row: Dictionary in prompt:
		if row.get("id", "") == call_id:
			return str(row.get("text", ""))
	return ""


func _check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: ", label)
	else:
		_failed += 1
		printerr("FAIL: ", label)

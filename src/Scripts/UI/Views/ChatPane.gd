class_name ChatPane
extends TabContainer

const OpenAIImageProviderScript = preload("res://Scripts/Services/Providers/OpenAI/OpenAIImageProvider.gd")
const VoiceGatewayClientScript = preload("res://Scripts/Services/Voice/VoiceGatewayClient.gd")
const PassthroughLaunchDialogScript = preload("res://Scripts/UI/Controls/PassthroughLaunchDialog.gd")
const ShellEnvironment = preload("res://Scripts/Services/Terminal/ShellEnvironment.gd")
# Preload (not the class_name global) so a --script harness that loads ChatPane.gd
# before the global class cache is built still compiles (W5).
const PassthroughTurnStatusScript = preload("res://Scripts/Models/PassthroughTurnStatus.gd")
const UnsupportedOperationGuard = preload(
	"res://Scripts/Services/MCP/MCPUnsupportedOperationGuard.gd")
# W4 (chat-passthrough): reused AS-IS — the card is self-contained (zero
# autocoder coupling); ChatPane only hosts it and maps label → keystroke.
const PassthroughQuestionCardScene = preload("res://Scripts/UI/Controls/Autocoder/AutocoderStreamQuestionCard.tscn")
const PluginChatActivityCardScene = preload("res://Scenes/PluginChatActivityCard.tscn")
const PluginChatActivityCardScript = preload("res://Scripts/UI/Controls/PluginChatActivityCard.gd")

var closed_chat_data: ChatHistory  # Store the data of the closed chat
var control: Control  # Store the tab control
var container: TabContainer  # Store the TabContainer

@onready var txt_main_user_input: TextEdit = %txtMainUserInput
@onready var _provider_option_button: ProviderOptionButton = %ProviderOptionButton
@onready var buffer_control_chats: Control = %BufferControlChats
@onready var audio_stop_1: IconsButton = %AudioStop1
@onready var _chat_button: Button = %btnChat
## REMOVED: var _active_chat_requests — replaced by per-chat is_request_active on ServiceHistory

@onready var dynamic_ui_container: Container = %DynamicUIContainer

var _initializing_pane := false

## Debounce timer for token estimation to avoid expensive recalculation on every keystroke
var _token_estimation_timer: Timer

## Compact button in chat controls
var _compact_button: Button
## Whether archived chats are visible
var _showing_archived: bool = false
## Focused chat popup (lazy-instantiated)
var _focused_chat_popup: FocusedChatPopup = null

## Passthrough launch dialog (chat-passthrough W3 — replaced W2's placeholder
## picker; lazy-instantiated by the horizontal-arrows top-bar button)
var _passthrough_launch_dialog: PassthroughLaunchDialog = null
## De-dupe ledger for agent-exit messages: "history_id|terminal_id" → true once
## the exit message for that (chat, session) pair has been shown.
var _passthrough_exit_seen: Dictionary = {}

## TTS playback for voice conversation mode (controlled by Voice Preferences)
var _tts_player: AudioStreamPlayer

## Local Voice Support client for always-listening wake word and VAD.
var _voice_gateway: Node = null

## Voice conversation flow control: one utterance → one response
var _voice_llm_busy := false
var _voice_utterance_queue: Array[String] = []
var _engagement_toggle: CheckButton = null
var _engagement_state_label: Label = null
var _voice_feedback_manual_active := false
var _voice_feedback_background_text := "Voice Off"
var _voice_feedback_background_color := Color(0.5, 0.5, 0.5)

## Default max tool call rounds (fallback if per-chat setting is 0)
const DEFAULT_MAX_TOOL_CALL_ROUNDS: int = 25

## Agent mode context management constants
const AGENT_MAX_TOOL_RESULT_LENGTH: int = 8000  # Truncate tool results longer than this
const AGENT_NOTES_TAB_PREFIX: String = "Agent Notes"
const AGENT_TOOL_WINDOW_LENGTH: int = 4000
const AGENT_NOTE_READER: String = "minerva_read_agent_note"
const AGENT_NOTE_RECOVERY_TOOLS: Array[String] = [AGENT_NOTE_READER]
const AGENT_FLOATING_SUMMARY_PROMPT_LENGTH: int = 1200
const AGENT_TOOL_CALL_ORDER := "Send independent tool calls in one reply. Wait for a call's result before you send another call that depends on it or changes the same thing."

## Base agent system prompt - tool-specific sections added dynamically
## Built-in fallback — used when Docket defines no "agentic-base" prompt.
const AGENT_SYSTEM_PROMPT_FALLBACK: String = "You are an AI assistant with access to tools.\n\nPhase 1 — SET UP (do this first):\n1. Call minerva_list_skills to see available guides.\n2. Call minerva_get_skill for each relevant skill. This auto-activates the tools you need — do NOT call minerva_tool_search for tools that a skill already activated.\n3. Only use minerva_tool_search for tools not covered by a skill.\n\nPhase 2 — EXECUTE:\nOnce your tools are ready, do the task. Do not search for more tools during execution."

## The one entry of a prompt create_prompt could not build because Docket's
## system prompt could not be read: {PROMPT_REFUSAL_KEY: why}. The refusal is
## the prompt itself, so it lasts as long as the prompt does, and whoever
## would send it refuses instead (_prompt_refusal).
const PROMPT_REFUSAL_KEY := "docket_prompt_refusal"

## Build the agent system prompt: {prompt}, or {error} when Docket's could
## not be read. Loads "agentic-base" from Docket (the master's, overridden by
## the session's projects'), falls back to hardcoded when Docket defines none.
## Skills provide all domain-specific guidance — the base prompt just bootstraps.
func _build_agent_system_prompt(history: ChatHistory = null, turn_token: int = -1) -> Dictionary:
	var report: ChatEventPayloads.TurnReport
	if history != null and turn_token >= 0:
		report = _turn_report(history, turn_token)
	var base: Dictionary = report.docket_base_prompt if report != null else {}
	if base.is_empty():
		base = await _docket_base_prompt()
		if base.has("error"):
			return base
		if report != null and _turn_report(history, turn_token) == report:
			report.docket_base_prompt = base
	var prompt: String = base.prompt if not str(base.prompt).is_empty() else AGENT_SYSTEM_PROMPT_FALLBACK

	# Inject skill instructions from active Minerva skills (note-based)
	var skill_manager = SingletonObject.get_skill_manager()
	if skill_manager and history:
		var chat_skills: Array[String] = []
		if not history.ActiveSkills.is_empty():
			chat_skills.assign(history.ActiveSkills)
		var agent_skills: Array[String] = []
		if not history.AgentDefinitionId.is_empty() and SingletonObject.agent_registry:
			for agent_def in SingletonObject.agent_registry.agents:
				if agent_def.id == history.AgentDefinitionId and not agent_def.skills.is_empty():
					agent_skills.assign(agent_def.skills)
					break

		var instructions = skill_manager.get_skill_instructions(chat_skills, agent_skills)
		if not instructions.is_empty():
			prompt += "\n\n" + instructions

		var fragments = skill_manager.get_prompt_fragments(chat_skills, agent_skills)
		for frag in fragments:
			prompt += "\n\n" + frag

	return {"prompt": prompt}


# "agentic-base" through DocketHost: {prompt} ("" for none) or {error}.
func _docket_base_prompt() -> Dictionary:
	var host: DocketHost = SingletonObject.docket_host
	if host != null and host.state != "inactive":
		return await host.system_prompt("agentic-base")
	return {"error": "Docket is not available"}


# Why prompt `history_list` (as create_prompt returned it) must not be sent,
# or "".
static func _prompt_refusal(history_list: Array) -> String:
	if history_list.size() == 1 and history_list[0] is Dictionary and history_list[0].has(PROMPT_REFUSAL_KEY):
		var why := str(history_list[0][PROMPT_REFUSAL_KEY])
		return ("Nothing was sent: Minerva's system prompt could not be read from Docket (%s). "
			+ "Tools > Docket Session shows Docket's state and any session project that did not open; "
			+ "put that right, then send again.") % why
	return ""

# Script of the default provider to use when creating new chat tab
var default_provider_script: Script = SingletonObject.API_MODEL_PROVIDER_SCRIPTS[0]

var latest_msg: Control
var latest_usr_msg: MessageMarkdown

## Check if a path is within the allowed directories for a chat.
## Returns true if allowed (or no restrictions), false if blocked.
func is_path_allowed(path: String, allowed_dirs: Array[String]) -> bool:
	if allowed_dirs.is_empty():
		return true  # No restrictions
	for dir in allowed_dirs:
		if path.begins_with(dir):
			return true
	return false

## Truncate a tool result string if it exceeds the maximum length (agent mode only).
## Returns the truncated string with a marker indicating truncation.
## If max_length is 0 or negative, uses the default AGENT_MAX_TOOL_RESULT_LENGTH.
func truncate_tool_result(result_str: String, max_length: int = 0) -> String:
	var limit = max_length if max_length > 0 else AGENT_MAX_TOOL_RESULT_LENGTH
	if result_str.length() <= limit:
		return result_str
	var truncated = result_str.substr(0, limit)
	# Try to truncate at a natural boundary (newline or space)
	var last_newline = truncated.rfind("\n")
	var last_space = truncated.rfind(" ")
	var cut_point = max(last_newline, last_space)
	if cut_point > limit * 0.8:  # Only use natural boundary if it's not too far back
		truncated = truncated.substr(0, cut_point)
	# Add truncation notice with guidance
	var notice = """

...[TRUNCATED - Result was %d chars, showing first %d]

HINT: This result was too large and was truncated. To get the information you need:
- Use more specific CSS selectors with cobrowser_query_all or cobrowser_read
- For web pages, target specific elements rather than the whole page
	- Avoid cobrowser_get_state (returns entire DOM) - use targeted queries instead
	- Consider if you already have enough information to proceed""" % [result_str.length(), truncated.length()]
	return truncated + notice


func _build_windowed_tool_result_message(tool_name: String, full_result_str: String,
		note_id: String, history: ChatHistory, mcp_manager: MCPManager) -> Dictionary:
	var max_length := history.AgentMaxToolResultLength
	var limit = max_length if max_length > 0 else AGENT_MAX_TOOL_RESULT_LENGTH
	if full_result_str.length() <= limit:
		var direct_result: Dictionary = {}
		direct_result["text"] = full_result_str
		direct_result["windowed"] = false
		direct_result["shown_chars"] = full_result_str.length()
		return direct_result
	if note_id.is_empty():
		var truncated_text := truncate_tool_result(full_result_str, limit)
		var truncated_result: Dictionary = {}
		truncated_result["text"] = truncated_text
		truncated_result["windowed"] = truncated_text.length() < full_result_str.length()
		truncated_result["shown_chars"] = min(truncated_text.length(), full_result_str.length())
		return truncated_result

	var window_limit: int = min(limit, AGENT_TOOL_WINDOW_LENGTH)
	var window_text := full_result_str.substr(0, window_limit)
	var last_newline := window_text.rfind("\n")
	var last_space := window_text.rfind(" ")
	var cut_point := maxi(last_newline, last_space)
	if cut_point > int(window_limit * 0.8):
		window_text = window_text.substr(0, cut_point)

	var windowed_result: Dictionary = {}
	var reader_args: Dictionary = {"note_id": note_id, "offset": window_text.length(),
		"limit": AGENT_TOOL_WINDOW_LENGTH}
	if history.tool_memory_manager.enabled \
			and not mcp_manager.is_tool_call_blocked_by_policy(AGENT_NOTE_READER, reader_args, history.HistoryId) \
			and mcp_manager.activate_tools_for_workflow(AGENT_NOTE_RECOVERY_TOOLS, history).get("available", false):
		var ref_message := ToolMemoryManager.build_tool_ref_message(tool_name, note_id, false)
		var retrieval_hint: String = "[w %d/%d %s more:%s note_id=%s offset=%d limit=%d]" % [
			reader_args.offset,
			full_result_str.length(),
			ref_message,
			AGENT_NOTE_READER,
			reader_args.note_id,
			reader_args.offset,
			reader_args.limit,
		]
		windowed_result["text"] = "%s\n\n%s" % [window_text, retrieval_hint]
	else:
		windowed_result["text"] = window_text
	windowed_result["windowed"] = true
	windowed_result["shown_chars"] = window_text.length()
	return windowed_result


func _trim_prompt_context_tail(text: String, limit: int) -> String:
	var trimmed := text.strip_edges()
	if trimmed.length() <= limit:
		return trimmed

	var tail := trimmed.substr(trimmed.length() - limit, limit)
	var first_newline := tail.find("\n")
	var first_space := tail.find(" ")
	var cut_point := -1
	if first_newline >= 0 and first_space >= 0:
		cut_point = mini(first_newline, first_space)
	else:
		cut_point = maxi(first_newline, first_space)
	if cut_point >= 0 and cut_point < int(limit * 0.2):
		tail = tail.substr(cut_point + 1)
	return "...%s" % tail


func _filter_tool_result_text(result_str: String) -> String:
	var lines := result_str.split("\n")
	var filtered := PackedStringArray()
	var previous_line := ""
	var repeat_count := 0

	for raw_line in lines:
		var line := str(raw_line).rstrip("\r").strip_edges(false, true)
		var stripped := line.strip_edges()
		var is_separator := stripped.length() >= 5 and stripped.replace("-", "").is_empty()
		is_separator = is_separator or (stripped.length() >= 5 and stripped.replace("=", "").is_empty())
		if is_separator:
			continue
		if stripped.is_empty():
			if previous_line.is_empty():
				continue
			previous_line = ""
			filtered.append("")
			continue
		if line == previous_line:
			repeat_count += 1
			continue
		if repeat_count > 0:
			filtered.append("... repeated %d more times" % repeat_count)
			repeat_count = 0
		filtered.append(line)
		previous_line = line

	if repeat_count > 0:
		filtered.append("... repeated %d more times" % repeat_count)

	return "\n".join(filtered).strip_edges()


func _get_agent_notes_tab(history: ChatHistory) -> NoteVBox:
	if not SingletonObject.agent_notes_container:
		return null

	if not history.AgentNotesTabId.is_empty():
		for i in range(SingletonObject.agent_notes_container.get_tab_count()):
			if SingletonObject.agent_notes_container.get_tab_id(i) == history.AgentNotesTabId:
				return SingletonObject.agent_notes_container.get_tab_control(i) as NoteVBox

	var tab_name := history.HistoryName if not history.HistoryName.is_empty() else "Chat %s" % history.HistoryId.left(8)
	var agent_key := "chat:%s" % history.HistoryId
	var vbox := SingletonObject.agent_notes_container.find_or_create_agent_tab(tab_name, agent_key)
	if history.HistoryId not in vbox.default_linked_chat_ids:
		vbox.default_linked_chat_ids.append(history.HistoryId)
	var tab_idx := SingletonObject.agent_notes_container.get_tab_idx_from_control(vbox)
	if tab_idx >= 0:
		history.AgentNotesTabId = SingletonObject.agent_notes_container.get_tab_id(tab_idx)
	return vbox


func _sync_agent_notes_tab_title(history: ChatHistory) -> void:
	if history.AgentNotesTabId.is_empty() or not SingletonObject.agent_notes_container:
		return
	for i in range(SingletonObject.agent_notes_container.get_tab_count()):
		if SingletonObject.agent_notes_container.get_tab_id(i) == history.AgentNotesTabId:
			SingletonObject.agent_notes_container.set_tab_title(i, history.HistoryName)
			break


func _upsert_agent_note(history: ChatHistory, existing_note_id: String, title: String, content: String, enabled: bool = false) -> String:
	var tab := _get_agent_notes_tab(history)
	if not tab:
		return ""

	var note: Note = null
	if not existing_note_id.is_empty():
		for candidate in tab.get_notes():
			if candidate.uuid == existing_note_id:
				note = candidate
				break

	if not note:
		note = Note.create_text_note(title, content)
		note.link_to_chat(history.HistoryId)
		note.enabled = enabled
		tab.add_note(note)
		return note.uuid

	note.title = title
	var controls = note.get_controls_container()
	if controls and controls is NoteTextControls:
		controls.content = content
	note.enabled = enabled
	return note.uuid


## Read agent context summary settings from the preferences popup.
func _get_agent_context_summary_settings_local() -> Dictionary:
	if SingletonObject.preferences_popup and SingletonObject.preferences_popup.has_method("get_agent_context_summary_config"):
		return SingletonObject.preferences_popup.get_agent_context_summary_config()
	return {}


## Configure the ToolMemoryManager's injectable callables for a given chat history.
## Call this before any agent mode prompt building or tool execution.
func _configure_tool_memory_manager(history: ChatHistory) -> void:
	var tmm := history.tool_memory_manager
	var settings := _get_agent_context_summary_settings_local()
	var tool_memory_config: Dictionary = settings.get("tool_memory_manager", {})
	var manager_config := tool_memory_config.duplicate(true)
	manager_config["summary_prompt"] = str(settings.get("summary_prompt", ""))
	manager_config["summary_settings"] = settings
	tmm.apply_config(manager_config)
	if history.AgentContextTelemetry.get("enabled") != tmm.enabled:
		tmm.record_telemetry(history, {"enabled": tmm.enabled})
	tmm.summary_settings = settings
	tmm.note_upsert_fn = func(h, nid, title, content, en): return _upsert_agent_note(h, nid, title, content, en)
	tmm.summary_call_fn = func(spec, sett, prompt): return await _call_agent_context_summary_provider(spec, sett, prompt)
	if bool(settings.get("fallback_enabled", false)) and not (settings.get("fallback_provider", {}) as Dictionary).is_empty():
		tmm.fallback_summary_call_fn = func(spec, sett, prompt): return await _call_agent_context_summary_provider(spec, sett, prompt)
	else:
		tmm.fallback_summary_call_fn = Callable()


func _build_tool_summary(tool_name: String, result: Dictionary, note_id: String) -> String:
	var ref_suffix := ""
	if not note_id.is_empty() and bool(SingletonObject.get_config_file_value("ToolMemoryManager", "enabled") if SingletonObject.get_config_file_value("ToolMemoryManager", "enabled") != null else false):
		ref_suffix = " [agent-note:%s]" % note_id.left(8)

	match tool_name:
		"minerva_list_skills":
			var skills: Array = result.get("skills", [])
			var incomplete := " (incomplete)" if result.get("incomplete", false) else ""
			return "[list_skills: %d skills%s]%s" % [skills.size(), incomplete, ref_suffix]
		"minerva_tool_search":
			var activated: Array = result.get("activated", [])
			return "[tool_search: %d activated]%s" % [activated.size(), ref_suffix]
		"minerva_list_models":
			var models: Array = result.get("results", [])
			return "[list_models: %d models]%s" % [models.size(), ref_suffix]
		"minerva_get_skill":
			var skill_name: String = str(result.get("name", result.get("id", "skill")))
			var activated: Array = result.get("activated_tools", [])
			if activated.size() > 0:
				return "[get_skill: %s | activated: %s]%s" % [skill_name, ", ".join(PackedStringArray(activated)), ref_suffix]
			return "[get_skill: %s]%s" % [skill_name, ref_suffix]
		"minerva_spawn_worker":
			return "[spawn_worker: %s]%s" % [str(result.get("worker_id", "?")), ref_suffix]
		"minerva_check_worker":
			return "[check_worker: status=%s rounds=%s]%s" % [str(result.get("status", "?")), str(result.get("rounds_used", "?")), ref_suffix]

	if result.get("error", null) != null:
		return "[%s error]%s" % [tool_name, ref_suffix]

	var keys := result.keys()
	keys.sort()
	var preview := PackedStringArray()
	for key in keys:
		if preview.size() >= 3:
			break
		var value = result.get(key)
		if value is Array:
			preview.append("%s=%d items" % [str(key), value.size()])
		elif value is Dictionary:
			preview.append("%s=%d keys" % [str(key), value.size()])
		else:
			preview.append("%s=%s" % [str(key), str(value).left(40)])
	return "[%s: %s]%s" % [tool_name, ", ".join(preview), ref_suffix]


func _store_tool_artifact(history: ChatHistory, tool_name: String, tool_args: Dictionary, filtered_result_str: String, tool_id: String) -> String:
	var content_parts := PackedStringArray()
	content_parts.append("## Tool: %s" % tool_name)
	content_parts.append("### Call ID\n%s" % tool_id)
	content_parts.append("### Arguments\n```json\n%s\n```" % JSON.stringify(tool_args, "  "))
	content_parts.append("### Result\n```json\n%s\n```" % filtered_result_str)
	var title := "Tool Artifact: %s" % tool_name
	return _upsert_agent_note(history, "", title, "\n\n".join(content_parts), false)


func _create_agent_context_summary_provider(provider_spec: Dictionary, settings: Dictionary) -> Dictionary:
	var result := ModelResolver.create(provider_spec)
	if not result.success:
		return {"provider": null, "error": result.error_message, "error_code": result.error_code, "provider_label": ""}
	var provider: BaseProvider = result.provider
	if provider_spec.get("model_id", -1) == SingletonObject.API_MODEL_PROVIDERS.HUMAN:
		provider.free()
		return {"provider": null, "error": "human_provider_not_supported", "provider_label": "human"}

	if ToolMemoryManager._provider_has_property(provider, "system_prompt"):
		provider.system_prompt = str(settings.get("system_prompt", ""))
	if ToolMemoryManager._provider_has_property(provider, "reasoning_effort"):
		provider.reasoning_effort = str(settings.get("reasoning_effort", ""))
	if not provider is CoreProvider and provider.supports_num_ctx and int(settings.get("context_size", 0)) > 0:
		provider.default_context = int(settings.get("context_size", 0))
	provider.request_timeout = float(settings.get("summary_timeout", 30.0))
	return {"provider": provider, "error": "", "provider_label": provider.model_name}


func _call_agent_context_summary_provider(provider_spec: Dictionary, settings: Dictionary, prompt_text: String) -> Dictionary:
	var provider_result := _create_agent_context_summary_provider(provider_spec, settings)
	var provider: BaseProvider = provider_result.get("provider", null)
	if not provider:
		return {
			"ok": false,
			"text": "",
			"error": str(provider_result.get("error", "provider_creation_failed")),
			"error_code": str(provider_result.get("error_code", "")),
			"provider_label": str(provider_result.get("provider_label", "")),
		}

	add_child(provider)

	var user_item := ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT, ChatHistoryItem.ChatRole.USER, prompt_text)
	user_item.provider = provider
	var prompt: Array[Variant] = []
	var formatted = provider.Format(user_item)
	if formatted != null:
		prompt.append(formatted)

	var additional_params: Dictionary = {}
	if provider.supports_temperature:
		additional_params["temperature"] = settings.get("temperature", 0.2)
	if provider is CoreProvider and settings.get("context_size", 0) != 0:
		additional_params["num_ctx"] = settings.context_size

	var response: BotResponse = await provider.generate_content(prompt, additional_params)
	provider.queue_free()
	if not response:
		return {"ok": false, "text": "", "error": "no_response", "provider_label": provider.model_name}
	if not response.error.is_empty():
		return {"ok": false, "text": "", "error": response.error, "provider_label": provider.model_name}
	var response_text := response.text.strip_edges()
	if response_text.is_empty():
		return {"ok": false, "text": "", "error": "empty_response_text", "provider_label": provider.model_name}
	return {"ok": true, "text": response_text, "error": "", "provider_label": provider.model_name}



## Estimate INPUT tokens only. The model's output reserve is added by the budget
## check below. Formatting through the prompt owner includes injected notes and
## tool-memory projection; prepared prompts also include this turn's fresh notes.
func estimate_agent_context_size(history: ChatHistory, prepared_prompt: Array = [], provider_override: BaseProvider = null) -> int:
	var estimate := _context_input_estimate(history, prepared_prompt, provider_override)
	return estimate.input


func _context_input_estimate(history: ChatHistory, prepared_prompt: Array, provider_override: BaseProvider) -> Dictionary:
	var provider: BaseProvider = provider_override if provider_override != null else history.provider
	if not is_instance_valid(provider):
		return {"input": 0, "fixed": 0}
	var system_prompt := _context_system_prompt(history)
	var input := 0
	if prepared_prompt.is_empty():
		# Projection changes tool text, but does not Format or encode images.
		var projected: Array = history.tool_memory_manager.project(history, provider)
		for item: ChatHistoryItem in projected:
			if item.Role != ChatHistoryItem.ChatRole.SYSTEM:
				input += item.context_input_tokens()
		input += ContextTokenEstimate.tokens(history.tool_memory_manager.prompt_context_tail(history))
		if SingletonObject.chat != null:
			input += ContextTokenEstimate.tokens(SingletonObject.chat.left_view_request_context(history))
	else:
		input = ContextTokenEstimate.tokens(prepared_prompt)
		if "system_prompt" in provider:
			system_prompt = str(provider.get("system_prompt"))
	if system_prompt.is_empty() and provider.requires_default_system_prompt:
		system_prompt = provider.default_system_prompt
	var fixed := ContextTokenEstimate.tokens(system_prompt) + (4 if not system_prompt.is_empty() else 0)
	if history.AgentModeEnabled and provider.has_method("set_tools"):
		var manager: MCPManager = SingletonObject.get_mcp_manager()
		var tools: Array[Dictionary] = manager.get_tools_for_chat(history, "anthropic", false)
		fixed += ContextTokenEstimate.tokens(tools)
	return {"input": input + fixed, "fixed": fixed}


func _context_system_prompt(history: ChatHistory) -> String:
	var prompt := ""
	if history.AgentModeEnabled and history.AgenticSystemPromptEnabled:
		# Dynamic Docket/skill instructions are cached by create_prompt, per chat.
		# The dispatch check uses the actual prepared prompt on the first turn too.
		prompt = history.AgenticSystemPrompt if not history.AgenticSystemPrompt.is_empty() else str(history.get_meta("context_system_prompt", AGENT_SYSTEM_PROMPT_FALLBACK))
		prompt += "\n\n" + AGENT_TOOL_CALL_ORDER
	if history.SystemPromptEnabled and history.HasUsedSystemPrompt and not history.HistoryItemList.is_empty():
		var first: ChatHistoryItem = history.HistoryItemList[0]
		if first.Role == ChatHistoryItem.ChatRole.SYSTEM:
			prompt += ("\n\n## Additional Instructions\n" if not prompt.is_empty() else "") + first.Message
	return prompt


## One model budget for normal sends and agent continuations. Compaction compares
## INPUT with the threshold; the hard stop includes the reserved output tokens.
func check_agent_context_limits(history: ChatHistory, prepared_prompt: Array = [], provider_override: BaseProvider = null, request_options: Variant = null) -> Dictionary:
	var provider: BaseProvider = provider_override if provider_override != null else history.provider
	if not is_instance_valid(provider):
		return {"ok": false, "warning": false, "message": "Select a model before sending."}
	var context := GenerationOptions.context_for(provider)
	if not context.success:
		return {"ok": false, "warning": false, "message": str(context.error_message)}
	var values: Dictionary = context.values
	var window: int = values.context_window
	var threshold: int = values.auto_compact_at
	var reserve: int = values.get("max_output_tokens", 0)
	if provider is CoreProvider:
		var request: Dictionary = GenerationOptions.request_from_history(history) if request_options == null else request_options
		var resolved := GenerationOptions.for_provider(provider, GenerationOptions.chat_params(history, provider, request))
		if not resolved.success:
			return {"ok": false, "warning": false, "message": str(resolved.error_message)}
		var payload: Dictionary = resolved.payload
		var output: int = payload.get("max_tokens", reserve)
		reserve = output
	var estimate := _context_input_estimate(history, prepared_prompt, provider)
	var estimated: int = estimate.input
	var fits := estimated + reserve <= window
	return {"ok": fits, "warning": estimated >= threshold,
		"message": "" if fits else "Context budget exceeded: ~%d input + %d reserved output > %d tokens. Compact the chat or lower max output tokens." % [estimated, reserve, window],
		"estimated_tokens": estimated, "summarize_threshold": threshold,
		"output_reserve": reserve, "context_window": window, "fixed_tokens": estimate.fixed}


## Build fresh notes once, compact against the actual outgoing input, then
## rebuild from the same prepared notes. All sends still use the final hard gate.
func _prepare_context(history: ChatHistory, append_item: ChatHistoryItem, refresh_detached: bool, turn_token: int, predicate: Callable = Callable(), recovery_note: String = "") -> Array[Variant]:
	var prompt := await create_prompt(append_item, refresh_detached, history.provider, predicate, history, turn_token)
	if _turn_stopped(history, turn_token) or not _prompt_refusal(prompt).is_empty():
		return prompt
	# create_prompt's public signature stays stable. Its per-turn receipt is
	# consumed immediately after the await, before another event can replace it.
	var prepared: Dictionary = history.get_meta("context_prepared_append", {})
	var prepared_item: ChatHistoryItem = append_item
	if prepared.get("turn") == turn_token:
		prepared_item = prepared.get("item")
		history.remove_meta("context_prepared_append")
	var has_new_message := append_item != null
	if not recovery_note.is_empty():
		prompt = _rebuild_prepared_prompt(history, prepared_item, has_new_message, predicate, recovery_note)
	var status := check_agent_context_limits(history, prompt)
	if status.warning:
		var estimated: int = status.estimated_tokens
		var threshold: int = status.summarize_threshold
		if history.tool_memory_manager.retire_for_budget(history, history.provider, estimated,
				maxi(1, int(threshold * 0.5)), predicate):
			prompt = _rebuild_prepared_prompt(history, prepared_item, has_new_message, predicate, recovery_note)
			status = check_agent_context_limits(history, prompt)
	if status.warning or not status.ok:
		var had_view := not history.LeftViewId.is_empty()
		var compacted := await compact_chat(history, 0, turn_token)
		if _turn_stopped(history, turn_token):
			return []
		if compacted or had_view:
			prompt = _rebuild_prepared_prompt(history, prepared_item, has_new_message, predicate, recovery_note)
	elif history.has_meta("compaction_no_progress"):
		history.remove_meta("compaction_no_progress")
	return prompt


func _rebuild_prepared_prompt(history: ChatHistory, prepared_item: ChatHistoryItem, has_new_message: bool, predicate: Callable,
		recovery_note: String) -> Array[Variant]:
	var provider := history.provider
	var prompt := _build_history_list_with_system_prompt(history, provider, _context_system_prompt(history),
		predicate, history.AgentModeEnabled)
	var new_message_index := prompt.size() if has_new_message else -1
	if prepared_item != null:
		var formatted: Variant = provider.Format(prepared_item)
		if formatted != null:
			prompt.append(formatted)
	_append_prompt_context(history, provider, prompt, not predicate.is_valid(), new_message_index, recovery_note)
	return prompt


func _append_prompt_context(history: ChatHistory, provider: BaseProvider, prompt: Array[Variant],
		include_history_evidence: bool, new_message_index: int, recovery_note: String = "") -> void:
	var text := history.tool_memory_manager.prompt_context_tail(history, include_history_evidence)
	if not recovery_note.is_empty():
		text = recovery_note if text.is_empty() else text + "\n\n" + recovery_note
	var view_context := ""
	if SingletonObject.chat != null:
		view_context = SingletonObject.chat.left_view_request_context(history)
	if not view_context.is_empty():
		text = view_context if text.is_empty() else text + "\n\n" + view_context
	if not text.is_empty():
		var item := ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT, ChatHistoryItem.ChatRole.USER, text, true)
		var formatted: Variant = provider.Format(item)
		if formatted != null:
			if not view_context.is_empty() and new_message_index >= 0:
				prompt.insert(new_message_index, formatted)
			else:
				prompt.append(formatted)


## Keep complete recent exchanges up to half the model's threshold, always at
## least the last exchange. Explicit keep_recent callers retain that minimum.
func _compaction_boundary(history: ChatHistory, keep_recent: int = 0) -> int:
	var items: Array[ChatHistoryItem] = history.HistoryItemList
	var start := 1 if not items.is_empty() and items[0].Role == ChatHistoryItem.ChatRole.SYSTEM else 0
	var context := GenerationOptions.context_for(history.provider)
	if not context.success:
		return start
	var values: Dictionary = context.values
	var threshold: int = values.auto_compact_at
	var budget := maxi(1, int(threshold * 0.5))
	var boundary := items.size()
	var tokens := 0
	for i in range(items.size() - 1, start - 1, -1):
		var item: ChatHistoryItem = items[i]
		tokens += item.context_input_tokens()
		if not _starts_context_exchange(item):
			continue
		if boundary == items.size() or tokens <= budget or items.size() - boundary < keep_recent:
			boundary = i
		else:
			break
	if boundary == items.size():
		return start
	# A tool call and any of its results must remain on the same side, even
	# for imported histories whose tool pairs straddle a user message.
	var changed := true
	while changed and boundary > start:
		changed = false
		var call_positions: Dictionary[String, int] = {}
		for i in range(start, items.size()):
			var item: ChatHistoryItem = items[i]
			for tool_call: Dictionary in item.ToolCalls:
				var call_id := str(tool_call.get("id", ""))
				if not call_id.is_empty():
					call_positions[call_id] = i
		for i in range(start, items.size()):
			var item: ChatHistoryItem = items[i]
			if item.Role != ChatHistoryItem.ChatRole.TOOL or not call_positions.has(item.ToolCallId):
				continue
			var call_position: int = call_positions[item.ToolCallId]
			var earliest := mini(i, call_position)
			var latest := maxi(i, call_position)
			if earliest < boundary and latest >= boundary:
				boundary = earliest
				while boundary > start and not _starts_context_exchange(items[boundary]):
					boundary -= 1
				changed = true
	return boundary


func _starts_context_exchange(item: ChatHistoryItem) -> bool:
	# A tool chain shares one display accumulator. Keep its entire user exchange
	# so hidden continuations never outlive the accumulator in saved history.
	return item.Role == ChatHistoryItem.ChatRole.USER


## Compact older exchanges using THIS history's provider and archive to Ledger.
## keep_recent=0 selects the token budget; positive values add a message minimum.
func compact_chat(history: ChatHistory, keep_recent: int = 0, turn_token: int = -1) -> bool:
	if not ModelResolver.unavailable_message(history.provider).is_empty():
		return false
	if turn_token >= 0:
		if _turn_stopped(history, turn_token):
			return false
		return await _compact_chat_locked(history, keep_recent, turn_token)
	# Manual/MCP compaction owns the same lock as sends. No await occurs
	# between checking busy and claiming it, so arrivals join the existing queue.
	if history.is_request_active:
		return false
	var owned_token := _begin_chat_turn(history)
	_silence_turn(history, owned_token)
	var compacted := await _compact_chat_locked(history, keep_recent, owned_token)
	_release_chat_turn(history, owned_token)
	return compacted


func _compact_chat_locked(history: ChatHistory, keep_recent: int, turn_token: int) -> bool:
	var item_count := history.HistoryItemList.size()
	var has_system_prompt := not history.HistoryItemList.is_empty() and history.HistoryItemList[0].Role == ChatHistoryItem.ChatRole.SYSTEM
	var summarize_start := 1 if has_system_prompt else 0
	var summarize_end := _compaction_boundary(history, keep_recent)
	var status := check_agent_context_limits(history)
	if not status.has("summarize_threshold"):
		return false
	var threshold: int = status.summarize_threshold
	var fixed: int = status.fixed_tokens
	var compactable := 0
	var projected: Array = history.tool_memory_manager.project(history, history.provider)
	for i in range(summarize_start, summarize_end):
		var item: ChatHistoryItem = projected[i]
		compactable += item.context_input_tokens()
	if fixed >= threshold:
		_compaction_no_progress(history, "System instructions and tools already reach the auto-compact threshold.")
		return false
	if summarize_end <= summarize_start or compactable < ceili(threshold * 0.25):
		_compaction_no_progress(history, "Keeping the last complete exchange leaves too little earlier context to compact.")
		return false
	if history.has_meta("compaction_no_progress"):
		history.remove_meta("compaction_no_progress")

	# Build conversation text for LLM summarization and naive fallback
	var conversation_text: PackedStringArray = []
	var summary_parts: PackedStringArray = []
	var tool_calls_count := 0
	var user_messages_count := 0
	var assistant_messages_count := 0
	var earlier_cost_usd: float = 0.0

	for i in range(summarize_start, summarize_end):
		var item: ChatHistoryItem = history.HistoryItemList[i]
		earlier_cost_usd += maxf(item.RecordedCostUsd, 0.0)
		for note: Variant in item.InjectedNotes:
			if note is String:
				conversation_text.append("Reference: %s" % note)
		match item.Role:
			ChatHistoryItem.ChatRole.USER:
				user_messages_count += 1
				conversation_text.append("User: %s" % item.Message.substr(0, 1000))
				var excerpt = item.Message.substr(0, 200)
				if item.Message.length() > 200:
					excerpt += "..."
				summary_parts.append("User: %s" % excerpt)
			ChatHistoryItem.ChatRole.MODEL, ChatHistoryItem.ChatRole.ASSISTANT:
				assistant_messages_count += 1
				conversation_text.append("Assistant: %s" % item.Message.substr(0, 1000))
				if item.IsToolCall:
					tool_calls_count += item.ToolCalls.size()
					for tc in item.ToolCalls:
						summary_parts.append("Called tool: %s" % tc.get("name", "unknown"))
						conversation_text.append("  [Tool call: %s]" % tc.get("name", "unknown"))
			ChatHistoryItem.ChatRole.TOOL:
				summary_parts.append("Tool result received: %s" % item.ToolName)
				conversation_text.append("Tool result (%s): %s" % [item.ToolName, item.Message.substr(0, 500)])

	# Try LLM summarization, fall back to naive
	var summary := await _try_llm_summarize(history, conversation_text, summarize_end - summarize_start)
	if turn_token >= 0 and _turn_stopped(history, turn_token):
		return false
	var summary_text: String = summary.get("text", "")
	var summary_cost_usd: float = summary.get("cost_usd", 0.0)
	earlier_cost_usd += summary_cost_usd
	var summary_source: String = "model" if not summary_text.is_empty() else "fallback"
	if summary_text.is_empty():
		# Naive fallback
		summary_text = """### Conversation Summary ###
This summarizes %d earlier messages in this conversation.
- User messages: %d
- Assistant responses: %d
- Tool calls made: %d

Key points from earlier conversation:
%s
### End Summary ###""" % [
			summarize_end - summarize_start,
			user_messages_count,
			assistant_messages_count,
			tool_calls_count,
			"\n".join(summary_parts)
		]

	# Store originals in Ledger before discarding
	var ledger_entry: LedgerEntry = null
	if SingletonObject.ledger_manager:
		ledger_entry = LedgerEntry.new()
		ledger_entry.chat_id = history.HistoryId
		ledger_entry.chat_name = history.HistoryName
		ledger_entry.timestamp = Time.get_datetime_string_from_system(false)
		ledger_entry.message_range = "messages %d-%d" % [summarize_start + 1, summarize_end]
		ledger_entry.summary_text = summary_text
		ledger_entry.summary_source = summary_source
		for i in range(summarize_start, summarize_end):
			var item: ChatHistoryItem = history.HistoryItemList[i]
			ledger_entry.original_messages.append(item.ledger_original())
		SingletonObject.ledger_manager.add_entry(ledger_entry)

	# Inject summary as reference information on the first USER message in kept history,
	# using the same InjectedNotes pattern as note injection to avoid user-user turns.
	var ledger_ref := ""
	if ledger_entry:
		ledger_ref = "\nOriginals archived: [Ledger:%s]" % ledger_entry.id
	var injection_text: String = summary_text + ledger_ref

	# Rebuild history: [system_prompt?] + [recent messages with summary injected]
	var new_history: Array[ChatHistoryItem] = []
	if has_system_prompt:
		new_history.append(history.HistoryItemList[0])
	var injected := false
	for i in range(summarize_end, item_count):
		var item: ChatHistoryItem = history.HistoryItemList[i]
		if not injected and item.Role == ChatHistoryItem.ChatRole.USER:
			item.CompactionNotes.append(injection_text)
			item.InjectedNotes.append(injection_text)
			if earlier_cost_usd > 0.0:
				item.add_recorded_cost(earlier_cost_usd)
				if is_instance_valid(item.rendered_node):
					item.rendered_node.render()
			injected = true
		new_history.append(item)
	# If no USER message found in kept history, create one to carry the summary
	if not injected:
		var summary_item := ChatHistoryItem.new()
		summary_item.Role = ChatHistoryItem.ChatRole.USER
		summary_item.Message = ""
		summary_item.CompactionNotes.append(injection_text)
		summary_item.InjectedNotes.append(injection_text)
		summary_item.provider = history.provider
		if earlier_cost_usd > 0.0:
			summary_item.add_recorded_cost(earlier_cost_usd)
		new_history.insert(1 if has_system_prompt else 0, summary_item)

	# Only archived nodes leave the view. The live accumulator and all retained
	# nodes keep their identity during a tool chain and after a tab reopen.
	for i in range(summarize_start, summarize_end):
		var archived: ChatHistoryItem = history.HistoryItemList[i]
		if is_instance_valid(archived.rendered_node):
			archived.rendered_node.queue_free()
	history.HistoryItemList = new_history
	if is_instance_valid(history.VBox):
		var box: VBoxChat = history.VBox
		for item: ChatHistoryItem in new_history:
			if item.Visible and not is_instance_valid(item.rendered_node):
				var node: MessageMarkdown = box.add_history_item(item)
				if node != null:
					box.move_child(node, new_history.find(item))
		var archive_notice := " Ledger: full text; large tool results by reference; images marked as omitted." if ledger_entry else ""
		box.add_program_message("Compacted %d earlier messages.%s" % [summarize_end - summarize_start, archive_notice])

	var compacted_count = summarize_end - summarize_start
	print("[Compact] Compacted %d messages into 1. New history size: %d%s" % [
		compacted_count, new_history.size(),
		" (Ledger: %s)" % ledger_entry.id if ledger_entry else ""
	])
	SingletonObject.create_toast_notification(
		"Compacted %d messages" % compacted_count,
		ToastNotification.Type.SUCCESS
	)
	return true


## One notice per no-progress episode; a successful eligibility check resets it.
func _compaction_no_progress(history: ChatHistory, reason: String) -> void:
	if history.has_meta("compaction_no_progress"):
		return
	history.set_meta("compaction_no_progress", true)
	if is_instance_valid(history.VBox):
		history.VBox.add_program_message("Auto-compact skipped: %s" % reason)


## Attempt LLM summarization with the history being compacted, including when
## another chat is currently on screen. Failure uses the existing naive summary.
func _try_llm_summarize(history: ChatHistory, conversation_parts: PackedStringArray, msg_count: int) -> Dictionary:
	if not is_instance_valid(history.provider):
		return {}

	var result := await _summarize_conversation_with_provider(
		history.provider, conversation_parts, msg_count, history.HistoryId)
	var usage: Dictionary = result.get("usage", {})
	var cost_usd: float = usage.get("cost_usd", 0.0)

	if not result.get("ok", false):
		var reason: String = str(result.get("error_code", "failed"))
		if reason.length() > 64 or not (reason.is_valid_identifier() or reason.is_valid_int()):
			reason = "failed"
		print("[Compact] Summary fallback: %s" % reason)
		return {"cost_usd": cost_usd}

	var summary_text := str(result.get("text", ""))
	print("[Compact] LLM summarization succeeded (%d chars)" % summary_text.length())
	return {
		"text": "### Conversation Summary (LLM) ###\n%s\n### End Summary ###" % summary_text,
		"cost_usd": cost_usd,
	}


## Shared summarization core — ONE generate_content call over a prepared
## transcript. Extracted from _try_llm_summarize (compact_chat path) so the
## summarize-to-note flow (chat-passthrough W6) reuses the exact same engine
## with a different provider instead of duplicating a parallel path.
## Returns {ok: bool, text: String, error: String}.
func _summarize_conversation_with_provider(provider: BaseProvider, conversation_parts: PackedStringArray, msg_count: int, cost_history_id: String = "", prompt_override: String = "") -> Dictionary:
	var unavailable := ModelResolver.unavailable_message(provider)
	if not unavailable.is_empty():
		return {"ok": false, "text": "", "error": unavailable, "error_code": "model_not_available"}
	var transcript := "\n".join(conversation_parts)
	var prompt_text: String
	if prompt_override.is_empty():
		prompt_text = "Summarize this conversation segment of %d messages. Preserve: key decisions, facts learned, action items, important code snippets, and any unresolved questions. Be concise but complete.\n\n%s" % [msg_count, transcript]
	else:
		# User-editable prompt: append the transcript instead of %-formatting it,
		# so a prompt without %d/%s placeholders can't break the call.
		prompt_text = "%s\n\n%s" % [prompt_override, transcript]

	# Build a minimal prompt for the provider
	var prompt_item = ChatHistoryItem.new()
	prompt_item.Role = ChatHistoryItem.ChatRole.USER
	prompt_item.Message = prompt_text
	prompt_item.provider = provider

	var prompt_list: Array[Variant] = []
	var formatted = provider.Format(prompt_item)
	if formatted:
		prompt_list.append(formatted)

	if prompt_list.is_empty():
		return {"ok": false, "text": "", "error": "prompt_format_failed", "error_code": "prompt_format_failed"}

	var saved_tools: Array[Dictionary] = []
	if "available_tools" in provider:
		var tools_value: Variant = provider.get("available_tools")
		if tools_value is Array:
			var tools_array: Array = tools_value
			saved_tools.assign(tools_array)

	# Disable tools for this request — summarization is a plain completion.
	# (Tools are re-set on the next regular chat call.)
	if provider.has_method("set_tools"):
		var empty_tools: Array[Dictionary] = []
		provider.set_tools(empty_tools)

	var previous_chat_id := provider.chat_id
	provider.chat_id = cost_history_id
	var request: Dictionary = {}
	if provider is CoreProvider:
		var core_provider: CoreProvider = provider
		if core_provider.supports_async_chat():
			# Use the normal job constructor/transport without persisting this
			# side request as a main reply that would resume on project reopen.
			var summary_item := ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT, ChatHistoryItem.ChatRole.MODEL)
			summary_item.provider = core_provider
			request["_core_chat_job"] = core_provider.create_chat_job(summary_item, Callable(), Callable())
	var bot_response: BotResponse = await provider.generate_content(prompt_list, request)
	provider.chat_id = previous_chat_id
	if provider.has_method("set_tools"):
		provider.call("set_tools", saved_tools)
	if bot_response == null:
		return {"ok": false, "text": "", "error": "no_response", "error_code": "no_response", "usage": {"available": false}}
	var usage := {"available": true, "prompt_tokens": bot_response.prompt_tokens, "completion_tokens": bot_response.completion_tokens}
	if SingletonObject.cost_tracker and not cost_history_id.is_empty():
		usage["cost_usd"] = SingletonObject.cost_tracker.record_chat_cost(
			bot_response, cost_history_id, "compaction_summary")
	if not bot_response.error.is_empty():
		return {"ok": false, "text": "", "error": bot_response.error,
			"error_code": str(bot_response.get_meta("error_code", "request_failed")), "usage": usage}
	if bot_response.text.is_empty():
		return {"ok": false, "text": "", "error": "empty_response_text", "error_code": "empty", "usage": usage}


	return {"ok": true, "text": bot_response.text, "error": "", "usage": usage}


## Check tool arguments for paths and validate against allowed directories.
## Returns error dict if blocked, null if allowed.
func check_tool_path_permissions(tool_name: String, tool_args: Dictionary, allowed_dirs: Array[String]) -> Variant:
	if allowed_dirs.is_empty():
		return null  # No restrictions

	# Tools that operate on paths
	var path_tools = ["read", "write", "edit", "glob", "grep", "bash"]
	if tool_name not in path_tools:
		return null  # Tool doesn't use paths

	# Check "path" argument
	if tool_args.has("path"):
		var path_arg = str(tool_args.get("path", ""))
		if not is_path_allowed(path_arg, allowed_dirs):
			return {"error": "Path not allowed: %s" % path_arg, "blocked_by": "AllowedDirectories"}

	# For bash, check if command might access restricted paths
	# (This is a basic check - bash commands are harder to restrict)
	if tool_name == "bash" and tool_args.has("command"):
		var _cmd = str(tool_args.get("command", ""))
		# Skip path checking for bash - it's too complex to parse reliably
		# The user should disable bash entirely if they want strict path control
		pass

	return null  # Allowed

# Extract common functionality for handling user history item creation
func create_user_history_item(text: String) -> ChatHistoryItem:
	return ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT,
							   ChatHistoryItem.ChatRole.USER,
							   text)

# Handle human provider message creation
func handle_human_provider_message(history: ChatHistory, user_history_item: ChatHistoryItem,
		send_id: int = 0, turn_token: int = -1) -> void:
	var notes_history: ChatHistory = history if turn_token >= 0 else SingletonObject.ChatList[SingletonObject.Chats.current_tab]
	var working_memory: Array = await SingletonObject.notes_container.to_prompt(notes_history.provider, false, notes_history.HistoryId)
	if turn_token >= 0 and (_turn_stopped(history, turn_token) or not is_instance_valid(history.VBox)):
		_settle_box_send(history, send_id, "stopped")
		return
	
	# Append working memory to the user history item
	if working_memory:
		user_history_item.InjectedNotes = working_memory
	
	# Handle and append user message
	history.HistoryItemList.append(user_history_item)
	_settle_box_send(history, send_id)
	var usr_msg_node: = history.VBox.add_history_item(user_history_item)
	usr_msg_node.regeneratable = true
	usr_msg_node.render()
	
	# Handle and add empty model message
	var mdl_history_item: = ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT,
												ChatHistoryItem.ChatRole.MODEL,
												"")
	mdl_history_item.provider = history.provider
	# Also append working memory to the model's history item for context
	if working_memory:
		mdl_history_item.InjectedNotes = working_memory
	
	history.HistoryItemList.append(mdl_history_item)
	var mdl_msg_node: = history.VBox.add_history_item(mdl_history_item)
	mdl_msg_node.regeneratable = false
	mdl_msg_node.editable = true
	mdl_msg_node.render()
	mdl_msg_node.set_edit()

# Create and setup a model message node
func create_model_message_node(history: ChatHistory, dummy_item: ChatHistoryItem) -> Control:
	var model_msg_node = history.VBox.add_history_item(dummy_item)
	latest_msg = model_msg_node
	model_msg_node.loading = true
	return model_msg_node

static func _is_cancelled_response(bot_response: BotResponse) -> bool:
	return str(bot_response.get_meta("error_code", "")) == "cancelled" or str(bot_response.error) == "Request cancelled."


## Why `history_list` must not be sent to `provider`, as {code, message}; empty
## when it may be. The gate generate_content_from_provider applies, and the one
## a box send's admission follows.
static func _dispatch_refusal(provider: BaseProvider, history_list: Array) -> Dictionary:
	var unavailable := ModelResolver.unavailable_message(provider)
	if not unavailable.is_empty():
		return {"code": "model_not_available", "message": unavailable}
	var refusal := _prompt_refusal(history_list)
	if not refusal.is_empty():
		return {"code": "system_prompt_unavailable", "message": refusal}
	if not provider is PluginProvider and not SingletonObject.is_provider_enabled(provider.PROVIDER):
		return {"code": "provider_disabled",
			"message": "%s is disabled" % SingletonObject.get_provider_display_name(provider.PROVIDER)}
	return {}


# Generate content from provider
func generate_content_from_provider(history: ChatHistory, history_list: Array, request_options: Variant = null, provider_override: BaseProvider = null, pending_item: ChatHistoryItem = null) -> Variant:
	var turn_token := history.request_turn_token
	var panel_owned := _turn_uses_left_view(history, turn_token)
	var provider: BaseProvider = provider_override if provider_override != null else history.provider
	print("[ChatPane] generate_content_from_provider called, provider: %s" % provider.provider_name)
	var bot_response: BotResponse

	# Set chat_id on provider for budget enforcement
	provider.chat_id = history.HistoryId

	var request: Dictionary = GenerationOptions.request_from_history(history) if request_options == null else request_options
	var on_notice := SingletonObject.create_toast_notification.bind(ToastNotification.Type.WARNING)
	if not provider.generation_options_notice.is_connected(on_notice):
		provider.generation_options_notice.connect(on_notice)
	var optional_params := GenerationOptions.chat_params(history, provider, request)

	# Reasoning-summary preference (ChatGPT). Duck-typed so only providers that
	# expose the field react — no provider-type coupling in ChatPane.
	if "request_reasoning_summary" in provider:
		provider.request_reasoning_summary = history.ReasoningSummary

	var refusal := _dispatch_refusal(provider, history_list)
	if refusal.is_empty():
		var context_status := check_agent_context_limits(history, history_list, provider, request)
		if not context_status.ok:
			refusal = {"code": "context_budget_exceeded", "message": context_status.message}
	if not refusal.is_empty():
		bot_response = BotResponse.new()
		bot_response.provider = provider
		bot_response.error = str(refusal["message"])
		bot_response.set_meta("error_code", str(refusal["code"]))
	elif provider is CoreProvider and (provider.supports_async_chat() or pending_item != null and not pending_item.PendingJob.is_empty()):
		bot_response = await _generate_core_job(history, provider, history_list, optional_params, pending_item)
	else:
		bot_response = await provider.generate_content(history_list, optional_params)
	if (not panel_owned or not _turn_stopped(history, turn_token)) and bot_response and not str(bot_response.error).is_empty():
		if provider_override == null or provider_override == history.provider:
			ModelResolver.show_provider_refusal(str(bot_response.get_meta("error_code", "")), str(bot_response.error))
		var failed_response: BotResponse = bot_response
		history.termination_reason = "cancelled" if _is_cancelled_response(failed_response) else "error"
		history.termination_message = str(bot_response.error)

	# Record cost with chat context
	_record_reply_cost(SingletonObject.cost_tracker, bot_response, history.HistoryId)

	print("[ChatPane] generate_content_from_provider returning bot_response (null=%s)" % (bot_response == null))
	return bot_response


static func _record_reply_cost(tracker: CostTracker, response: BotResponse, chat_id: String) -> void:
	if tracker != null and response != null:
		response.recorded_cost_usd = tracker.record_chat_cost(response, chat_id)

# Process bot response into chat history item
func _checkpoint_core_job(_item: ChatHistoryItem) -> void:
	# PendingJob is serialized by the existing project history owner.
	SingletonObject.save_state(false)

func _core_job_status(phase: String, last_seq: int, item: ChatHistoryItem, status: Dictionary) -> void:
	status["phase"] = phase
	status["last_seq"] = last_seq
	_update_core_job_status(item, status)

func _update_core_job_status(item: ChatHistoryItem, status: Dictionary) -> void:
	if is_instance_valid(item.rendered_node):
		var started_at: float = float(status["started_at"])
		var submitted_at: Variant = item.PendingJob.get("submitted_at")
		if (submitted_at is int or submitted_at is float) and is_finite(float(submitted_at)) and float(submitted_at) > 0.0:
			started_at = float(submitted_at)
		var elapsed: int = maxi(0, int(Time.get_unix_time_from_system() - started_at))
		var elapsed_text: String = "%d:%02d" % [int(float(elapsed) / 60.0), elapsed % 60]
		if elapsed >= 3600:
			elapsed_text = "%d:%02d:%02d" % [int(float(elapsed) / 3600.0), int(float(elapsed % 3600) / 60.0), elapsed % 60]
		var text: String = "Queued… · %s" % elapsed_text
		var phase: String = str(status["phase"])
		if phase in ["reasoning", "answer"]:
			text = "%s · chunk %d · %s" % ["Thinking" if phase == "reasoning" else "Writing",
				int(status["last_seq"]), elapsed_text]
		if status["text"] != text:
			status["text"] = text
			item.rendered_node.set_loading_status(text)

func _generate_core_job(history: ChatHistory, provider: CoreProvider, prompt: Array,
		params: Dictionary, existing: ChatHistoryItem = null) -> BotResponse:
	var item: ChatHistoryItem = existing if existing != null else ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT, ChatHistoryItem.ChatRole.MODEL)
	item.provider = provider
	item.Complete = false
	var attached: bool = not history.HistoryItemList.has(item)
	if attached:
		history.HistoryItemList.append(item)
	var created_node: bool = false
	if not is_instance_valid(item.rendered_node) and is_instance_valid(history.VBox):
		history.VBox.add_history_item(item)
		created_node = true
	if is_instance_valid(item.rendered_node):
		item.rendered_node.loading_append = false
		item.rendered_node.loading = true
	# Legacy pending items have no submitted_at, so their clock starts on resume.
	var status: Dictionary = {"phase": "", "last_seq": 0, "started_at": Time.get_unix_time_from_system(), "text": ""}
	var status_timer := Timer.new()
	status_timer.wait_time = 1.0
	status_timer.timeout.connect(_update_core_job_status.bind(item, status))
	add_child(status_timer)
	status_timer.start()
	_update_core_job_status(item, status)
	var report := _turn_report(history, history.request_turn_token)
	if report != null:
		report.pending_core_item = item
	var job: CoreChatJob = provider.create_chat_job(item, _checkpoint_core_job, _core_job_status.bind(item, status))
	var request: Dictionary = params.duplicate()
	request["_core_chat_job"] = job
	var response: BotResponse = await provider.generate_content(prompt, request)
	if is_instance_valid(status_timer):
		status_timer.stop()
		status_timer.queue_free()
	if is_instance_valid(item.rendered_node):
		item.rendered_node.clear_loading_status()
	if item.PendingJob.is_empty():
		if attached or item.RequestCancelled:
			history.HistoryItemList.erase(item)
		if (created_node or item.RequestCancelled) and is_instance_valid(item.rendered_node):
			item.rendered_node.queue_free()
	return response

func _resume_core_jobs(history: ChatHistory) -> void:
	if history.is_request_active:
		return
	for item: ChatHistoryItem in history.HistoryItemList.duplicate():
		if item.PendingJob.is_empty():
			continue
		if item.is_cancelled_core_job():
			_reconcile_stopped_core_job(history, item)
			continue
		if not history.provider is CoreProvider:
			continue
		var token: int = _begin_chat_turn(history)
		var user: ChatHistoryItem = null
		for earlier: ChatHistoryItem in history.HistoryItemList:
			if earlier == item:
				break
			if earlier.Role == ChatHistoryItem.ChatRole.USER:
				user = earlier
		_turn_report(history, token).submitted_user = user
		history.provider.chat_id = history.HistoryId
		var response: BotResponse = await _generate_core_job(history, history.provider, [], {}, item)
		_record_reply_cost(SingletonObject.cost_tracker, response, history.HistoryId)
		if _turn_stopped(history, token):
			return
		_note_turn_response(history, token, item, response)
		item.Message = response.text
		item.Error = response.error
		item.Reasoning = response.reasoning
		item.ToolCalls = response.tool_calls
		item.IsToolCall = response.has_tool_calls()
		item.Complete = response.complete
		item.InputTokens = response.prompt_tokens
		item.OutputTokens = response.completion_tokens
		item.add_recorded_cost(response.recorded_cost_usd)
		if is_instance_valid(item.rendered_node):
			item.rendered_node.loading = false
			item.rendered_node.loading_append = false
			item.rendered_node.render()
		if history.AgentModeEnabled and response.error.is_empty() and response.has_tool_calls() and user != null:
			if history.provider.has_method("set_tools"):
				var tools: Array[Dictionary] = SingletonObject.get_mcp_manager().get_tools_for_chat(history)
				history.provider.set_tools(tools)
			_configure_tool_memory_manager(history)
			await handle_tool_calls(history, response.tool_calls, 0, item, user, null, token)
		_release_chat_turn(history, token)


func _reconcile_stopped_core_job(history: ChatHistory, item: ChatHistoryItem) -> void:
	# Reconcile against the Core job service even if the chat changed models.
	var provider := CoreProvider.new()
	var job := provider.create_chat_job(item, _checkpoint_core_job, Callable())
	await job.run({}, item, "")
	provider.free()
	history.HistoryItemList.erase(item)
	_checkpoint_core_job(item)


func _copy_plugin_reply_metadata(bot_response: BotResponse, item: ChatHistoryItem) -> void:
	for field: String in ["passthrough_question_options", "activity"]:
		if bot_response.hcp_data.has(field):
			var raw_entries: Variant = bot_response.hcp_data[field]
			if not raw_entries is Array:
				continue
			var entries: Array = raw_entries
			item.HcpData[field] = entries.duplicate(true)


func process_bot_response(bot_response: BotResponse, _history_provider: BaseProvider) -> ChatHistoryItem:
	var chi: ChatHistoryItem = ChatHistoryItem.new()

	if bot_response != null:
		chi.Id = bot_response.id
		chi.Role = ChatHistoryItem.ChatRole.MODEL
		chi.provider = _history_provider  # Use the chat's provider, not the response's — prevents format contamination across providers
		chi.Message = bot_response.text
		chi.Error = bot_response.error
		chi.Complete = bot_response.complete
		chi.OutputTokens = bot_response.completion_tokens
		chi.RecordedCostUsd = bot_response.recorded_cost_usd
		_copy_plugin_reply_metadata(bot_response, chi)
		if bot_response.has_reasoning():
			chi.Reasoning = bot_response.reasoning
		# Transient raw reasoning for same-model replay in the agent tool loop.
		chi.ReasoningRaw = bot_response.reasoning_raw
		if bot_response.image:
			chi.Images = ([bot_response.image] as Array[Image])

	return chi

# Update UI after receiving bot response
func _accumulate_cache_telemetry(bot_response: BotResponse, history: ChatHistory) -> void:
	if bot_response.cache_creation_tokens > 0 or bot_response.cache_read_tokens > 0:
		var telemetry := history.AgentContextTelemetry.duplicate(true)
		telemetry["cache_creation_tokens"] = int(telemetry.get("cache_creation_tokens", 0)) + bot_response.cache_creation_tokens
		telemetry["cache_read_tokens"] = int(telemetry.get("cache_read_tokens", 0)) + bot_response.cache_read_tokens
		history.AgentContextTelemetry = telemetry


## Bug 019e5bc8: when a user stops a hung chat and dispatches a new one,
## _on_audio_stop_1_pressed queue_free's the loading model_msg_node, but
## the awaiting coroutine in execute_regular_chat / execute_hcp_chat /
## worker chat keeps a stale reference. Late provider responses then
## resume the zombie coroutine, which calls update_ui_after_response with
## freed UI args → exception. Centralize the freed-node check here.
static func _are_ui_args_valid(user_history_item, user_msg_node, model_msg_node) -> bool:
	return is_instance_valid(user_history_item) \
		and is_instance_valid(user_msg_node) \
		and is_instance_valid(model_msg_node)


func update_ui_after_response(user_history_item: ChatHistoryItem, user_msg_node: Control,
							 model_msg_node: Control, chi: ChatHistoryItem,
							 bot_response: BotResponse, history: ChatHistory, turn_token: int = -1, origin: Dictionary = {}) -> void:
	var speech_origin: Dictionary = _turn_origin(history, turn_token) if turn_token >= 0 else origin.duplicate(true)
	var left_view_owned := _turn_uses_left_view(history, turn_token)
	var report := _turn_report(history, turn_token)
	var sequential := report != null and report.sequential
	if not _are_ui_args_valid(user_history_item, user_msg_node, model_msg_node):
		push_warning("[ChatPane] update_ui_after_response: late response dropped — UI node freed (bug 019e5bc8, likely stop+redispatch)")
		return
	if bot_response != null:
		# Update user message node with input tokens (prompt tokens for this turn)
		user_history_item.InputTokens = bot_response.prompt_tokens
		if bot_response.recorded_cost_usd >= 0.0:
			user_history_item.add_recorded_cost(0.0)
		_accumulate_cache_telemetry(bot_response, history)
		user_msg_node.render()

		# Change the history item and the message node will update itself
		model_msg_node.history_item = chi
		history.HistoryItemList.append(chi)
		_add_plugin_activity_card(chi, model_msg_node)

		## Inform the user history item that the response has arrived
		user_history_item.notify_response(chi, history)

		await get_tree().process_frame
		if sequential and (_turn_stopped(history, turn_token) or not is_instance_valid(model_msg_node)
				or not is_instance_valid(history.VBox)):
			return
		history.VBox.ensure_node_is_visible(model_msg_node)
		model_msg_node.loading = false
		model_msg_node.first_time_message = true

		_speak_chat_reply(history, chi, user_history_item.Message, model_msg_node, turn_token, speech_origin, left_view_owned)
	else:
		model_msg_node.queue_free()

	for i in SingletonObject.notes_container.get_tab_count():
		SingletonObject.notes_container.disable_notes(i)

	for i in SingletonObject.drawer_notes_container.get_tab_count():
		SingletonObject.drawer_notes_container.disable_notes(i)

	SingletonObject.clear_consumed_proxies(history.HistoryId)


## Same as update_ui_after_response but WITHOUT emitting response_arrived signal.
## Used for agent mode tool chains where we only want the signal at the end.
func update_ui_after_response_no_signal(user_history_item: ChatHistoryItem, user_msg_node: Control,
							 model_msg_node: Control, chi: ChatHistoryItem,
							 bot_response: BotResponse, history: ChatHistory, sequential_turn: int = -1) -> void:
	if not _are_ui_args_valid(user_history_item, user_msg_node, model_msg_node):
		push_warning("[ChatPane] update_ui_after_response_no_signal: late response dropped — UI node freed (bug 019e5bc8, likely stop+redispatch)")
		return
	if bot_response != null:
		# Update user message node with input tokens (prompt tokens for this turn)
		user_history_item.InputTokens = bot_response.prompt_tokens
		if bot_response.recorded_cost_usd >= 0.0:
			user_history_item.add_recorded_cost(0.0)
		_accumulate_cache_telemetry(bot_response, history)
		user_msg_node.render()

		# Change the history item and the message node will update itself
		model_msg_node.history_item = chi
		history.HistoryItemList.append(chi)

		# NOTE: We intentionally do NOT emit response_arrived here
		# It will be emitted when the tool chain completes

		await get_tree().process_frame
		if sequential_turn >= 0 and (_turn_stopped(history, sequential_turn)
				or not is_instance_valid(model_msg_node) or not is_instance_valid(history.VBox)):
			return
		history.VBox.ensure_node_is_visible(model_msg_node)
		model_msg_node.loading = false
		model_msg_node.first_time_message = true
	else:
		model_msg_node.queue_free()

	# Don't disable notes during tool chain - they stay disabled until chain completes


## add new chat
func _on_new_chat():
	if not SingletonObject.project_open_blocker(true).is_empty():
		return
	# Check if the selected model defaults to static tool mode → redirect to focused chat
	var selected_id := _provider_option_button.get_selected_id()
	if selected_id >= SingletonObject.DYNAMIC_MODEL_ID_BASE:
		var manager = SingletonObject.get_model_manager_for_id(selected_id)
		if manager and manager.get_tool_mode(selected_id) == "static":
			_on_focused_chat_pressed()
			return

	var last_chat_number: int = -1

	# reverse loop and find last largest number after the Chat string literal
	for i in range(get_tab_count()-1, -1, -1):
		var tab_title: = get_tab_title(i)
		
		if tab_title == "Chat":
			last_chat_number = max(last_chat_number, 0)
		
		elif tab_title.begins_with("Chat"):
			var suffix = tab_title.right(-"Chat".length()).strip_edges()
			
			if suffix.is_valid_int():
				last_chat_number = max(last_chat_number, int(suffix))

	var tab_name: = "Chat" if last_chat_number == -1 else "Chat %s" % (last_chat_number+1)

	var provider_obj: = _provider_option_button.get_selected_provider()

	if not provider_obj:
		provider_obj = SingletonObject.API_MODEL_PROVIDER_SCRIPTS[0].new()

	# use the provider currently set on this object
	var history: ChatHistory = ChatHistory.new(provider_obj)
	history.HistoryName = tab_name
	history.HistoryItemList = []
	# Set system prompt enabled based on whether provider requires it
	history.SystemPromptEnabled = provider_obj.requires_default_system_prompt
	SingletonObject.ChatList.append(history)
	render_history(history)

	current_tab = get_tab_count()-1

	# Inject default system prompt if provider requires it
	if provider_obj.requires_default_system_prompt:
		add_new_system_prompt_item(provider_obj.default_system_prompt)

	if get_tab_count() > 0:
		buffer_control_chats.hide()


## Open the Focused Chat popup to create a static-tool-mode chat.
func _on_focused_chat_pressed() -> void:
	if not _focused_chat_popup:
		_focused_chat_popup = FocusedChatPopup.new()
		add_child(_focused_chat_popup)
		_focused_chat_popup.focused_chat_requested.connect(_on_focused_chat_create)
	_focused_chat_popup.refresh()
	_focused_chat_popup.popup_centered()


## Create a focused chat from the popup's resolved config.
func _on_focused_chat_create(config: Dictionary) -> void:
	if not SingletonObject.project_open_blocker(true).is_empty():
		return
	# Generate tab name with "Focused" prefix
	# Use same "Chat N" naming as normal chats
	var last_chat_number: int = -1
	for i in range(get_tab_count() - 1, -1, -1):
		var tab_title := get_tab_title(i)
		if tab_title == "Chat":
			last_chat_number = max(last_chat_number, 0)
		elif tab_title.begins_with("Chat"):
			var suffix = tab_title.right(-"Chat".length()).strip_edges()
			if suffix.is_valid_int():
				last_chat_number = max(last_chat_number, int(suffix))
	var tab_name := "Chat" if last_chat_number == -1 else "Chat %s" % (last_chat_number + 1)

	var provider_obj := _provider_option_button.get_selected_provider()
	if not provider_obj:
		provider_obj = SingletonObject.API_MODEL_PROVIDER_SCRIPTS[0].new()

	var history: ChatHistory = ChatHistory.new(provider_obj)
	history.HistoryName = tab_name
	history.HistoryItemList = []
	history.SystemPromptEnabled = provider_obj.requires_default_system_prompt
	history.AgentModeEnabled = true

	# Static tool mode
	history.StaticToolMode = true
	var resolved_tools: Array[String] = []
	resolved_tools.assign(config.get("resolved_tools", []))
	history.ConfiguredTools = resolved_tools
	var skill_names: Array[String] = []
	skill_names.assign(config.get("skills", []))
	history.ConfiguredSkills = skill_names

	# Compute DisabledTools: everything NOT in ConfiguredTools + discovery tools
	var mcp: MCPManager = SingletonObject.get_mcp_manager()
	if mcp:
		var discovery_tools := ["minerva_tool_search", "minerva_list_skills", "minerva_get_skill"]
		var disabled: Array[String] = []
		for tool_def in mcp.tool_registry.values():
			var tool_name: String = str(tool_def.name)
			if tool_name not in resolved_tools or tool_name in discovery_tools:
				disabled.append(tool_name)
		history.DisabledTools = disabled

	# Inject skill instructions into agentic system prompt
	var instructions: String = config.get("instructions", "")
	if not instructions.is_empty():
		history.AgenticSystemPrompt = instructions

	SingletonObject.ChatList.append(history)
	render_history(history)
	current_tab = get_tab_count() - 1

	if provider_obj.requires_default_system_prompt:
		add_new_system_prompt_item(provider_obj.default_system_prompt)

	if get_tab_count() > 0:
		buffer_control_chats.hide()


#region Passthrough chat (chat-passthrough W2)

## Next "Chat N" tab name, mirroring the numbering used by _on_new_chat.
func _next_chat_tab_name() -> String:
	var last_chat_number: int = -1
	for i in range(get_tab_count() - 1, -1, -1):
		var tab_title := get_tab_title(i)
		if tab_title == "Chat":
			last_chat_number = max(last_chat_number, 0)
		elif tab_title.begins_with("Chat"):
			var suffix = tab_title.right(-"Chat".length()).strip_edges()
			if suffix.is_valid_int():
				last_chat_number = max(last_chat_number, int(suffix))
	return "Chat" if last_chat_number == -1 else "Chat %s" % (last_chat_number + 1)


## Build (model only, no UI) a passthrough ChatHistory bound to a registered
## plugin chat-provider entry. Returns null when the entry can't be resolved —
## the binding is contractual, so there is NO fallback provider here.
func _build_passthrough_history(entry_key: String, display_name: String, bound_terminal_id: String = "") -> ChatHistory:
	var cpr = SingletonObject.plugin_chat_provider_registry if "plugin_chat_provider_registry" in SingletonObject else null
	if cpr == null or not cpr.has_method("get_entry"):
		push_warning("[ChatPane] start_passthrough_chat: no plugin chat-provider registry available")
		return null
	var entry: Dictionary = cpr.get_entry(entry_key)
	if entry.is_empty():
		push_warning("[ChatPane] start_passthrough_chat: entry '%s' is not registered" % entry_key)
		return null

	var PluginProviderScript = load("res://Scripts/Services/Providers/PluginProvider.gd")
	var provider_obj: BaseProvider = PluginProviderScript.new()
	provider_obj.configure_from_entry(entry)

	var history: ChatHistory = ChatHistory.new(provider_obj)
	# The chat tab carries the launch dialog's session name — same name as the
	# terminal session/tab — so the pair is recognisable across panes. Generic
	# "Chat N" numbering is the no-name fallback only.
	history.HistoryName = display_name.strip_edges() if not display_name.strip_edges().is_empty() \
			else _next_chat_tab_name()
	history.HistoryItemList = []
	history.SystemPromptEnabled = provider_obj.requires_default_system_prompt
	history.PassthroughMode = true
	history.BoundTerminalId = bound_terminal_id
	history.PassthroughName = display_name if not display_name.is_empty() \
			else str(entry.get("display_name", "Passthrough"))
	return history


## Create a new passthrough chat bound to a plugin chat-provider entry (W2 stub
## flow; W3's launch dialog drives this API). The provider chooser ends up
## showing the bound entry and locked on it; the header shows the badge.
func start_passthrough_chat(entry_key: String, display_name: String, bound_terminal_id: String = "") -> ChatHistory:
	if not SingletonObject.project_open_blocker(true).is_empty():
		return null
	var history := _build_passthrough_history(entry_key, display_name, bound_terminal_id)
	if history == null:
		SingletonObject.ErrorDisplay("Passthrough unavailable",
			"Provider entry '%s' is not registered — is the plugin running?" % entry_key)
		return null

	SingletonObject.ChatList.append(history)
	render_history(history)
	current_tab = get_tab_count() - 1

	if history.provider.requires_default_system_prompt:
		add_new_system_prompt_item(history.provider.default_system_prompt)

	if get_tab_count() > 0:
		buffer_control_chats.hide()

	# Chooser must show + lock on the bound entry (tab-change glue also covers
	# later switches back to this tab).
	_update_passthrough_chooser_lock(current_tab)
	return history


## Lock/unlock the provider chooser based on whether the given tab is a
## passthrough chat. Called on tab changes and right after passthrough creation.
func _update_passthrough_chooser_lock(tab: int) -> void:
	if _provider_option_button == null:
		return
	if tab < 0 or tab >= SingletonObject.ChatList.size():
		if _provider_option_button.is_locked():
			_provider_option_button.set_locked(false)
		return
	var history = SingletonObject.ChatList[tab]
	if history.PassthroughMode:
		var entry_key := ""
		if history.provider != null and "entry_key" in history.provider:
			entry_key = str(history.provider.entry_key)
		_provider_option_button.lock_to_entry(entry_key, history.PassthroughName,
			"Passthrough chat — provider is fixed for this chat's life")
	elif _provider_option_button.is_locked():
		_provider_option_button.set_locked(false)


## Full launch path behind the W3 dialog: create/bind the chat (W2 core), store
## the relaunch affordance fields (T3 contract: restart = stored command + cwd
## into a FRESH session), and wire agent-exit surfacing at bind time.
func launch_passthrough_chat(entry_key: String, display_name: String,
		terminal_id: String, command: String = "", cwd: String = "") -> ChatHistory:
	var history := start_passthrough_chat(entry_key, display_name, terminal_id)
	if history == null:
		return null
	history.PassthroughCommand = command
	history.PassthroughCwd = cwd
	_wire_passthrough_exit(history)
	return history


## Wire agent-exit surfacing for a bound passthrough chat. The signal lives on
## the SESSION object (TerminalSession.shell_exited), so this survives
## view-less/background terminals — no TerminalNew tab needed. De-duped via
## _passthrough_exit_seen: one message per (chat, session) exit.
func _wire_passthrough_exit(history: ChatHistory) -> void:
	if history == null or history.BoundTerminalId.is_empty():
		return
	var registry = SingletonObject.get_terminal_session_registry()
	if registry == null or not registry.has_session(history.BoundTerminalId):
		return
	var session = registry.get_session(history.BoundTerminalId)
	# Already dead at bind time (raced an instant exit) → surface immediately.
	if session.shell_exit_code != null:
		_append_passthrough_exit_message(history, str(session.terminal_id),
			int(session.shell_exit_code))
		return
	var tid := str(session.terminal_id)
	session.shell_exited.connect(func(exit_code: int):
		_append_passthrough_exit_message(history, tid, exit_code))


## Surface "the terminal agent died" in the bound chat, once per
## (chat, session) pair, using the program-message idiom (transient label —
## not saved with the project, same as provider-change notices).
func _append_passthrough_exit_message(history: ChatHistory, terminal_id: String,
		exit_code: int) -> void:
	var dedupe_key := "%s|%s" % [history.HistoryId, terminal_id]
	if _passthrough_exit_seen.get(dedupe_key, false):
		return
	_passthrough_exit_seen[dedupe_key] = true
	if history.VBox != null and is_instance_valid(history.VBox):
		var message := "terminal agent exited (code %d) — use the passthrough chat button to relaunch" % exit_code
		# The shell's own last words ("bash: line 1: codex: command not found")
		# are the diagnosis; without them the exit code alone explains nothing.
		var tail := _passthrough_exit_tail(terminal_id)
		if not tail.is_empty():
			message += "\n" + tail
		history.VBox.add_program_message(message)


## Last non-empty lines still on a dead passthrough terminal's screen.
func _passthrough_exit_tail(terminal_id: String) -> String:
	var registry = SingletonObject.get_terminal_session_registry()
	if registry == null or not registry.has_session(terminal_id):
		return ""
	return ShellEnvironment.last_output_lines(registry.get_session(terminal_id).get_plain_text())


## Top-bar "new passthrough chat" button handler (chat-passthrough W3): opens
## the launch dialog (new background session OR bind-to-existing terminal).
func _on_passthrough_chat_pressed() -> void:
	if _passthrough_launch_dialog == null:
		_passthrough_launch_dialog = PassthroughLaunchDialogScript.new()
		_passthrough_launch_dialog.chat_starter = launch_passthrough_chat
		_passthrough_launch_dialog.provider_registry = SingletonObject.plugin_chat_provider_registry
		_passthrough_launch_dialog.tool_caller = _call_passthrough_launch_tool
		_passthrough_launch_dialog.project_reader = func() -> String: return str(SingletonObject.current_project_path)
		_passthrough_launch_dialog.chat_discarder = _discard_passthrough_launch
		_passthrough_launch_dialog.chat_confirmer = _confirm_passthrough_launch
		add_child(_passthrough_launch_dialog)
	_passthrough_launch_dialog.popup_launch()


func _call_passthrough_launch_tool(tool_name: String, arguments: Dictionary) -> Dictionary:
	var launch_tools: PluginToolRegistry = SingletonObject.plugin_tool_registry
	if launch_tools == null:
		return {"success": false, "error_code": "plugin_registry_unavailable",
			"error_message": "Plugin tool registry unavailable"}
	return await launch_tools.handle_tool_call(tool_name, arguments)


## Failed preparation never becomes a saved/deleted chat the user can restore.
func _discard_passthrough_launch(history: ChatHistory) -> void:
	if history.VBox == null or not is_instance_valid(history.VBox):
		return
	var wrapper: Node = history.VBox.get_parent().get_parent()
	remove_child(wrapper)  # Existing child-order owner rebuilds ChatList.
	wrapper.queue_free()
	prune_empty_groups()
	_apply_tab_filters()
	_emit_directory_change(history, ChatEventPayloads.CHANGE_CLOSED)
	SingletonObject.save_state(false)


func _confirm_passthrough_launch(history: ChatHistory, badge: String) -> void:
	history.PassthroughName = badge
	history.settings_binding_changed.emit()
	_update_passthrough_chooser_lock(current_tab)


# --- Summarize to note (chat-passthrough W6) --------------------------------
# Passthrough chats have NO LLM in their transport (DCR comment #479). The
# summarize-to-note button is THE one deliberate token-spend gesture: a single
# explicit LLM call that distills the transcript into a note linked to the
# chat (notes-as-context is the transfer mechanism into other chats). Nothing
# below may run without that explicit gesture.

## Built-in default distill model — the fallback when the "core" summarization
## preference is unset. NOT the chat's provider; passthrough providers are
## terminal transports, not LLMs.
const PASSTHROUGH_DISTILL_MODEL := PluginSettingsStore.DEFAULT_SUMMARIZATION_MODEL

## Test seam / future per-user override: when set, summarize_passthrough_to_note
## uses this provider instead of constructing the fixed distill model.
var distill_provider_override: BaseProvider = null

## Double-spend guard: history_id -> true while a summarize is in flight.
var _summarize_in_flight: Dictionary = {}


## Is a summarize currently in flight for this chat? (UI busy-state hook.)
func is_summarize_in_flight(history) -> bool:
	return history != null and _summarize_in_flight.get(history.HistoryId, false)


## Build the attributed transcript for a passthrough chat: "You:" for the user,
## "<PassthroughName>:" for the other side. Skips empty messages. Partial
## mid-session transcripts are fine — we summarize whatever exists.
func _build_passthrough_transcript(history) -> PackedStringArray:
	var parts: PackedStringArray = []
	var other_name: String = history.PassthroughName if not history.PassthroughName.is_empty() else "Assistant"
	for item in history.HistoryItemList:
		if item.Message.strip_edges().is_empty():
			continue
		match item.Role:
			ChatHistoryItem.ChatRole.USER:
				parts.append("You: %s" % item.Message)
			ChatHistoryItem.ChatRole.MODEL, ChatHistoryItem.ChatRole.ASSISTANT:
				parts.append("%s: %s" % [other_name, item.Message])
	return parts


## Resolved summarization model: the "core" preference, else the built-in default.
func _distill_model() -> String:
	var store = SingletonObject.plugin_settings_store
	if store != null:
		var m = store.get_value("core", "model")
		if m != null and str(m) != "":
			return str(m)
	return PASSTHROUGH_DISTILL_MODEL


## Resolved summarization provider key: the "core" preference, else chatgpt.
func _distill_provider_key() -> String:
	var store = SingletonObject.plugin_settings_store
	if store != null:
		var p = store.get_value("core", "model_provider")
		if p != null and str(p) != "":
			return str(p)
	return "chatgpt"


## Resolved summarization prompt: the "core" preference, else the built-in default.
func _summarization_prompt() -> String:
	var store = SingletonObject.plugin_settings_store
	if store != null:
		var p = store.get_value("core", "prompt")
		if p != null and str(p) != "":
			return str(p)
	return PluginSettingsStore.DEFAULT_SUMMARIZATION_PROMPT


## Construct the distill provider for the configured (provider, model) via the
## brokered catalog. On a catalog miss (e.g. the model isn't discovered yet) it
## falls back to the ChatGPT factory with the bare model name. Credentials are
## NOT touched here — generate_content surfaces a clear "not connected" error.
## A TurnRock selection gets NO fallback: its model names are Core action names,
## and a miss means Core has not fetched that action, so the ChatGPT factory
## would silently answer as a ChatGPT model wearing a Core action's name. The
## caller turns null into a visible "could not construct the distill model".
func _create_passthrough_distill_provider() -> BaseProvider:
	var model_name := _distill_model()
	var provider_key := _distill_provider_key()
	var provider := SingletonObject.create_provider_for(provider_key, model_name)
	if provider != null:
		return provider
	if provider_key == SingletonObject.provider_key(SingletonObject.API_PROVIDER.TURNROCK):
		return null
	return ChatGPTProvider.create_from_config({
		"model_name": model_name,
		"display_name": "%s (distill)" % model_name,
		"short_name": "CG",
	})


## Surface a summarize failure. ErrorDisplay when the popup exists (normal app),
## error toast otherwise (headless — create_toast_notification logs and bails).
func _surface_summarize_error(message: String) -> void:
	if SingletonObject.errorPopup != null:
		SingletonObject.ErrorDisplay("Summarize failed", message)
	else:
		SingletonObject.create_toast_notification("Summarize failed: %s" % message, ToastNotification.Type.ERROR)


## W6 engine: distill a passthrough chat's transcript into a note linked to
## this chat, via ONE explicit LLM call on the fixed cheap distill model.
## Reuses the compact_chat summarization core (_summarize_conversation_with_provider).
## provider_override is the injectable seam for tests.
## Returns {ok: bool, note_id: String, error: String, message: String}.
func summarize_passthrough_to_note(history, provider_override: BaseProvider = null) -> Dictionary:
	if history == null:
		return {"ok": false, "note_id": "", "error": "no_history", "message": ""}

	# Busy guard — no double-spend, even if a second press sneaks through.
	if _summarize_in_flight.get(history.HistoryId, false):
		return {"ok": false, "note_id": "", "error": "busy",
			"message": "A summarize is already in flight for this chat."}

	# Empty transcript → friendly no-op, NO LLM call.
	var transcript := _build_passthrough_transcript(history)
	if transcript.is_empty():
		SingletonObject.create_toast_notification("Nothing to summarize yet — the chat is empty.")
		return {"ok": false, "note_id": "", "error": "empty_transcript",
			"message": "Nothing to summarize yet — the chat is empty."}

	var provider: BaseProvider = provider_override if provider_override != null else distill_provider_override
	var owns_provider := false
	if provider == null:
		provider = _create_passthrough_distill_provider()
		owns_provider = true
	if provider == null:
		_surface_summarize_error("Could not construct the distill model (%s)." % _distill_model())
		return {"ok": false, "note_id": "", "error": "provider_unavailable", "message": ""}

	_summarize_in_flight[history.HistoryId] = true
	if owns_provider:
		add_child(provider)  # providers need the tree for timers/auth

	var prompt_used := _summarization_prompt()
	var result: Dictionary = await _summarize_conversation_with_provider(
		provider, transcript, transcript.size(), history.HistoryId, prompt_used)

	if owns_provider:
		provider.queue_free()
	_summarize_in_flight.erase(history.HistoryId)

	if not result.get("ok", false):
		var err := str(result.get("error", "unknown error"))
		_surface_summarize_error(err)
		return {"ok": false, "note_id": "", "error": err, "message": ""}

	# Note creation + linking: same underlying path as minerva_create_note +
	# minerva_link_note_to_chat (user-visible notes pane = the notes-as-context
	# bus into other chats; the agent-notes tab is per-chat hidden context, so
	# _upsert_agent_note is the wrong home for this).
	var distilled := str(result.get("text", ""))
	# Stamp provenance so the note records which model and prompt produced it.
	var prompt_label := "default" if prompt_used == PluginSettingsStore.DEFAULT_SUMMARIZATION_PROMPT else "custom"
	var note_body := "%s\n\n---\n_Summary model: %s/%s · prompt: %s_" % [distilled, _distill_provider_key(), _distill_model(), prompt_label]
	var timestamp := Time.get_datetime_string_from_system(false, true)
	var note_title := "Passthrough summary: %s — %s" % [history.PassthroughName, timestamp]
	var note: Note = Note.create_text_note(note_title, note_body)
	note.link_to_chat(history.HistoryId)
	if SingletonObject.notes_container != null:
		SingletonObject.notes_container.add_note(note)
		if SingletonObject.main_ui and SingletonObject.main_ui.has_method("set_notes_pane_visible"):
			SingletonObject.main_ui.set_notes_pane_visible(true)

	SingletonObject.create_toast_notification("Summarized to note: %s" % note_title,
		ToastNotification.Type.SUCCESS)
	return {"ok": true, "note_id": note.uuid, "error": "", "message": note_title}

#endregion


func _connect_mcp_signals() -> void:
	var mcp = SingletonObject.get_mcp_manager()
	if mcp and not mcp.server_connected.is_connected(_on_mcp_server_connected):
		mcp.server_connected.connect(_on_mcp_server_connected)


## Recompute DisabledTools for focused chats after MCP (re)connects.
## Tool registry may have changed between sessions or after reconnection.
func _on_mcp_server_connected(server_name: String) -> void:
	if server_name != "minerva":
		return
	var mcp: MCPManager = SingletonObject.get_mcp_manager()
	if not mcp:
		return
	var discovery_tools := ["minerva_tool_search", "minerva_list_skills", "minerva_get_skill"]
	for history in SingletonObject.ChatList:
		if not history.StaticToolMode or history.ConfiguredTools.is_empty():
			continue
		var disabled: Array[String] = []
		for tool_def in mcp.tool_registry.values():
			var tool_name: String = str(tool_def.name)
			if tool_name not in history.ConfiguredTools or tool_name in discovery_tools:
				disabled.append(tool_name)
		history.DisabledTools = disabled


## Guarantee there is a chat the user can actually SEE before a send writes to
## `ChatList[current_tab]`.
##
## THE BUG THIS FIXES: this used to ask only "is ChatList empty?". Once the
## strip could be filtered, a non-empty list stopped meaning there was a chat on
## screen — so typing into an empty group delivered the message to whichever
## chat happened to be current, silently, in a group the user was not looking
## at. They heard the completion and saw nothing appear. Writing into the wrong
## conversation is worse than showing nothing, which is why this is decided here
## rather than at the seven call sites.
func ensure_chat_open() -> bool:
	if not SingletonObject.project_open_blocker(true).is_empty():
		return false
	if SingletonObject.ChatList.is_empty():
		_create_visible_chat()
		return current_chat() != null

	# Prefer an existing VISIBLE chat, moving off a hidden current tab if the
	# filter left one selected.
	var first_visible := -1
	for i in range(get_tab_count()):
		if not is_tab_hidden(i):
			first_visible = i
			break
	if first_visible >= 0:
		if current_tab < 0 or current_tab >= get_tab_count() or is_tab_hidden(current_tab):
			current_tab = first_visible
		return true

	# Nothing is visible: the active view is an empty group (or everything is
	# archived/deleted). Make a chat the user can see rather than typing into the
	# dark.
	_create_visible_chat()
	return current_chat() != null


## Create a chat and make sure the active view can actually show it.
##
## The Deleted view cannot host one — a new chat is never deleted — so creating
## without leaving it produces a chat that is invisible the moment it exists.
## Every other view can: a fresh chat is neither archived nor grouped elsewhere,
## so it shows under All, Ungrouped, or the selected group unaided.
func _create_visible_chat() -> void:
	if _active_group_id == ChatGroupRegistry.VIEW_DELETED:
		set_active_group(ChatGroupRegistry.VIEW_ALL)
	_on_new_chat()
	_apply_tab_filters()


func show_new_chat(history: ChatHistory) -> bool:
	var tab_index := SingletonObject.ChatList.find(history)
	if tab_index < 0 or tab_index >= get_tab_count():
		return false
	if not _tab_should_be_visible(history):
		set_active_group(ChatGroupRegistry.VIEW_ALL)
	var main_ui := SingletonObject.main_ui
	if main_ui == null or SingletonObject.chat == null:
		return false
	main_ui.set_chat_pane_visible(true)
	if SingletonObject.chat.get_current_service_type() != ServiceHistory.ServiceType.CHAT:
		SingletonObject.chat._switch_to_service_type(ServiceHistory.ServiceType.CHAT)
	_apply_tab_filters()
	if is_tab_hidden(tab_index) or not SingletonObject.chat.is_visible_in_tree():
		return false
	current_tab = tab_index
	return current_tab == tab_index


func create_view_chat(label: String, plugin_id: String = "", view_id: String = "", prompt: String = "") -> ChatHistory:
	if not SingletonObject.project_open_blocker(true).is_empty():
		return null
	var provider := _provider_option_button.get_selected_provider()
	var selected_chat := current_chat()
	var from_plugin := provider is PluginProvider or (selected_chat != null and selected_chat.PassthroughMode)
	if from_plugin:
		if provider != null:
			provider.free()
		provider = _copy_newest_chat_model(SingletonObject.ChatList) if not view_id.is_empty() else null
		if provider == null and not view_id.is_empty():
			SingletonObject.create_toast_notification("Choose a model for %s." % label, ToastNotification.Type.INFO)
	if provider == null:
		provider = HumanProvider.new()
	var history := ChatHistory.new(provider)
	history.HistoryName = label
	history.LeftViewPluginId = plugin_id
	history.LeftViewId = view_id
	if not prompt.is_empty():
		history.set_system_prompt(prompt)
	elif provider.requires_default_system_prompt:
		history.set_system_prompt(provider.default_system_prompt)
	SingletonObject.ChatList.append(history)
	render_history(history)
	return history


func _copy_newest_chat_model(chats: Array[ChatHistory]) -> BaseProvider:
	for index in range(chats.size() - 1, -1, -1):
		var chat_history := chats[index]
		var model := chat_history.provider
		if chat_history.Deleted or model == null \
				or model is PluginProvider or model is HumanProvider or not _dispatch_refusal(model, []).is_empty():
			continue
		var selection := ModelResolver.copy_selection(model)
		if selection.success:
			return selection.provider
	return null


func left_view_switch_blocker() -> String:
	if not get_user_input_text().is_empty():
		return "The composer has unsent text."
	var capture: AudioToTexts = SingletonObject.AtT
	var voice_gateway := _voice_gateway as VoiceGatewayClient
	if (capture != null and capture.has_pending_dictation()) \
			or (voice_gateway != null and voice_gateway.has_pending_dictation()) \
			or not _gateway_transcriptions.is_empty() or not _voice_utterance_queue.is_empty():
		return "Dictation is still in progress."
	var broker: CapabilityBroker = SingletonObject.plugin_capability_broker
	if broker != null and ((broker.audio_input != null and broker.audio_input.has_pending_dictation())
			or (broker.chat_target != null and broker.chat_target.has_pending_dictation())):
		return "Plugin dictation is still in progress."
	var history := current_chat()
	var history_id: String = history.HistoryId if history != null else ""
	for note_tabs: NotesContainer in [SingletonObject.notes_container, SingletonObject.drawer_notes_container]:
		if note_tabs == null:
			continue
		for index in note_tabs.get_tab_count():
			for note: Note in note_tabs.get_notes(index):
				if note.enabled and not note.file.is_empty() and note.is_linked_to_chat(history_id):
					return "The composer has files waiting to be sent."
	for proxy: Note.Proxy in SingletonObject.detached_note_proxies:
		if proxy.matches_chat(history_id):
			return "The composer has attachments waiting to be sent."
	return ""

## Generates the full turn prompt using the history of the active chat and the selected provider.
## `append_item` will be present in the prompt, but WON'T be added to chat history inside this function.[br]
## If [param refresh_detached] is `true`, [method NotesContainer.to_prompt] will regenerate the editor notes.[br]
## If there's no active history [parameter provider_fallback] can be used to determine which provider to use.[br]
## Check `History.to_prompt` for explanation on `predicate`.
## `turn_token`, when given, is the turn the prompt is for: a turn found
## stopped on entry or after an await here changes nothing more (the result
## is then [], and the caller checks the turn itself). When Docket's system
## prompt cannot be read the result is a refusal (see PROMPT_REFUSAL_KEY).
func create_prompt(append_item: ChatHistoryItem = null, refresh_detached: = true, provider_fallback: BaseProvider = null, predicate: Callable = Callable(), history_override: ChatHistory = null, turn_token: int = -1) -> Array[Variant]:

	# if we don't have any chats history_list will be empty
	var history_list: Array[Variant] = []
	var provider: BaseProvider = provider_fallback
	var history: ChatHistory = null

	if history_override:
		# Use explicitly passed history — critical for agent mode tool call loops
		# where current_tab may point to a different chat (e.g., sub-agent)
		history = history_override
		if not provider:
			provider = history.provider
	elif not SingletonObject.ChatList.is_empty():
		history = SingletonObject.ChatList[current_tab]
		if not provider:
			provider = history.provider

	if not provider:
		return []

	if history:
		if turn_token >= 0 and _turn_stopped(history, turn_token):
			return []
		# Handle agentic system prompt: use it instead of regular system prompt when agent mode is on
		var effective_system_prompt: String = ""
		if history.AgentModeEnabled:
			# In agent mode: use custom agentic prompt if enabled, or fall back to dynamically built agent prompt
			if history.AgenticSystemPromptEnabled:
				if not history.AgenticSystemPrompt.is_empty():
					effective_system_prompt = history.AgenticSystemPrompt
				else:
					var built := await _build_agent_system_prompt(history, turn_token)
					if turn_token >= 0 and _turn_stopped(history, turn_token):
						return []
					if built.has("error"):
						var refused: Array[Variant] = [{PROMPT_REFUSAL_KEY: str(built.error)}]
						return refused
					else:
						effective_system_prompt = built.prompt
			history.set_meta("context_system_prompt", effective_system_prompt)
		effective_system_prompt = _context_system_prompt(history)

		# Set system_prompt property on provider (used by Anthropic, Google)
		if "system_prompt" in provider and provider.supports_system_prompt:
			provider.system_prompt = effective_system_prompt

		# Ensure tool memory manager callables are configured before prompt projection
		_configure_tool_memory_manager(history)

		# Build history list, handling system prompt based on provider support
		history_list = _build_history_list_with_system_prompt(history, provider, effective_system_prompt, predicate, history.AgentModeEnabled)

	# any notes container `to_prompt` will go over both standard and drawer notes
	var history_id_for_filter: String = history.HistoryId if history else ""
	var working_memory: Array = await SingletonObject.notes_container.to_prompt(provider, refresh_detached, history_id_for_filter)
	if history and turn_token >= 0 and _turn_stopped(history, turn_token):
		return []

	# Immediately consume proxies after collection to prevent leaking into
	# other chats that may run during this turn (e.g., sub-agents).
	# The notes are already captured in working_memory for this turn.
	if history and not working_memory.is_empty():
		SingletonObject.clear_consumed_proxies(history.HistoryId)

	if history and not refresh_detached:
		var report := _turn_report(history, turn_token)
		if report != null:
			working_memory.append_array(report.graphics_pictures)
			report.graphics_pictures.clear()

	# If we don't have a new item but we have active notes, we still need new item to add the notes in there
	var new_message_index := history_list.size() if append_item != null else -1
	if not append_item and working_memory:
		append_item = ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT, ChatHistoryItem.ChatRole.USER)

	# append the working memory + any cited annotation refs (C7) resolved to their
	# current re-anchored code + intent (DCR 019e9f602391 P4).
	if append_item:
		var combined_notes: Array[Variant] = []
		combined_notes.append_array(append_item.CompactionNotes)
		combined_notes.append_array(working_memory)
		combined_notes.append_array(_resolve_cited_refs(append_item))
		append_item.InjectedNotes = combined_notes
		# also append the new item since it's not in the history yet
		var item = provider.Format(append_item)
		if item: history_list.append(item)

	if history != null:
		_append_prompt_context(history, provider, history_list, not predicate.is_valid(), new_message_index)
	if history != null and turn_token >= 0:
		history.set_meta("context_prepared_append", {"turn": turn_token, "item": append_item})
	return history_list


## Resolve citeable annotation refs ("C7") cited in the message to plain-text
## reference notes (current code + intent + status). DCR 019e9f602391 P4.
func _resolve_cited_refs(item: ChatHistoryItem) -> Array:
	if item == null or not SingletonObject.project_identity:
		return []
	return AnnotationRefResolver.resolve_for_chat(str(item.Message), SingletonObject.project_identity.project_id)


## Build request metadata dictionary for debugging display in user message expand block
func _build_request_metadata(history: ChatHistory, history_list: Array[Variant], request_options: Dictionary = {}) -> Dictionary:
	var metadata: Dictionary = {}

	# Model info
	metadata["model"] = history.provider.model_name if history.provider else "Unknown"
	metadata["message_count"] = history_list.size()

	# System prompt - get from provider if available
	if "system_prompt" in history.provider and not history.provider.system_prompt.is_empty():
		metadata["system_prompt"] = history.provider.system_prompt

	# Agent mode and tools
	metadata["agent_mode"] = history.AgentModeEnabled
	if history.AgentModeEnabled and "available_tools" in history.provider:
		metadata["tools"] = history.provider.available_tools
		metadata["tool_count"] = history.provider.available_tools.size()
	else:
		metadata["tools"] = []
		metadata["tool_count"] = 0

	# Generation parameters (if available)
	if history.provider is CoreProvider:
		var resolved := GenerationOptions.for_provider(history.provider, GenerationOptions.chat_params(history, history.provider, request_options))
		if resolved.success:
			metadata["generation_options"] = resolved.values
			if resolved.values.has("temperature"):
				metadata["temperature"] = resolved.values.temperature
	else:
		metadata["temperature"] = history.Temperature

	if not history.AgentContextTelemetry.is_empty():
		metadata["agent_context"] = history.AgentContextTelemetry

	if not history.AcquiredKnowledge.is_empty():
		metadata["knowledge_items"] = history.AcquiredKnowledge.size()

	if not history.AgentToolMemoryState.is_empty():
		metadata["tool_memory_state"] = history.AgentToolMemoryState

	return metadata


## Build history list with proper handling of system prompt based on provider capabilities.
## If provider doesn't support system prompts, prepends system prompt to first user message.
func _build_history_list_with_system_prompt(history: ChatHistory, provider: BaseProvider, system_prompt: String, predicate: Callable, agent_mode: bool = false) -> Array[Variant]:
	var history_list: Array[Variant] = []
	var system_prompt_prepended := false
	var projected_history := history.tool_memory_manager.project(history, provider)

	for chat: ChatHistoryItem in projected_history:
		# Apply predicate if provided
		if predicate.is_valid():
			var results = predicate.call(chat.source_for_prompt())
			var should_add: bool = results[0]
			var should_continue: bool = results[1]

			if not should_add:
				if not should_continue:
					break
				continue

			if not should_continue:
				# Add this item and then stop
				var break_item: Variant = _format_with_system_prompt_handling(chat, provider, system_prompt, system_prompt_prepended, agent_mode)
				if break_item:
					if chat.Role == ChatHistoryItem.ChatRole.USER and not system_prompt_prepended:
						system_prompt_prepended = true
					history_list.append(break_item)
				break

		var item: Variant = _format_with_system_prompt_handling(chat, provider, system_prompt, system_prompt_prepended, agent_mode)
		if item:
			if chat.Role == ChatHistoryItem.ChatRole.USER and not system_prompt_prepended and not provider.supports_system_prompt:
				system_prompt_prepended = true
			history_list.append(item)

	return history_list


## Format a chat item, handling system prompt injection for providers that don't support system prompts.
func _format_with_system_prompt_handling(chat: ChatHistoryItem, provider: BaseProvider, system_prompt: String, already_prepended: bool, agent_mode: bool = false) -> Variant:
	# A stopped placeholder waits for remote cancellation outside the conversation.
	if chat.source_for_prompt().is_cancelled_core_job():
		return null
	# Skip system prompt messages when agent mode is enabled OR provider doesn't support system prompts
	# (in agent mode, we set provider.system_prompt separately)
	if chat.Role == ChatHistoryItem.ChatRole.SYSTEM:
		if agent_mode or provider.supports_system_prompt:
			return null  # Don't include system message in history, we handle it separately

	# If provider doesn't support system prompts and this is the first user message, prepend system prompt
	if not provider.supports_system_prompt and chat.Role == ChatHistoryItem.ChatRole.USER and not already_prepended and not system_prompt.is_empty():
		# Create a modified chat item with prepended system prompt
		var modified_chat := ChatHistoryItem.new()
		modified_chat.Role = chat.Role
		modified_chat.Message = "### System Instructions ###\n%s\n### End System Instructions ###\n\n%s" % [system_prompt, chat.Message]
		modified_chat.InjectedNotes = chat.InjectedNotes
		modified_chat.Images = chat.Images
		return provider.Format(modified_chat)

	return provider.Format(chat)


func _on_btn_inspect_pressed():
	var new_history_item: ChatHistoryItem = ChatHistoryItem.new()
	new_history_item.Message = %txtMainUserInput.text
	new_history_item.Role = ChatHistoryItem.ChatRole.USER

	# The chat inspected is the one current now; a turn starting on it while
	# its prompt is built makes this inspection stale.
	if not ensure_chat_open():
		return
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	var turn_token := history.request_turn_token

	## generate the dictionary we would send to the model.
	var history_list: Array[Variant] = await create_prompt(new_history_item, true, null, Callable(), history, turn_token)
	if _turn_stopped(history, turn_token):
		return
	var refusal := _prompt_refusal(history_list)
	if not refusal.is_empty():
		SingletonObject.ErrorDisplay("Nothing would be sent", refusal)
		return

	# we wont add the message to the history

	# Build full request body like the provider would
	var request_body: Dictionary = {
		"model": history.provider.api_model_id if "api_model_id" in history.provider else "unknown",
		"messages": history_list,
		"max_tokens": history.provider.max_tokens if "max_tokens" in history.provider else 4096,
	}

	# Add system prompt if available
	if "system_prompt" in history.provider and history.provider.system_prompt:
		request_body["system"] = history.provider.system_prompt

	# Add tools if agent mode is enabled for this chat
	print("[Inspector] AgentModeEnabled=%s, has_set_tools=%s" % [history.AgentModeEnabled, history.provider.has_method("set_tools")])
	if history.AgentModeEnabled and history.provider.has_method("set_tools"):
		var mcp = SingletonObject.get_mcp_manager()
		var mcp_tools = mcp.get_tools_for_anthropic(history)
		print("[Inspector] Got %d tools from MCP" % mcp_tools.size())
		if not mcp_tools.is_empty():
			request_body["tools"] = mcp_tools

	var stringified_history:String = JSON.stringify(request_body, "\t")
	%cdePrompt.text = stringified_history

	## show the inspector popup
	var target_size = %tcChats.size
	%InspectorPopup.exclusive = true
	%InspectorPopup.borderless = false
	%InspectorPopup.size = target_size
	%InspectorPopup.popup_centered()


## Takes a chat history item and regenerates the prompt for it.
## Regenerates response will be placed in next
func regenerate_response(chi: ChatHistoryItem) -> void:
	
	if chi.Role != ChatHistoryItem.ChatRole.USER:
		push_warning("Tried to regenerate response for history item %s who's Role is not user" % chi)
		return

	var history: ChatHistory
	
	for h in SingletonObject.ChatList:
		if h.HistoryItemList.has(chi):
			history = h
			break

	if not history:
		push_warning("Trying to regenerate response for history item %s not present in any history item list" % chi)
		return
	
	var unavailable := ModelResolver.unavailable_message(history.provider)
	if not unavailable.is_empty():
		ModelResolver.show_provider_refusal("model_not_available", unavailable)
		return

	# Turn admission, BEFORE the first await and before anything is mutated.
	# A regeneration is not queueable — the queue carries text to send, not a
	# history item to redo — so a busy chat REFUSES it. Without this the
	# regeneration claimed its token only after `await create_prompt`, so an
	# ordinary send starting inside that await had its own token replaced: its
	# release was then refused, and the regeneration's release drained the queue
	# while that request was still running.
	if history.is_request_active:
		push_warning("Tried to regenerate response while chat %s is mid-request" % history.HistoryId)
		return
	var turn_token: int = _begin_chat_turn(history)
	_turn_report(history, turn_token).submitted_user = chi
	history.termination_reason = ""
	history.termination_message = ""

	var index = history.HistoryItemList.find(chi)

	# Clean up all items after the user message (orphaned tool-call chains from previous responses)
	var items_to_remove: Array[ChatHistoryItem] = []
	for i in range(index + 1, history.HistoryItemList.size()):
		items_to_remove.append(history.HistoryItemList[i])
	for item in items_to_remove:
		chi.add_recorded_cost(item.RecordedCostUsd)
		if is_instance_valid(item.rendered_node):
			item.rendered_node.queue_free()
		history.HistoryItemList.erase(item)

	# Create a fresh response item
	var existing_response: ChatHistoryItem = ChatHistoryItem.new()
	existing_response.Role = ChatHistoryItem.ChatRole.MODEL
	existing_response.provider = history.provider
	history.HistoryItemList.append(existing_response)
	history.VBox.add_history_item(existing_response)

	# We format items until we get to the user response
	var predicate: Callable = func(item: ChatHistoryItem) -> Array:
		return [
			item != chi,
			item != chi,
		]

	# Setup agent mode tools if enabled for this chat (same as execute_regular_chat)
	print("[regenerate] Checking agent mode: AgentModeEnabled=%s, has_set_tools=%s" % [history.AgentModeEnabled, history.provider.has_method("set_tools")])
	if history.AgentModeEnabled and history.provider.has_method("set_tools"):
		var mcp = SingletonObject.get_mcp_manager()
		var filtered_tools: Array[Dictionary] = mcp.get_tools_for_chat(history)
		print("[regenerate] Setting up tools: %d after filtering" % [filtered_tools.size()])
		history.provider.set_tools(filtered_tools)
		print("[regenerate] Provider tools_enabled: %s" % history.provider.tools_enabled)

	var history_list := await _prepare_context(history, chi, false, turn_token, predicate)
	if _turn_stopped(history, turn_token):
		# Stopped while its prompt was built: the empty response goes too.
		_drop_item(history, existing_response)
		return

	# Ensure rendered_node exists (may have been freed if message was deleted)
	if not is_instance_valid(existing_response.rendered_node):
		existing_response.rendered_node = history.VBox.add_history_item(existing_response)
	if existing_response.rendered_node:
		existing_response.rendered_node.loading = true

	var bot_response: BotResponse = await generate_content_from_provider(history, history_list, null, null, existing_response)

	# if there was an error with the request
	if not bot_response:
		_release_chat_turn(history, turn_token)
		return

	if _turn_stopped(history, turn_token):
		_drop_item(history, existing_response)
		return

	if history.AgentModeEnabled and str(bot_response.error).is_empty() and not bot_response.has_tool_calls():
		history.termination_reason = "completed"
		history.termination_message = ""

	if bot_response.id: existing_response.Id = bot_response.id
	existing_response.Role = ChatHistoryItem.ChatRole.MODEL
	existing_response.Message = bot_response.text
	existing_response.Error = bot_response.error
	var turn_reply: ChatHistoryItem = existing_response
	var turn_response: BotResponse = bot_response
	_note_turn_response(history, turn_token, turn_reply, turn_response)
	existing_response.provider = history.provider
	existing_response.Complete = bot_response.complete
	existing_response.OutputTokens = bot_response.completion_tokens
	existing_response.add_recorded_cost(bot_response.recorded_cost_usd)
	if bot_response.recorded_cost_usd >= 0.0:
		chi.add_recorded_cost(0.0)
		if is_instance_valid(chi.rendered_node):
			chi.rendered_node.render()
	_copy_plugin_reply_metadata(bot_response, existing_response)
	if bot_response.image:
		existing_response.Images = ([bot_response.image] as Array[Image])

	# Handle tool calls if agent mode is enabled and response has tool calls
	print("[regenerate] Tool call check: AgentModeEnabled=%s, has_tool_calls=%s" % [
		history.AgentModeEnabled,
		bot_response.has_tool_calls() if bot_response else false
	])
	if history.AgentModeEnabled and bot_response and bot_response.has_tool_calls():
		print("[regenerate] Entering tool call handling branch")
		existing_response.IsToolCall = true
		existing_response.ToolCalls = bot_response.tool_calls

		if not is_instance_valid(existing_response.rendered_node):
			existing_response.rendered_node = history.VBox.add_history_item(existing_response)
		if is_instance_valid(existing_response.rendered_node):
			existing_response.rendered_node.render()
			existing_response.rendered_node.loading = false
			_add_plugin_activity_card(existing_response, existing_response.rendered_node)

		# Reuse the same tool call handling as execute_regular_chat
		await handle_tool_calls(history, bot_response.tool_calls, 0, existing_response, chi, null, turn_token)
	else:
		if not is_instance_valid(existing_response.rendered_node):
			existing_response.rendered_node = history.VBox.add_history_item(existing_response)
		if is_instance_valid(existing_response.rendered_node):
			existing_response.rendered_node.render()
			existing_response.rendered_node.loading = false
			_add_plugin_activity_card(existing_response, existing_response.rendered_node)

		# Emit response_arrived signal to trigger notification sound
		chi.notify_response(existing_response, history)
		_speak_chat_reply(history, existing_response, chi.Message,
			existing_response.rendered_node, turn_token, _turn_origin(history, turn_token),
			_turn_uses_left_view(history, turn_token))

		for i in SingletonObject.notes_container.get_tab_count():
			SingletonObject.notes_container.disable_notes(i)

		for i in SingletonObject.drawer_notes_container.get_tab_count():
			SingletonObject.drawer_notes_container.disable_notes(i)

		SingletonObject.clear_consumed_proxies(history.HistoryId)

	_release_chat_turn(history, turn_token)


func _on_chat_pressed():
	_on_send_message_button_item_selected(0)


## Public entry point for triggering a chat submit from an external source
## (e.g. Stream Deck plugin). `mode` mirrors SendMessageButton indices:
## 0 = regular, 1 = parallel, 2 = sequential.
## Returns the send id that user_message_admitted / user_message_dropped carry
## for this message.
func submit_chat(mode: int = 0, plugin_id: String = "") -> int:
	_on_send_message_button_item_selected(mode, plugin_id)
	return _last_box_send_id


func _on_send_message_button_item_selected(index: int, plugin_id: String = "") -> void:

	# Ensure we have open chat so we can get its history and disable the notes
	if not ensure_chat_open():
		return
	%SendMessageButton.selected = -1

	# Clear any leftover cancelled flag from previous requests
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	_last_box_send_id += 1
	var send_id := _last_box_send_id
	var origin: Dictionary = {"plugin_id": plugin_id, "send_id": send_id} if not plugin_id.is_empty() else {}
	var unavailable := ModelResolver.unavailable_message(history.provider)
	if not unavailable.is_empty():
		ModelResolver.show_provider_refusal("model_not_available", unavailable)
		_settle_box_send(history, send_id, "model_not_available")
		return
	if history.provider is CoreProvider and not ServiceAccountPrompt.require_account():
		_settle_box_send(history, send_id, "account_required")
		return
	SingletonObject.clear_cancelled(history.HistoryId)

	#replacing All underscores to avoid but that transform all text to itelic when we using underscors (_text_text)
	var filteredInput: String = %txtMainUserInput.text#.replace("_",r"\_")
	%txtMainUserInput.text = ""
	audio_stop_1.disabled = false

	match index:
		0:
			# execute_regular_chat claims the id at entry (_claim_box_send) and
			# settles it wherever the message is committed or dropped.
			_box_send_id = send_id
			execute_regular_chat(filteredInput, {}, false, origin)
			_box_send_id = 0
		1:
			if filteredInput.strip_edges().is_empty():
				_settle_box_send(history, send_id, "empty_input")
				return
			if _queue_if_busy(history, filteredInput, ChatOutgoingQueue.Mode.PARALLEL, {}, origin):
				_settle_box_send(history, send_id, "", true)
				return
			_settle_box_send(history, send_id)
			execute_parallel_chat(filteredInput, _begin_chat_turn(history, origin))
		2:
			_send_sequential_text(history, filteredInput, send_id, origin)


func _send_sequential_text(history: ChatHistory, text: String, send_id: int, origin: Dictionary) -> void:
	var lines: Array[String] = []
	for line: String in get_separated_messages(text):
		if not line.strip_edges().is_empty():
			lines.append(line)
	if lines.is_empty():
		_settle_box_send(history, send_id, "empty_input")
		return

	var line_origin := _queued_chat_origin(history, origin)
	line_origin["_sequential"] = true
	var busy := history.is_request_active
	var reserved: Array[ChatOutgoingQueue.Entry] = []
	for index in range(0 if busy else 1, lines.size()):
		reserved.append(_enqueue_outgoing(history, lines[index], ChatOutgoingQueue.Mode.SEQUENTIAL, {}, line_origin))
	if busy:
		_settle_box_send(history, send_id, "", true)
		return

	_sequential_box_sends[send_id] = {"text": text, "entries": reserved}
	_box_send_id = send_id
	execute_regular_chat(lines[0], {}, false, line_origin)
	_box_send_id = 0


#region Input-box send outcomes

## The message taken from the input box as send `send_id` was committed: its
## request dispatched, its Human-provider post recorded, or it was queued.
signal user_message_admitted(history_id: String, send_id: int, queued: bool)
## It was dropped before being committed, for `reason`.
signal user_message_dropped(history_id: String, send_id: int, reason: String)

var _last_box_send_id := 0
## The box send handed to execute_regular_chat, until it claims it.
var _box_send_id := 0
var _sequential_box_sends: Dictionary[int, Dictionary] = {}


func _claim_box_send() -> int:
	var send_id := _box_send_id
	_box_send_id = 0
	return send_id


## Reports box send `send_id` (0: not a box send, nothing to report) as dropped
## for `dropped_reason`, or else as admitted.
func _settle_box_send(history: ServiceHistory, send_id: int, dropped_reason: String = "", queued: bool = false) -> void:
	if send_id <= 0:
		return
	var batch: Dictionary = _sequential_box_sends.get(send_id, {})
	_sequential_box_sends.erase(send_id)
	if not batch.is_empty() and not dropped_reason.is_empty():
		for entry: ChatOutgoingQueue.Entry in batch.entries:
			_outgoing_queue.remove(entry)
			_free_pending_bubble(entry)
		if dropped_reason != "stopped" and history != null and not history.Deleted and current_chat() == history:
			var input: TextEdit = get_node_or_null("%txtMainUserInput")
			if input != null:
				input.text = batch.text if input.text.is_empty() else batch.text + "\n" + input.text
	var history_id := str(history.HistoryId) if history != null else ""
	if dropped_reason.is_empty():
		user_message_admitted.emit(history_id, send_id, queued)
	else:
		user_message_dropped.emit(history_id, send_id, dropped_reason)
		var chat: Chat = SingletonObject.chat
		if chat != null and chat.is_active_left_view_chat(history) \
				and dropped_reason not in ["empty_input", "stopped", "model_not_available", "account_required"]:
			SingletonObject.create_toast_notification(
				"Message could not be sent (%s)." % dropped_reason.replace("_", " "), ToastNotification.Type.WARNING)

#endregion

func execute_hcp_chat(send_id: int = 0, origin: Dictionary = {}):
	if not ensure_chat_open():
		return
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	if not ServiceAccountPrompt.require_account():
		_settle_box_send(history, send_id, "account_required")
		return

	if not history.provider is CoreProvider:
		push_error("'execute_hcp_chat' called while current provider is not CoreProvider")
		_settle_box_send(history, send_id, "not_core_provider")
		return

	var provider: CoreProvider = history.provider

	var input_data: = Core.dynamic_ui_generator.get_user_input(dynamic_ui_container)

	for field_name in provider.action.input_parameters.keys():
		var f_params: Dictionary = provider.action.input_parameters[field_name]
		if not f_params.get("required", false): continue
		
		if input_data[field_name] is String:
			if input_data[field_name].is_empty():
				_settle_box_send(history, send_id, "missing_required_field")
				return

	var user_history_item: = ChatHistoryItem.new()
	user_history_item.HcpData = input_data
	user_history_item.HcpStructure = provider.action.input_parameters
	user_history_item.Role = ChatHistoryItem.ChatRole.USER
	user_history_item.Type = ChatHistoryItem.PartType.TEXT

	Core.dynamic_ui_generator.clear_output(dynamic_ui_container)

	var user_msg_node: = history.VBox.add_history_item(user_history_item)
	
	history.HistoryItemList.append(user_history_item)
	
	# A turn starting on the chat while this prompt is built makes it stale.
	var turn_token := history.request_turn_token
	var history_list: = await create_prompt(user_history_item, true, null, Callable(), history, turn_token)
	# This send calls its provider directly, so it refuses here as
	# generate_content_from_provider would, taking back the message it added;
	# so does a stale one.
	var stale := _turn_stopped(history, turn_token)
	var refusal := "" if stale else _prompt_refusal(history_list)
	if stale or not refusal.is_empty():
		history.HistoryItemList.erase(user_history_item)
		if is_instance_valid(user_msg_node):
			user_msg_node.queue_free()
		if not refusal.is_empty():
			SingletonObject.ErrorDisplay("Nothing was sent", refusal)
		_settle_box_send(history, send_id, "stopped" if stale else "prompt_refused")
		return
	_settle_box_send(history, send_id)

	# rerender the message since we changed the history item
	user_msg_node.first_time_message = true
	history.VBox.ensure_node_is_visible(user_msg_node)
	user_msg_node.render()

	var dummy_item = ChatHistoryItem.new()
	dummy_item.Role = ChatHistoryItem.ChatRole.MODEL
	dummy_item.provider = history.provider
	var model_msg_node = history.VBox.add_history_item(dummy_item)
	
	model_msg_node.loading = true 

	var hcp_provider: CoreProvider = history.provider

	var bot_response: BotResponse = await hcp_provider.generate_content(history_list)
	if bot_response != null:
		ModelResolver.show_provider_refusal(str(bot_response.get_meta("error_code", "")), str(bot_response.error))

	# Bug 019e5bc8: stop+redispatch can free model_msg_node / user_msg_node
	# during the await above. Guard before touching them directly below.
	if not _are_ui_args_valid(user_history_item, user_msg_node, model_msg_node):
		push_warning("[ChatPane] execute_hcp_chat: late response dropped — UI node freed (bug 019e5bc8)")
		_emit_turn_completed(history, null, ChatEventPayloads.OUTCOME_CANCELLED, origin)
		return

	var chi: ChatHistoryItem = ChatHistoryItem.new()
	if bot_response != null:
		chi.Id = bot_response.id
		chi.Role = ChatHistoryItem.ChatRole.MODEL
		chi.HcpStructure = provider.action.output_parameters
		chi.HcpData = bot_response.hcp_data
		chi.Error = bot_response.error
		chi.provider = history.provider
		chi.Complete = bot_response.complete
		chi.OutputTokens = bot_response.completion_tokens
		if bot_response.image:
			chi.Images = ([bot_response.image] as Array[Image])

		# Update user message node with input tokens (prompt tokens for this turn)
		user_history_item.InputTokens = bot_response.prompt_tokens
		user_msg_node.render()

		# Change the history item and the message node will update itself
		model_msg_node.history_item = chi

		## Inform the user history item that the response has arrived
		user_history_item.notify_response(chi, history)
		
		await get_tree().process_frame
		history.VBox.ensure_node_is_visible(model_msg_node)
		model_msg_node.loading = false
		model_msg_node.first_time_message = true
		update_ui_after_response(user_history_item, user_msg_node, model_msg_node, chi, bot_response, history, -1, origin)
	else:
		model_msg_node.queue_free()
	# Core sends take no turn (their stop and queue rules differ), so this, the
	# send's single end, reports it; termination_reason is not theirs to read.
	var reply: ChatHistoryItem = chi if bot_response != null else null
	var core_response: BotResponse = bot_response
	var stopped: bool = core_response != null and _is_cancelled_response(core_response)
	_emit_turn_completed(history, reply, ChatEventPayloads.resolve_outcome(
		ChatEventPayloads.OUTCOME_CANCELLED if stopped else "", "", reply), origin)

#region Outgoing message queue

## Scene + script are preloaded (not reached through the class_name globals) so a
## --script harness that compiles ChatPane before the class cache is rebuilt works.
const PendingMessageBubbleScene = preload("res://Scenes/pending_message_bubble.tscn")
const ChatOutgoingQueueScript = preload("res://Scripts/Models/ChatOutgoingQueue.gd")

## Per-chat FIFO of messages submitted while that chat's request was in flight.
## Every path that starts a turn gates on it, so one chat never has two requests
## at once and nothing the user (or an agent) sent mid-turn is lost.
var _outgoing_queue: ChatOutgoingQueue = ChatOutgoingQueueScript.new()


## Queue `text` when `history` is mid-request and return true; callers that were
## about to start a turn MUST return when this returns true.
func _queue_if_busy(history: ChatHistory, text: String,
		mode: ChatOutgoingQueue.Mode = ChatOutgoingQueue.Mode.REGULAR,
		generation_options: Dictionary = {}, origin: Dictionary = {}) -> bool:
	if history == null or not history.is_request_active:
		return false
	if text.strip_edges().is_empty():
		return false
	_enqueue_outgoing(history, text, mode, generation_options, origin)
	print("[ChatPane] Chat busy — queued message (%d pending)" % _outgoing_queue.pending_count(history.HistoryId))
	return true


func _queued_chat_origin(history: ChatHistory, origin: Dictionary) -> Dictionary:
	var queued_origin := origin.duplicate(true)
	var chat: Chat = SingletonObject.chat
	if is_instance_valid(chat) and chat.uses_left_view_chat_panel(history):
		queued_origin["_left_view_owned"] = true
	return queued_origin


func _enqueue_outgoing(history: ChatHistory, text: String, mode: ChatOutgoingQueue.Mode,
		generation_options: Dictionary, origin: Dictionary, deferred: bool = false) -> ChatOutgoingQueue.Entry:
	var entry: ChatOutgoingQueue.Entry = _outgoing_queue.enqueue(
		history.HistoryId, text, mode, generation_options, deferred, _queued_chat_origin(history, origin))
	entry.bubble = _add_pending_bubble(history, entry)
	return entry


## Queue `text` as a BACKGROUND message: it waits its turn behind anything the
## human sends, and while this chat is awaiting the answer to a question card it
## is passed over entirely (ChatOutgoingQueue.pop_next). Callers use this
## instead of starting a turn, so a notification can never take the turn the
## blocked agent is waiting on. Returns the queue entry.
func enqueue_background_message(history: ChatHistory, text: String,
		generation_options: Dictionary = {}) -> ChatOutgoingQueue.Entry:
	var entry := _enqueue_outgoing(history, text, ChatOutgoingQueue.Mode.REGULAR, generation_options, {}, true)
	print("[ChatPane] Background message deferred (%d pending)" % _outgoing_queue.pending_count(history.HistoryId))
	return entry


## Show the queued text in the chat right away. Returns null when the chat has no
## live message container (nothing is lost — the queue is the record).
func _add_pending_bubble(history: ChatHistory, entry: ChatOutgoingQueue.Entry) -> Node:
	if not is_instance_valid(history.VBox):
		return null
	var bubble: PendingMessageBubble = PendingMessageBubbleScene.instantiate()
	bubble.set_message(entry.text)
	bubble.removal_requested.connect(_on_pending_bubble_removal_requested.bind(entry))
	history.VBox.add_child(bubble)
	if history.VBox.is_inside_tree():
		history.VBox.scroll_to_bottom()
	return bubble


func _on_pending_bubble_removal_requested(_bubble: PendingMessageBubble,
		entry: ChatOutgoingQueue.Entry) -> void:
	_outgoing_queue.remove(entry)
	_free_pending_bubble(entry)


func _free_pending_bubble(entry: ChatOutgoingQueue.Entry) -> void:
	if is_instance_valid(entry.bubble):
		entry.bubble.queue_free()
	entry.bubble = null


## Claim the chat for a new turn and return that turn's token. The caller MUST
## keep the token and hand it back to _release_chat_turn: it is what tells this
## turn apart from the one that replaces it after a stop.
func _begin_chat_turn(history: ChatHistory, origin: Dictionary = {}) -> int:
	if history == null:
		return -1
	history.request_turn_token += 1
	history.is_request_active = true
	var report := ChatEventPayloads.TurnReport.new(history.request_turn_token)
	var chat: Chat = SingletonObject.chat
	report.left_view_owned = origin.get("_left_view_owned", false) == true \
		or (is_instance_valid(chat) and chat.uses_left_view_chat_panel(history))
	report.sequential = origin.get("_sequential", false) == true
	report.origin = origin.duplicate(true)
	report.origin.erase("_left_view_owned")
	report.origin.erase("_sequential")
	_turn_reports[history.HistoryId] = report
	_update_stop_button()
	return history.request_turn_token


## The single exit point of a chat turn: clear the active flag, refresh the
## controls, then promote the next queued message. Routing every completion,
## error and tool-chain end through here is what keeps the queue from stalling.
##
## `turn_token` is the value _begin_chat_turn gave the caller. A mismatch means
## the turn was stopped and another one has already started on this chat, so
## the release belongs to nobody: clearing the flag there would let the queue
## drain alongside the live turn — the exact overlap the queue exists to stop.
func _release_chat_turn(history: ChatHistory, turn_token: int) -> void:
	if history == null:
		return
	if turn_token != history.request_turn_token:
		return
	history.is_request_active = false
	_update_stop_button()
	_update_compact_button()
	var report: ChatEventPayloads.TurnReport = _take_turn_report(history, turn_token)
	if report != null and not report.silent:
		_emit_turn_completed(history, report.reply, ChatEventPayloads.resolve_outcome(
			report.outcome, report.termination, report.reply), report.origin, report)
	_drain_outgoing_queue(history)


## Whether turn `turn_token` of `history` was stopped (and maybe replaced)
## while it waited: it must then change nothing more and send nothing.
func _turn_stopped(history: ChatHistory, turn_token: int) -> bool:
	return history == null or turn_token != history.request_turn_token


# A regeneration's placeholder response, dropped when its turn was stopped.
func _drop_item(history: ChatHistory, item: ChatHistoryItem) -> void:
	history.HistoryItemList.erase(item)
	if is_instance_valid(item.rendered_node):
		item.rendered_node.queue_free()


## Stop the chat's current turn: bump the token FIRST, so the coroutine still
## unwinding this turn is refused when it reaches _release_chat_turn, then
## apply the cancel rule to the queue.
func _cancel_chat_turn(history: ChatHistory) -> void:
	if history == null:
		return
	var report: ChatEventPayloads.TurnReport = _take_turn_report(history, history.request_turn_token)
	history.request_turn_token += 1
	history.is_request_active = false
	_clear_outgoing_queue(history)
	if report != null and not report.silent:
		_emit_turn_completed(history, report.reply, ChatEventPayloads.OUTCOME_CANCELLED, report.origin, report)


#region Turn reports (chat_turn_completed)

## HistoryId -> ChatEventPayloads.TurnReport of the chat's in-flight turn.
## Taking a report removes it, so each turn emits at most once.
var _turn_reports: Dictionary = {}


## The report of turn `turn_token`, or null when that turn is over or replaced:
## a stopped turn's coroutine must not write into its successor's report.
func _turn_report(history: ServiceHistory, turn_token: int) -> ChatEventPayloads.TurnReport:
	var report: ChatEventPayloads.TurnReport = _turn_reports.get(history.HistoryId)
	return report if report != null and report.token == turn_token else null


func _turn_uses_left_view(history: ChatHistory, turn_token: int) -> bool:
	var report := _turn_report(history, turn_token)
	return report != null and report.left_view_owned


func _take_turn_report(history: ServiceHistory, turn_token: int) -> ChatEventPayloads.TurnReport:
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	if report != null:
		_turn_reports.erase(history.HistoryId)
	return report


## Only a model item is a reply: an empty item built from a null response is none.
static func _is_model_item(item: ChatHistoryItem) -> bool:
	return item != null and (item.Role == ChatHistoryItem.ChatRole.MODEL
		or item.Role == ChatHistoryItem.ChatRole.ASSISTANT)


func _note_turn_reply(history: ServiceHistory, turn_token: int, reply: ChatHistoryItem) -> void:
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	if report != null:
		report.reply = reply if _is_model_item(reply) else null


## The provider response that ends turn `turn_token`, and the item built from
## it: a null response leaves no reply, an errored one ends the turn so.
## Recorded here, where the turn ends on it, never inside the request: a
## request that is retried, or whose turn was stopped, must not decide it.
func _note_turn_response(history: ServiceHistory, turn_token: int, reply: ChatHistoryItem, bot_response: BotResponse) -> void:
	_note_turn_reply(history, turn_token, reply if bot_response != null else null)
	if bot_response == null:
		_terminate_turn(history, turn_token, "error", "No response received")
	elif not str(bot_response.error).is_empty():
		_terminate_turn(history, turn_token,
			"cancelled" if _is_cancelled_response(bot_response) else "error", str(bot_response.error))


func _note_turn_termination(history: ServiceHistory, turn_token: int, reason: String) -> void:
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	if report != null:
		report.termination = reason


## Record why turn `turn_token` ended. The chat-wide termination_reason keeps
## its other readers; the event reads the token-guarded report instead.
func _terminate_turn(history: ServiceHistory, turn_token: int, reason: String, message: String) -> void:
	history.termination_reason = reason
	history.termination_message = message
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	if report != null:
		report.termination = reason
		report.error = message
		if report.reply != null and reason in ChatEventPayloads.ERROR_TERMINATIONS:
			report.reply.Error = message


func _note_turn_outcome(history: ServiceHistory, turn_token: int, outcome: String) -> void:
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	if report != null:
		report.outcome = outcome


func _silence_turn(history: ServiceHistory, turn_token: int) -> void:
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	if report != null:
		report.silent = true


func _emit_turn_completed(history: ServiceHistory, reply: ChatHistoryItem, outcome: String,
		origin: Dictionary = {}, report: ChatEventPayloads.TurnReport = null) -> void:
	chat_turn_completed.emit(ChatEventPayloads.turn_completed(history, reply, outcome, origin))
	var chat: Chat = SingletonObject.chat
	if chat != null and report != null:
		chat.left_view_turn_finished(history, report, outcome)


func _turn_origin(history: ServiceHistory, turn_token: int) -> Dictionary:
	var report: ChatEventPayloads.TurnReport = _turn_report(history, turn_token)
	var origin: Dictionary = report.origin.duplicate(true) if report != null else {}
	origin["chat_id"] = str(history.HistoryId)
	return origin

#endregion


## Start the oldest queued message of `history`, if the chat is now idle.
## While the chat is waiting for the answer to a question card, only ordinary
## (human) messages are eligible: a deferred background message promoted now
## would hold the chat's single turn while the agent behind it stays blocked.
func _drain_outgoing_queue(history: ChatHistory) -> void:
	if history == null or history.is_request_active or SingletonObject.project_opening:
		return
	var tab_index: int = SingletonObject.ChatList.find(history)
	if tab_index == -1:
		return
	var entry: ChatOutgoingQueue.Entry = _outgoing_queue.pop_next(
		history.HistoryId, not history.is_awaiting_question_answer())
	if entry == null:
		return
	_free_pending_bubble(entry)
	# The execute_* paths read the current tab before their first await.
	var original_tab: int = current_tab
	var sequential := entry.mode == ChatOutgoingQueue.Mode.SEQUENTIAL
	if sequential:
		_select_tab_for_sequential_promotion(tab_index)
	else:
		current_tab = tab_index
	if entry.mode == ChatOutgoingQueue.Mode.PARALLEL:
		execute_parallel_chat(entry.text, _begin_chat_turn(history, entry.origin), true)
	else:
		var before: int = history.request_turn_token
		execute_regular_chat(entry.text, entry.generation_options, true, entry.origin)
		if sequential and history.request_turn_token == before:
			_outgoing_queue.note_dropped(entry)
			_drain_outgoing_queue.call_deferred(history)
	if original_tab != tab_index:
		if sequential:
			# The executor has captured the destination before yielding.
			_select_tab_for_sequential_promotion(original_tab, tab_index)
		else:
			call_deferred("set_current_tab", original_tab)


var _switching_tab_for_sequential_promotion := false


func _select_tab_for_sequential_promotion(tab: int, borrowed_tab: int = -1) -> void:
	# A tab selected by the user after dispatch takes precedence over a restore.
	if borrowed_tab >= 0 and current_tab != borrowed_tab:
		return
	var was_switching := _switching_tab_for_sequential_promotion
	_switching_tab_for_sequential_promotion = true
	current_tab = tab
	_switching_tab_for_sequential_promotion = was_switching


## CANCEL RULE: stopping the active request discards that chat's queued messages.
## Stop means stop — a queued message must never fire on its own right after the
## user pressed the stop button.
func _clear_outgoing_queue(history: ServiceHistory) -> void:
	if history == null:
		return
	for entry: ChatOutgoingQueue.Entry in _outgoing_queue.clear(history.HistoryId):
		_free_pending_bubble(entry)

#endregion Outgoing message queue


## A trailing USER item means the previous turn never produced an answer, so a
## second send would stack another unanswered question on it. Every executor the
## outgoing queue can promote into shares this decision, and the exemption with
## it: a promoted message has already left the queue as DISPATCHED and its
## pending bubble is gone, so declining to send it loses the message behind a
## receipt that says it ran.
func _blocked_by_trailing_user(last_msg: ChatHistoryItem, promoted: bool) -> bool:
	if promoted:
		return false
	return last_msg != null and last_msg.Role == ChatHistoryItem.ChatRole.USER and not last_msg.RequestCancelled


## `promoted` marks a message the outgoing queue just handed over (see
## _drain_outgoing_queue): it has already left the queue as DISPATCHED, so this
## call must send it or the message is lost with a receipt that says otherwise.
func execute_regular_chat(text: String, generation_options: Dictionary = {}, promoted: bool = false, origin: Dictionary = {}) -> void:
	var send_id := _claim_box_send()
	var sequential: bool = origin.get("_sequential", false)
	if not SingletonObject.project_open_blocker(true).is_empty():
		_settle_box_send(null, send_id, "project_opening")
		return
	print("[ChatPane] execute_regular_chat called, text length: %d" % text.length())
	var _history: ChatHistory = SingletonObject.ChatList[current_tab]
	var chat: Chat = SingletonObject.chat
	var active_left_view := chat != null and chat.is_active_left_view_chat(_history)
	if _history.provider == null or (chat != null and chat.left_view_needs_model(_history)):
		SingletonObject.create_toast_notification("Choose a model before sending.", ToastNotification.Type.WARNING)
		if send_id > 0 and not _sequential_box_sends.has(send_id):
			chat.txt_main_user_input.text = text
		_settle_box_send(_history, send_id, "model_not_available")
		return
	print("[ChatPane] current_tab=%d, AgentModeEnabled=%s, provider=%s" % [current_tab, _history.AgentModeEnabled, _history.provider.provider_name if _history.provider else "null"])
	var unavailable := ModelResolver.unavailable_message(_history.provider)
	if not unavailable.is_empty():
		ModelResolver.show_provider_refusal("model_not_available", unavailable)
		_settle_box_send(_history, send_id, "model_not_available")
		return

	# Check if it's a CoreProvider that requires HCP-style execution
	if SingletonObject.ChatList[current_tab].provider is CoreProvider:
		var core_provider := SingletonObject.ChatList[current_tab].provider as CoreProvider
		# Only use HCP chat for non-OpenAI services (ETSU, etc.)
		if not core_provider._is_openai_compatible_service():
			if sequential:
				SingletonObject.create_toast_notification("Use the form to send this request.", ToastNotification.Type.WARNING)
				_settle_box_send(_history, send_id, "form_required")
				return
			if active_left_view:
				SingletonObject.create_toast_notification("Choose a conversational model for this view.", ToastNotification.Type.WARNING)
				if send_id > 0 and not _sequential_box_sends.has(send_id):
					chat.txt_main_user_input.text = text
				_settle_box_send(_history, send_id, "model_not_available")
				return
			execute_hcp_chat(send_id, origin)
			return

	if text.is_empty():
		_settle_box_send(_history, send_id, "empty_input")
		return

	# A promoted send already has a destination even when its tab is hidden.
	if not promoted and not ensure_chat_open():
		_settle_box_send(_history, send_id, "no_chat")
		return

	var history: ChatHistory = SingletonObject.ChatList[current_tab]

	# Single choke point for every turn entry point (send button, MCP
	# minerva_send_message, worker-completion injection, trigger MESSAGE_EXISTING):
	# a message that arrives while this chat is mid-request is queued, never run
	# alongside the in-flight one and never dropped.
	if _queue_if_busy(history, text, ChatOutgoingQueue.Mode.REGULAR, generation_options, origin):
		_settle_box_send(history, send_id, "", true)
		return

	# Track this request so the stop button works
	# (callers like AgentSpawner, TriggerManager, and MCP tools bypass the UI button handler)
	var turn_token: int = _begin_chat_turn(history, origin)
	var last_msg: ChatHistoryItem = history.HistoryItemList.back() if not history.HistoryItemList.is_empty() else null

	# Reset termination tracking for this new turn
	history.termination_reason = ""
	history.termination_message = ""

	var user_history_item: ChatHistoryItem = create_user_history_item(text)
	user_history_item.provider = history.provider
	# if we're using the human provider, handle it here
	if user_history_item.provider is HumanProvider:
		if sequential:
			await handle_human_provider_message(history, user_history_item, send_id, turn_token)
			if _turn_stopped(history, turn_token) or history not in SingletonObject.ChatList:
				return
		else:
			handle_human_provider_message(history, user_history_item, send_id)
		for i in SingletonObject.notes_container.get_tab_count():
			SingletonObject.notes_container.disable_notes(i)

		for i in SingletonObject.drawer_notes_container.get_tab_count():
			SingletonObject.drawer_notes_container.disable_notes(i)

		SingletonObject.clear_consumed_proxies(history.HistoryId)

		# The turn is over the moment the human "provider" has its message, so
		# release here: an early return that left the flag set would wedge the
		# chat's queue closed forever.
		_silence_turn(history, turn_token)
		_release_chat_turn(history, turn_token)
		return # if user is using Human provider we finish here

	if _blocked_by_trailing_user(last_msg, promoted):
		_settle_box_send(history, send_id, "awaiting_reply")
		_silence_turn(history, turn_token)
		_release_chat_turn(history, turn_token)
		return

	if active_left_view:
		chat.left_view_turn_started(history, text)

	# Setup agent mode tools if enabled for this chat
	print("[Chat] Checking agent mode: AgentModeEnabled=%s, has_set_tools=%s, history_id=%s" % [history.AgentModeEnabled, history.provider.has_method("set_tools"), history.HistoryId])
	if history.AgentModeEnabled and history.provider.has_method("set_tools"):
		var mcp = SingletonObject.get_mcp_manager()
		var filtered_tools: Array[Dictionary] = mcp.get_tools_for_chat(history)
		print("[Agent] Setting up tools: %d after filtering" % [filtered_tools.size()])
		for t in filtered_tools:
			print("[Agent]   - %s" % t.get("name", "?"))
		history.provider.set_tools(filtered_tools)
		print("[Agent] Provider tools_enabled: %s" % history.provider.tools_enabled)

	# Configure tool memory manager callables before prompt building
	_configure_tool_memory_manager(history)

	# Give immediate feedback while prompt reconciliation or compaction awaits.
	# Keep this item out of HistoryItemList until create_prompt has added it once.
	var user_msg_node: MessageMarkdown = history.VBox.add_history_item(user_history_item)
	user_msg_node.first_time_message = true
	history.VBox.ensure_node_is_visible(user_msg_node)
	user_msg_node.render()
	latest_usr_msg = user_msg_node
	var dummy_item := ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT,
		ChatHistoryItem.ChatRole.MODEL, "")
	dummy_item.provider = history.provider
	var model_msg_node: Control = create_model_message_node(history, dummy_item)

	var history_list := await _prepare_context(history, user_history_item, true, turn_token)
	if _turn_stopped(history, turn_token):
		if is_instance_valid(user_msg_node):
			user_msg_node.queue_free()
		if is_instance_valid(model_msg_node):
			model_msg_node.queue_free()
		_settle_box_send(history, send_id, "stopped")
		return
	# first pass `user_history_item` to `create_prompt` so it gets all the notes, and now add it to history
	history.HistoryItemList.append(user_history_item)
	_turn_report(history, turn_token).submitted_user = user_history_item
	# Admitted only if generate_content_from_provider will dispatch it; a refused
	# send still shows the message and the refusal, but nothing was sent.
	_settle_box_send(history, send_id, str(_dispatch_refusal(history.provider, history_list).get("code", "")))
	user_history_item.EstimatedTokenCost = int(history.provider.estimate_tokens_from_prompt(history_list))

	# Capture request metadata for debugging expandable block, then update the
	# existing early bubble with the notes and metadata from the prepared prompt.
	user_history_item.RequestMetadata = _build_request_metadata(history, history_list, generation_options)
	user_history_item.RequestMetadata["generation_options_request"] = generation_options.duplicate(true)
	user_msg_node.render()

	# W5 (chat-passthrough): for passthrough chats the generate is a zero-token
	# plugin transport while the bound terminal's agent works. Relay the agent's
	# own mechanical status (read straight off the PTY screen) into THIS node so
	# the turn looks alive, until the generate resolves. The relay reuses the
	# accumulator idiom: content lives on dummy_item, the wave shows via
	# loading_append, and the SAME node finalizes below.
	var _pt_status: PassthroughTurnStatusScript = _passthrough_begin_relay(history, model_msg_node, dummy_item)

	print("[ChatPane] About to call generate_content_from_provider...")
	var bot_response: BotResponse = await generate_content_from_provider(history, history_list, null, null, dummy_item)
	print("[ChatPane] generate_content_from_provider returned: %s" % (bot_response != null))
	# Stop invalidates the turn and frees its loading message. A late response
	# must not pass that freed node into the relay or write into a newer turn.
	if _turn_stopped(history, turn_token):
		if bot_response != null and history.HistoryItemList.has(user_history_item):
			user_history_item.add_recorded_cost(bot_response.recorded_cost_usd)
			if is_instance_valid(user_msg_node):
				user_msg_node.render()
		if _pt_status != null:
			_pt_status.finish("cancelled")
		return

	# Stop the status relay the instant the generate resolves (success/error/cancel).
	_passthrough_end_relay(_pt_status, bot_response, model_msg_node, dummy_item)

	# Create history item from bot response
	print("[ChatPane] Calling process_bot_response...")
	var chi = process_bot_response(bot_response, history.provider)
	var turn_reply: ChatHistoryItem = chi
	var turn_response: BotResponse = bot_response
	_note_turn_response(history, turn_token, turn_reply, turn_response)
	print("[ChatPane] process_bot_response returned, chi.Message length: %d" % chi.Message.length())

	# W8 round 4 (owner request): preserve the flying text. The agent ERASES its
	# busy/preview output at turn end, so the relay's tail frames are the only
	# record of what flew by — attach them to the finalized message as a
	# collapsed tool-call-style block (the agentic idiom; ToolCalls stays empty,
	# every IsToolCall consumer iterates that, so this is render+persist only).
	_passthrough_attach_activity_log(chi, _pt_status)

	# Handle tool calls if agent mode is enabled for this chat and response has tool calls
	print("[ChatPane] Tool call check: AgentModeEnabled=%s, bot_response=%s, has_tool_calls=%s" % [
		history.AgentModeEnabled,
		bot_response != null,
		bot_response.has_tool_calls() if bot_response else false
	])
	if history.AgentModeEnabled and bot_response and bot_response.has_tool_calls():
		print("[ChatPane] Entering tool call handling branch")
		# Store tool calls in the chat history item
		chi.IsToolCall = true
		chi.ToolCalls = bot_response.tool_calls

		# Update UI with the assistant's response (but DON'T emit response_arrived yet)
		# We'll emit it when the tool chain completes
		update_ui_after_response_no_signal(user_history_item, user_msg_node, model_msg_node,
			chi, bot_response, history, turn_token if sequential else -1)

		# Handle tool execution and continue conversation
		# Pass the initial model CHI as accumulator and user_history_item for final signal
		await handle_tool_calls(history, bot_response.tool_calls, 0, chi, user_history_item, null, turn_token)
		if sequential and _turn_stopped(history, turn_token):
			return
	else:
		print("[ChatPane] NOT entering tool call branch - skipping tool execution")
		if history.AgentModeEnabled and bot_response != null and str(bot_response.error).is_empty():
			history.termination_reason = "completed"
			history.termination_message = ""
		if sequential:
			await update_ui_after_response(user_history_item, user_msg_node, model_msg_node, chi, bot_response, history, turn_token)
			if _turn_stopped(history, turn_token):
				return
		else:
			update_ui_after_response(user_history_item, user_msg_node, model_msg_node, chi, bot_response, history, turn_token)
		# W4 (chat-passthrough): a question turn (terminal agent hit a permission
		# dialog or an AskUserQuestion chooser) gets a clickable option card right
		# under the bot message.
		var _q_card := _passthrough_add_question_card(history, chi, model_msg_node)
		# Safety net: the plugin flagged a question (terminal agent is BLOCKED on a
		# choice) but we couldn't parse clickable options. Never render nothing —
		# that strands the user silently while the agent waits. Show a visible
		# notice telling them how to answer (typing the digit/letter still routes
		# through as a keystroke via the plugin's pending-question state).
		if _q_card == null and chi.HcpData.has("passthrough_question_options"):
			_passthrough_add_waiting_notice(history, model_msg_node)

	# Ordinary agent sends notify supervisors and triggers. A Sequential line
	# ends its own chat turn without reporting completion of the agent's work.
	if history.IsAgentChat and not sequential:
		SingletonObject.agent_chat_finished.emit(history.HistoryId, history.AgentDefinitionId)

	_release_chat_turn(history, turn_token)


## W5 (chat-passthrough): how often to re-read the bound terminal screen while a
## passthrough turn is in flight. ~1Hz — a SceneTree timer, never per-frame.
const PASSTHROUGH_STATUS_POLL_SEC := 1.0


## Begin the live-status relay for a passthrough turn. Returns a
## PassthroughTurnStatus bookkeeper (null for non-passthrough chats, so the
## generic path is untouched). Switches the loading node into loading_append
## mode (content visible + ●●● wave, like the accumulator) and kicks a ~1Hz
## SceneTree poll loop that relays the bound session's screen into the node.
## No bound session (background session died / id empty) → keep the plain ●●●
## bubble (loading stays true), no relay, no errors.
func _passthrough_begin_relay(history: ChatHistory, model_msg_node: Control,
		dummy_item: ChatHistoryItem):
	if history == null or not history.PassthroughMode:
		return null
	var status = PassthroughTurnStatusScript.new()
	if not status.begin():
		return null
	# Switch the bubble from "hide-everything loading" to "content + wave" so the
	# relayed status text is visible. loading must go false or content is hidden.
	if is_instance_valid(model_msg_node):
		model_msg_node.loading = false
		model_msg_node.loading_append = true
	# Drive the poll loop as a detached coroutine; it self-terminates when
	# status.polling clears (set by _passthrough_end_relay) or the node dies.
	_passthrough_poll_loop(status, history, model_msg_node, dummy_item)
	return status


## Detached ~1Hz poll loop. Reads the bound session screen, compacts it, and —
## if it changed — grows the in-flight node IN PLACE (no new ChatHistoryItem)
## using the agentic-accumulator idiom (handle_tool_calls): drop the wave, grow
## the content, re-add the ●●● wave at the BOTTOM of the new content, then
## follow with a bottom-scroll. Order matters twice over: render() rebuilds the
## label stack (freeing the old wave label), so loading_append must be re-set
## AFTER it to land under the fresh content; and the scroll must run after a
## frame so layout has the new height (otherwise the tween chases a stale
## bottom — the W8 grow-then-scroll-tick jitter). Stops when polling clears.
func _passthrough_poll_loop(status, history: ChatHistory, model_msg_node: Control,
		dummy_item: ChatHistoryItem) -> void:
	while status != null and status.polling:
		if not is_instance_valid(model_msg_node) or not is_instance_valid(dummy_item):
			return
		var screen := _passthrough_read_session_screen(history)
		var compact: String = status.mark_status(screen)
		if not compact.is_empty():
			dummy_item.Message = compact
			if is_instance_valid(model_msg_node) and model_msg_node.has_method("render"):
				model_msg_node.loading_append = false
				model_msg_node.render()
				await get_tree().process_frame
				# The generate may have resolved while we yielded — the finalize
				# path owns the node now; re-adding the wave would strand it on
				# the finished message.
				if not status.polling or not is_instance_valid(model_msg_node):
					return
				model_msg_node.loading_append = true
				if history.VBox != null and is_instance_valid(history.VBox):
					history.VBox.ensure_node_bottom_is_visible(model_msg_node)
		await get_tree().create_timer(PASSTHROUGH_STATUS_POLL_SEC).timeout


## Read the bound terminal's viewport text, or "" when there is no live session.
## Pure-ish: all the string work lives in PassthroughTurnStatus.compact_status.
func _passthrough_read_session_screen(history: ChatHistory) -> String:
	if history == null or history.BoundTerminalId.is_empty():
		return ""
	var registry = SingletonObject.get_terminal_session_registry()
	if registry == null or not registry.has_session(history.BoundTerminalId):
		return ""
	var session = registry.get_session(history.BoundTerminalId)
	if session == null or not session.has_method("read_viewport_text"):
		return ""
	return str(session.read_viewport_text())


## W8 round 4: attach the turn's flying-text log to the finalized CHI as one
## ToolExecutions entry (rendered by ToolCallBlock, collapsed). No frames → no
## block. ToolExecutions is a TYPED Array[Dictionary] — build through a typed
## local; a plain Array literal fails the property assignment at runtime.
func _passthrough_attach_activity_log(chi: ChatHistoryItem, status) -> void:
	if chi == null or status == null:
		return
	if not ("frames" in status) or status.frames.is_empty():
		return
	var execs: Array[Dictionary] = [{
		"call_id": "passthrough-live-%s" % str(chi.Id),
		"tool_name": "Terminal live view (%d frames)" % status.frames.size(),
		"arguments": {"frames": status.frames.size()},
		"result": status.activity_log(),
		"status": "done",
	}]
	chi.IsToolCall = true
	chi.ToolExecutions = execs


## End the relay when the generate resolves. Stops polling, records the
## disposition (for the cancelled/answer/question distinction), and drops the
## append-wave so the SAME node can finalize cleanly via update_ui_after_response.
func _passthrough_end_relay(status, bot_response, model_msg_node: Control,
		_dummy_item: ChatHistoryItem) -> void:
	if status == null:
		return
	var disposition := "answer"
	if bot_response == null:
		disposition = "error"
	elif bot_response.error != null and not str(bot_response.error).is_empty():
		# PluginProvider stamps "Request cancelled." on a stop; any other error
		# string is a transport/plugin error. Both end the relay; the finalize
		# path renders the error text like other providers.
		disposition = "cancelled" if str(bot_response.error).to_lower().find("cancel") != -1 else "error"
	elif bot_response.hcp_data.has("passthrough_question_options"):
		disposition = "question"
	status.finish(disposition)
	if is_instance_valid(model_msg_node):
		model_msg_node.loading_append = false


## W4 (chat-passthrough): question text shown on the option card. The full
## terminal dialog is already visible in the bot message right above the card,
## so the card carries a short action prompt, not a duplicate of the screen.
const PASSTHROUGH_QUESTION_PROMPT := "The terminal agent is waiting — click an option, or type your own answer in the message box:"


## W4 (chat-passthrough): render a clickable option card under a finalized
## question turn. Reuses AutocoderStreamQuestionCard AS-IS: the card shows the
## option LABELS and emits answer_submitted(question_id, answer, session_id);
## the label → keystroke mapping lives here, bound onto the connection.
##
## Persistence choice (v1): cards are live-turn affordances ONLY. They are
## plain VBox children — never ChatHistoryItems — so project save (which
## serializes HistoryItemList) never captures them and render_history never
## rebuilds them. After a reload the card is simply ABSENT: the dialog state
## on the terminal is likely gone after a restart, and the options still live
## on the CHI's HcpData if anyone ever wants to resurrect them.
##
## Lifecycle: the card is parented to the chat's VBox, so closing the chat
## frees it; its answer_submitted connection is owned by the card and dies
## with it (no dangling connections on ChatPane).
##
## Returns the card, or null when there are no usable options (req: no card,
## zero new UI — the user types free text in the normal input).
func _passthrough_add_question_card(history: ChatHistory, chi: ChatHistoryItem,
		model_msg_node: Control) -> Control:
	if history == null or chi == null:
		return null
	var raw = chi.HcpData.get("passthrough_question_options", [])
	if not (raw is Array) or raw.is_empty():
		return null
	# Parse {label, keystroke} dicts. Values are JSON round-tripped, so coerce
	# with str() (survives ints-as-floats etc.). Options without a label are
	# dropped; an empty keystroke (Cancel per the locked contract) is kept —
	# the click is then a no-send (see _on_passthrough_question_answered).
	var labels: Array = []
	var keystroke_by_label: Dictionary = {}
	for opt in raw:
		if not (opt is Dictionary):
			continue
		var label := str(opt.get("label", "")).strip_edges()
		if label.is_empty():
			continue
		if not keystroke_by_label.has(label):
			labels.append(label)
		keystroke_by_label[label] = str(opt.get("keystroke", ""))
	if labels.is_empty():
		return null
	var vbox = history.VBox
	if vbox == null or not is_instance_valid(vbox):
		return null
	var card = PassthroughQuestionCardScene.instantiate()
	# add_child BEFORE setup(): the card resolves its %nodes via @onready
	# (AutocoderActionStream hosts it the same way).
	vbox.add_child(card)
	if is_instance_valid(model_msg_node) and model_msg_node.get_parent() == vbox:
		vbox.move_child(card, model_msg_node.get_index() + 1)
	# The card prepends each option button (move_child(btn, 0)), which displays
	# the options REVERSED. Compensate here (read-only reuse — don't touch the
	# card) so the user sees them in the contract's order: Yes / … / Cancel.
	var display_labels := labels.duplicate()
	display_labels.reverse()
	card.setup(chi.Id, PASSTHROUGH_QUESTION_PROMPT, display_labels, history.HistoryId)
	# The card owns this connection — it dies when the card is freed with the
	# VBox, so a closed chat leaves nothing dangling on ChatPane.
	card.answer_submitted.connect(
		_on_passthrough_question_answered.bind(history, keystroke_by_label, card))
	return card


## Safety net for a question turn whose options couldn't be parsed into buttons
## (an unfamiliar dialog/chooser layout). Without this the chat shows the raw
## dialog text and nothing else, so the user can't tell the agent is BLOCKED
## waiting — they have to discover the terminal. This renders a visible, live-turn
## notice (same parenting/lifecycle as the option card: a plain VBox child, never
## a ChatHistoryItem, freed with the chat). Typing the digit/letter in the normal
## message box still answers — the plugin's pending-question state forwards it as
## a raw keystroke — so the notice tells the user exactly that.
func _passthrough_add_waiting_notice(history: ChatHistory, model_msg_node: Control) -> Control:
	if history == null:
		return null
	var vbox = history.VBox
	if vbox == null or not is_instance_valid(vbox):
		return null
	var notice := Label.new()
	notice.text = "⚠ The terminal agent is waiting on a choice. I couldn't turn its options into buttons — type the number or letter of your choice in the message box below, or answer in the terminal."
	notice.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	notice.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	notice.add_theme_color_override("font_color", Color(0.96, 0.74, 0.22))
	vbox.add_child(notice)
	if is_instance_valid(model_msg_node) and model_msg_node.get_parent() == vbox:
		vbox.move_child(notice, model_msg_node.get_index() + 1)
	return notice


## W4: an option was clicked. The card already guards re-submission internally
## (meta "submitted"); additionally grey out its buttons so the answered state
## is visible AND unclickable. Then send the mapped keystroke as the next user
## turn on the ORIGINATING history. Answering a stale card whose terminal
## dialog is long gone is harmless — the keystroke hits the PTY like any
## typed text (terminal-honest).
func _on_passthrough_question_answered(_question_id: String, answer: String, _session_id: String,
		history: ChatHistory, keystroke_by_label: Dictionary, card: Control) -> void:
	if is_instance_valid(card):
		for btn in card.find_children("*", "Button", true, false):
			btn.disabled = true
	var keystroke := str(keystroke_by_label.get(answer, ""))
	# Locked contract: an EMPTY keystroke (Cancel = "" → ESC, handled plugin-
	# side) is never sent as a user turn — sending "" would be an empty
	# message; core does nothing special beyond not sending.
	if keystroke.is_empty():
		return
	_passthrough_send_question_answer(history, keystroke)


## W4: send a keystroke as a normal user turn on a SPECIFIC history (not
## whatever tab is current). Mirrors MCPChatTools._send_message: switch to the
## originating tab, reuse the UNCHANGED send path, restore the tab deferred
## (execute_regular_chat reads current_tab during setup — switching back too
## early causes provider mismatch).
func _passthrough_send_question_answer(history: ChatHistory, keystroke: String) -> void:
	var tab_idx := SingletonObject.ChatList.find(history)
	if tab_idx == -1:
		return  # chat closed under us; its card was freed with the VBox anyway
	var original_tab := current_tab
	current_tab = tab_idx
	execute_regular_chat(keystroke)
	call_deferred("set_current_tab", original_tab)


## Get the last MODEL/ASSISTANT history item (the one that made the tool calls)
func _get_last_model_history_item(history: ChatHistory) -> ChatHistoryItem:
	for i in range(history.HistoryItemList.size() - 1, -1, -1):
		var item = history.HistoryItemList[i]
		if item.Role == ChatHistoryItem.ChatRole.MODEL or item.Role == ChatHistoryItem.ChatRole.ASSISTANT:
			return item
	return null


## Add tool_result blocks for tools that were not executed (due to cancellation, limits, etc.)
## This ensures the conversation can continue without API errors about missing tool_results.
func _add_unexecuted_tool_results(history: ChatHistory, tool_calls: Array, reason: String) -> void:
	var model_chi: ChatHistoryItem = _get_last_model_history_item(history)
	var error_result: String = JSON.stringify({"error": "Tool not executed: %s" % reason})

	for tool_call in tool_calls:
		var tool_id: String = tool_call.get("id", "")
		var tool_name: String = tool_call.get("name", "")
		var tool_args: Dictionary = tool_call.get("arguments", {})

		# Add to ToolExecutions for UI display
		if model_chi:
			var execution_entry = {
				"call_id": tool_id,
				"tool_name": tool_name,
				"arguments": tool_args,
				"status": "error",
				"result": error_result
			}
			model_chi.ToolExecutions.append(execution_entry)
			if model_chi.rendered_node:
				model_chi.rendered_node.update_tool_execution(tool_id, error_result, true)

		# Create hidden tool result history item for API continuity
		var tool_result_item: ChatHistoryItem = ChatHistoryItem.new()
		tool_result_item.Role = ChatHistoryItem.ChatRole.TOOL
		tool_result_item.ToolCallId = tool_id
		tool_result_item.ToolName = tool_name
		tool_result_item.Message = error_result
		tool_result_item.provider = history.provider
		tool_result_item.Visible = false  # Hidden - shown in parent message

		history.HistoryItemList.append(tool_result_item)
		print("[Agent] Added unexecuted tool_result for: %s (reason: %s)" % [tool_name, reason])


## Clean up UI state after agent mode finishes (success or error).
## Re-enables notes and cleans up detached proxies.
## Note: Does NOT touch is_request_active — that is managed by the request lifecycle
## (incremented in execute_regular_chat, decremented after await handle_tool_calls returns).
func _finish_agent_mode(history: ChatHistory = null) -> void:
	# Disable notes in containers
	for i in SingletonObject.notes_container.get_tab_count():
		SingletonObject.notes_container.disable_notes(i)
	for i in SingletonObject.drawer_notes_container.get_tab_count():
		SingletonObject.drawer_notes_container.disable_notes(i)

	if history == null:
		history = SingletonObject.ChatList[current_tab]
	SingletonObject.clear_consumed_proxies(history.HistoryId)


## Resolve mutable locators against the objects alive now. The recovery guard
## keys only by this canonical document handle; it never remembers titles or
## paths that may have been rebound to another document.
static func _live_document_identity(tool_name: String, arguments: Dictionary) -> Dictionary:
	if tool_name not in ["minerva_doc_read", "minerva_doc_write",
			"minerva_doc_edit", "minerva_doc_save"]:
		return {}
	var registry := DocumentRegistry.get_instance()
	var document_id := str(arguments.get("document_id", "")).strip_edges()
	var view_id := str(arguments.get("view_id", "")).strip_edges()
	var editor_name := str(arguments.get("editor_name", "")).strip_edges()
	var path := str(arguments.get("path", "")).strip_edges()
	if (not document_id.is_empty() or not view_id.is_empty()) \
			and not editor_name.is_empty():
		return {}
	if tool_name != "minerva_doc_save" \
			and (not document_id.is_empty() or not view_id.is_empty()) \
			and not path.is_empty():
		return {}
	var pane = SingletonObject.editor_pane
	var editors: Array = pane.get_open_editors() if pane != null else []
	if not document_id.is_empty() and not view_id.is_empty():
		var exact := DocumentIdentity.resolve({"document_id": document_id,
			"view_id": view_id}, editors, SingletonObject.plugin_scene_panel_broker)
		return exact.identity if exact.get("ok", false) else {}
	if not document_id.is_empty():
		var buffer := registry.get_buffer_by_id(document_id)
		if buffer != null:
			return {"document_id": buffer.document_id}
		# Panel-canonical plugin scenes have no DocumentBuffer; their live
		# document handle comes from the owning view itself.
		var panel_document := DocumentIdentity.resolve({"document_id": document_id},
			editors, SingletonObject.plugin_scene_panel_broker)
		return panel_document.identity if panel_document.get("ok", false) else {}
	if not view_id.is_empty():
		var resolved := DocumentIdentity.resolve({"view_id": view_id}, editors,
			SingletonObject.plugin_scene_panel_broker)
		return resolved.identity if resolved.get("ok", false) else {}
	if not editor_name.is_empty():
		var editor = MCPToolUtils.find_editor_by_name(editor_name)
		return DocumentIdentity.describe(editor,
			SingletonObject.plugin_scene_panel_broker) if editor != null else {}
	if not path.is_empty() and registry.has_buffer(path):
		var found := registry.get_or_create_buffer(path)
		if found.get("ok", false):
			return {"document_id": found.buffer.document_id}
	return {}


## Kept as one callable seam so the guard decision and the actual dispatch
## cannot drift apart. Tests use a counting manager to prove blocked calls do
## not execute.
static func _execute_with_document_recovery(mcp_manager, unsupported_guard,
		tool_name: String, tool_args: Dictionary, live_identity: Dictionary,
		current_round: int, caller_chat_id: String, history = null,
		turn: ChatEventPayloads.TurnReport = null) -> Dictionary:
	var recovery_stop: Dictionary = unsupported_guard.blocked_result(
		tool_name, live_identity, current_round)
	if not recovery_stop.is_empty():
		return recovery_stop
	var context := MCPExecutionContext.create("internal", caller_chat_id)
	context.caller_history = history
	if turn != null:
		context.loop_tracker = turn.tool_loop_tracker
	var result: Dictionary = await mcp_manager.execute_tool(
		tool_name, tool_args, caller_chat_id, context)
	unsupported_guard.record_result(tool_name, live_identity, result, current_round)
	if str(result.get("error_code", "")) == "operation_unsupported" \
			and not bool(result.get("retryable", true)):
		var next_tool := str(result.get("next_tool", ""))
		if not next_tool.is_empty() and mcp_manager.has_method("activate_tools_for_workflow"):
			var recovery_tools: Array[String] = ["minerva_doc_read"]
			if next_tool not in recovery_tools:
				recovery_tools.append(next_tool)
			var activation: Dictionary = mcp_manager.activate_tools_for_workflow(
				recovery_tools, history)
			result["recovery_tools"] = activation.get("activated", [])
			var recovery_available := bool(activation.get("available", false))
			result["recovery_available"] = recovery_available
			if not recovery_available:
				var unavailable: Array = activation.get("unavailable", [])
				result["recovery_activation_failed"] = unavailable
				var names: Array[String] = []
				for failure: Dictionary in unavailable:
					names.append(str(failure.get("name", "unknown")))
				result["recovery_message"] = \
					"Recovery tools are unavailable: %s" % ", ".join(names)
	return result


## Handle tool calls from an LLM response in agentic mode.
## Executes tools, adds results to history, and continues the conversation.
## All responses are accumulated into a single message box (accumulator_chi).
## @param history: The chat history
## @param tool_calls: Array of tool calls to execute
## @param current_round: Current round number (for recursion)
## @param accumulator_chi: The first MODEL ChatHistoryItem that accumulates all display content
## @param user_history_item: The user's message, for emitting response_arrived at the end
## `turn_token`, when given, is the turn the tool calls belong to: a turn
## stopped while its continuation prompt is built sends nothing more.
func handle_tool_calls(history: ChatHistory, tool_calls: Array, current_round: int = 0,
					   accumulator_chi: ChatHistoryItem = null,
					   user_history_item: ChatHistoryItem = null,
					   unsupported_guard = null, turn_token: int = -1,
					   completion_recovery_used: bool = false) -> void:
	var max_rounds = history.MaxToolCallRounds if history.MaxToolCallRounds > 0 else DEFAULT_MAX_TOOL_CALL_ROUNDS
	if unsupported_guard == null:
		unsupported_guard = UnsupportedOperationGuard.new()

	var report := _turn_report(history, turn_token)
	var cleanup_history: ChatHistory = history if report != null and report.sequential else null
	# Helper to finish with signal emission
	var finish_with_signal = func():
		_finish_agent_mode(cleanup_history)
		# Emit response_arrived to trigger completion sound
		if user_history_item and accumulator_chi:
			user_history_item.notify_response(accumulator_chi, history)

	if current_round >= max_rounds:
		push_warning("Agent mode: Max tool call rounds (%d) reached, stopping." % max_rounds)
		# Add tool_result blocks for unexecuted tools so conversation can continue
		_add_unexecuted_tool_results(history, tool_calls, "Max tool call rounds (%d) reached" % max_rounds)
		_terminate_turn(history, turn_token, "quota_exhausted", "Max tool call rounds (%d) reached" % max_rounds)
		finish_with_signal.call()
		return

	# Check for cancellation at start
	if SingletonObject.is_cancelled(history.HistoryId):
		SingletonObject.clear_cancelled(history.HistoryId)
		# Add tool_result blocks for unexecuted tools so conversation can continue
		_add_unexecuted_tool_results(history, tool_calls, "Cancelled by user")
		_terminate_turn(history, turn_token, "cancelled", "Cancelled by user")
		finish_with_signal.call()
		return

	var mcp_manager: MCPManager = SingletonObject.get_mcp_manager()

	print("[Agent] Round %d: Processing %d tool calls" % [current_round, tool_calls.size()])

	# Use accumulator if provided, otherwise get the last MODEL item
	var model_chi: ChatHistoryItem = accumulator_chi if accumulator_chi else _get_last_model_history_item(history)

	if model_chi.DisplayMessage.is_empty():
		model_chi.DisplayMessage = model_chi.Message
	if model_chi.DisplayReasoning.is_empty():
		model_chi.DisplayReasoning = model_chi.Reasoning.duplicate(true)

	# Execute each tool call and collect results
	# Batch-level dedup: identical tool+args within the same round reuse cached result
	var _batch_cache: Dictionary = {}
	var frame := Engine.get_process_frames()
	var frame_work_started := Time.get_ticks_usec()

	for i in range(tool_calls.size()):
		var tool_call = tool_calls[i]

		# Check for cancellation before each tool
		if SingletonObject.is_cancelled(history.HistoryId):
			SingletonObject.clear_cancelled(history.HistoryId)
			# Add tool_results for remaining unexecuted tools (current + rest)
			var remaining_tools = tool_calls.slice(i)
			_add_unexecuted_tool_results(history, remaining_tools, "Cancelled by user")
			_terminate_turn(history, turn_token, "cancelled", "Cancelled by user during tool execution")
			finish_with_signal.call()
			return

		var tool_id: String = tool_call.get("id", "")
		var tool_name: String = tool_call.get("name", "")
		var tool_args: Dictionary = tool_call.get("arguments", {})
		var tool_definition: MCPToolDefinition = mcp_manager.tool_registry.get(tool_name)
		var read_only_hint: bool = tool_definition != null and tool_definition.annotations.get("readOnlyHint", false) == true
		var live_document_identity := _live_document_identity(tool_name, tool_args)

		print("[Agent] Executing tool: %s (id=%s)" % [tool_name, tool_id])

		# Add execution entry to model_chi BEFORE executing (status: "calling")
		var execution_entry = {
			"call_id": tool_id,
			"tool_name": tool_name,
			"arguments": tool_args,
			"status": "calling",
			"result": ""
		}
		model_chi.ToolExecutions.append(execution_entry)

		# Update the rendered node to show this tool call
		if is_instance_valid(model_chi.rendered_node):
			model_chi.rendered_node.update_tool_execution(tool_id, "", false)

		# Check path permissions before executing
		var path_error = check_tool_path_permissions(tool_name, tool_args, history.AllowedDirectories)
		var result: Dictionary
		if path_error != null:
			print("[Agent] Tool blocked by AllowedDirectories: %s" % tool_name)
			result = path_error
			unsupported_guard.record_result(tool_name, live_document_identity,
				result, current_round)
		else:
			# Batch dedup: skip if identical tool+args already executed this round.
			# Every call still receives a result; later rounds pass through the
			# recovery seam before any manager dispatch.
			var call_hash: String = (tool_name + JSON.stringify(tool_args)).sha256_text()
			var reusable: bool = tool_name != "minerva_left_pane_view"
			if reusable and _batch_cache.has(call_hash):
				result = _batch_cache[call_hash].duplicate()
				result["_deduped"] = true
				print("[Agent] Dedup: reusing result for %s" % tool_name)
			else:
				result = await _execute_with_document_recovery(mcp_manager,
					unsupported_guard, tool_name, tool_args, live_document_identity,
					current_round, history.HistoryId, history, _turn_report(history, turn_token))
				if reusable:
					_batch_cache[call_hash] = result

		print("[Agent] Tool result: %s" % str(result).left(200))

		var already_existed: bool = result.get("already_existed", false)
		if already_existed:
			result = result.duplicate(true)
			result["existing_resource_hint"] = "An existing resource was reused. Creation arguments are not proof that its contents were imported or replaced. Read its actual contents and schema before editing; use a unique name if a separate artifact was intended."

		# Capture and store the filtered full result before truncation so later
		# prompt projection can dehydrate older tool payloads safely.
		var full_result_str := _filter_tool_result_text(JSON.stringify(result))
		var artifact_note_id := _store_tool_artifact(history, tool_name, tool_args, full_result_str, tool_id)

		# Store a compact window in chat history while keeping the full artifact in agent notes.
		var windowed_result := _build_windowed_tool_result_message(
			tool_name,
			full_result_str,
			artifact_note_id,
			history,
			mcp_manager
		)
		var result_str: String = str(windowed_result.get("text", full_result_str))
		var was_windowed := bool(windowed_result.get("windowed", false))
		var shown_chars := int(windowed_result.get("shown_chars", result_str.length()))
		var original_len = full_result_str.length()
		if was_windowed:
			print("[Agent] Windowed tool result from %d to %d chars" % [original_len, shown_chars])
		elif result_str.length() < original_len:
			print("[Agent] Truncated tool result from %d to %d chars" % [original_len, result_str.length()])

		# Update execution entry with result
		var is_error = result.get("error") != null
		execution_entry["result"] = result_str
		execution_entry["status"] = "error" if is_error else "done"

		# Update the rendered node with the result
		if is_instance_valid(model_chi.rendered_node):
			model_chi.rendered_node.update_tool_execution(tool_id, result_str, is_error)

		# Create tool result history item (hidden - for API continuity only)
		var tool_result_item: ChatHistoryItem = ChatHistoryItem.new()
		tool_result_item.Role = ChatHistoryItem.ChatRole.TOOL
		tool_result_item.ToolCallId = tool_id
		tool_result_item.ToolName = tool_name
		tool_result_item.Message = result_str
		tool_result_item.ToolSummary = _build_tool_summary(tool_name, result, artifact_note_id)
		tool_result_item.ToolArtifactNoteId = artifact_note_id
		tool_result_item.ToolReadOnly = read_only_hint
		tool_result_item.provider = history.provider
		tool_result_item.Visible = false  # Don't render separately - shown in parent message

		# Add to history (this is critical - must happen before continuation)
		history.HistoryItemList.append(tool_result_item)
		history.tool_memory_manager.record_telemetry(history, {
			"last_tool_name": tool_name,
			"last_tool_artifact_note_id": artifact_note_id,
			"last_tool_result_chars": original_len,
			"last_tool_result_windowed": was_windowed,
			"last_tool_result_shown_chars": shown_chars,
		})
		# An asynchronous tool may already have given the scene several frames.
		# Yield after a bounded run of work within the same frame.
		var current_frame := Engine.get_process_frames()
		if current_frame != frame:
			frame = current_frame
			frame_work_started = Time.get_ticks_usec()
		elif Time.get_ticks_usec() - frame_work_started >= 8000:
			await get_tree().process_frame
			frame = Engine.get_process_frames()
			frame_work_started = Time.get_ticks_usec()

		if bool(result.get("terminate_tool_loop", false)):
			if i + 1 < tool_calls.size():
				_add_unexecuted_tool_results(history, tool_calls.slice(i + 1),
					"Stopped after a repeated non-retryable document operation")
			var explanation := str(result.get("error_message", result.get("error", "")))
			model_chi.DisplayMessage += ("\n\n" if not model_chi.DisplayMessage.is_empty() else "") + explanation
			_terminate_turn(history, turn_token, "unsupported_operation_loop", explanation)
			if is_instance_valid(model_chi.rendered_node):
				model_chi.rendered_node.loading_append = false
				model_chi.rendered_node.render()
			finish_with_signal.call()
			return

	# Add tool block marker to message for proper interleaving during render
	# Format: {{TOOL_BLOCK:count}} where count is the number of tool executions for this round
	var tool_count = tool_calls.size()
	if tool_count > 0:
		if not model_chi.DisplayMessage.is_empty():
			model_chi.DisplayMessage += "\n\n{{TOOL_BLOCK:%d}}" % tool_count
		else:
			model_chi.DisplayMessage = "{{TOOL_BLOCK:%d}}" % tool_count

	# Ensure tools are still enabled for continuation request (with filtering)
	if history.provider.has_method("set_tools"):
		var filtered_tools: Array[Dictionary] = mcp_manager.get_tools_for_chat(history)
		history.provider.set_tools(filtered_tools)

	# Check for cancellation before continuation
	if SingletonObject.is_cancelled(history.HistoryId):
		SingletonObject.clear_cancelled(history.HistoryId)
		_terminate_turn(history, turn_token, "cancelled", "Cancelled by user before continuation")
		finish_with_signal.call()
		return

	# Build continuation prompt with tool results
	# Use create_prompt() to properly handle system messages (filters them from messages array
	# and sets provider.system_prompt for Anthropic/Google)
	# NOTE: Use refresh_detached=false to use cached notes (created when tool enabled "Send to LLM")
	# instead of calling the initializer again, which can cause issues with graphics composition
	# Pass history explicitly to avoid current_tab race with concurrent sub-agent chats
	var recovery_note: String = history.tool_memory_manager.completion_recovery_note(history, true) if completion_recovery_used and tool_calls.is_empty() else ""
	var continuation_list := await _prepare_context(history, null, false, turn_token, Callable(), recovery_note)
	# A turn stopped while this prompt was built is over: nothing is sent or
	# finished for it (its Stop did that).
	if turn_token >= 0 and _turn_stopped(history, turn_token):
		return

	print("[Agent] Sending continuation with %d messages" % continuation_list.size())

	# Show loading state at bottom of message (append mode - doesn't hide content)
	if is_instance_valid(model_chi.rendered_node):
		model_chi.rendered_node.loading_append = true

	# Get LLM's response to tool results
	var continuation_response: BotResponse = await generate_content_from_provider(history, continuation_list)

	if not continuation_response:
		print("[Agent] ERROR: No continuation response received")
		if is_instance_valid(model_chi.rendered_node):
			model_chi.rendered_node.loading_append = false
		_terminate_turn(history, turn_token, "error", "No continuation response received")
		finish_with_signal.call()
		return

	model_chi.add_recorded_cost(continuation_response.recorded_cost_usd)

	# Check for errors in response — retry once for transient empty-response errors
	if continuation_response.error:
		print("[Agent] ERROR in response: %s" % continuation_response.error)
		# Retry once for empty/transient errors (e.g., Gemini returning empty content)
		if current_round > 0 and "empty response" in continuation_response.error.to_lower():
			print("[Agent] Retrying continuation after empty response (round %d)..." % current_round)
			await get_tree().create_timer(1.0).timeout
			if turn_token >= 0 and _turn_stopped(history, turn_token):
				return
			continuation_response = await generate_content_from_provider(history, continuation_list)
			if continuation_response:
				model_chi.add_recorded_cost(continuation_response.recorded_cost_usd)
			if continuation_response and not continuation_response.error:
				# Retry succeeded — continue processing below
				pass
			else:
				var err_msg = continuation_response.error if continuation_response else "No response on retry"
				print("[Agent] Retry also failed: %s" % err_msg)
				model_chi.DisplayMessage += "\n\n[Agent Error: %s (retry also failed)]" % err_msg
				if is_instance_valid(model_chi.rendered_node):
					model_chi.rendered_node.loading_append = false
					model_chi.rendered_node.render()
				var retry_error: String = err_msg
				_terminate_turn(history, turn_token, "error", retry_error)
				finish_with_signal.call()
				return
		else:
			# Non-retryable error
			model_chi.DisplayMessage += "\n\n[Agent Error: %s]" % continuation_response.error
			if is_instance_valid(model_chi.rendered_node):
				model_chi.rendered_node.loading_append = false
				model_chi.rendered_node.render()
			var continuation_error: String = continuation_response.error
			_terminate_turn(history, turn_token, "error", continuation_error)
			finish_with_signal.call()
			return

	# A tool-free answer cannot silently complete with explicitly stale evidence.
	# Retry through this same loop once; empty calls execute nothing and invent no results.
	_accumulate_cache_telemetry(continuation_response, history)
	var unverified_notice := ""
	var stale_source: String = history.tool_memory_manager.completion_recovery_note(history, completion_recovery_used)
	if not continuation_response.has_tool_calls() and not stale_source.is_empty():
		if not completion_recovery_used:
			model_chi.OutputTokens += continuation_response.completion_tokens
			var recovery_guard: MCPUnsupportedOperationGuard = unsupported_guard
			await handle_tool_calls(history, [], current_round, model_chi,
				user_history_item, recovery_guard, turn_token, true)
			return
		unverified_notice = "Unverified: no fresh artifact evidence was obtained after changes. Treat the following response as unverified."
	# Process the continuation response
	var continuation_chi: ChatHistoryItem = process_bot_response(continuation_response, history.provider)
	# The visible accumulator owns this round's ledger amount.
	if continuation_chi.RecordedCostUsd >= 0.0:
		continuation_chi.RecordedCostUsd = 0.0
	if not unverified_notice.is_empty():
		continuation_chi.Message = unverified_notice + "\n\n" + continuation_chi.Message
		continuation_chi.Error = unverified_notice

	print("[Agent] Continuation has tool_calls: %s" % continuation_response.has_tool_calls())

	# Append continuation text to accumulator (if any)
	if not continuation_chi.Message.is_empty():
		if model_chi.DisplayMessage.is_empty():
			model_chi.DisplayMessage = continuation_chi.Message
		else:
			model_chi.DisplayMessage += "\n\n" + continuation_chi.Message

	# Accumulate this round's reasoning onto the accumulator so multi-round agent
	# thinking all renders (otherwise only round 1's reasoning would show).
	if not continuation_chi.Reasoning.is_empty():
		model_chi.DisplayReasoning.append_array(continuation_chi.Reasoning)

	# Check if there are more tool calls
	if continuation_response.has_tool_calls():
		continuation_chi.IsToolCall = true
		continuation_chi.ToolCalls = continuation_response.tool_calls
		continuation_chi.Visible = false  # Don't render separately - shown in accumulator

		# Add to history for API continuity (but hidden from UI)
		history.HistoryItemList.append(continuation_chi)

		# NOTE: Do NOT update model_chi.ToolCalls - that would corrupt the API history!
		# The ToolCalls stay with their respective ChatHistoryItems for proper API serialization.
		# We only use ToolExecutions for UI display (which is already being updated correctly).

		# Update the accumulator's rendered node
		if is_instance_valid(model_chi.rendered_node):
			model_chi.rendered_node.loading_append = false
			model_chi.rendered_node.render()
			await get_tree().process_frame
			# Use bottom scroll to follow the growing content (tool calls)
			history.VBox.ensure_node_bottom_is_visible(model_chi.rendered_node)

		# Check for cancellation before recursion
		if SingletonObject.is_cancelled(history.HistoryId):
			SingletonObject.clear_cancelled(history.HistoryId)
			# Add tool_results for unexecuted tools so conversation can continue
			_add_unexecuted_tool_results(history, continuation_response.tool_calls, "Cancelled by user")
			_terminate_turn(history, turn_token, "cancelled", "Cancelled by user before continuation")
			finish_with_signal.call()
			return

		# Recursively handle more tool calls (keep same accumulator)
		await handle_tool_calls(history, continuation_response.tool_calls, current_round + 1,
								   model_chi, user_history_item, unsupported_guard, turn_token, completion_recovery_used)
	else:
		# No more tool calls, finalize the response
		print("[Agent] Final response (no more tool calls)")
		continuation_chi.Visible = false  # Don't render separately

		# Add to history for API continuity (but hidden from UI)
		history.HistoryItemList.append(continuation_chi)
		if not unverified_notice.is_empty() or _turn_uses_left_view(history, turn_token) \
				or (is_instance_valid(SingletonObject.chat) and SingletonObject.chat.is_active_left_view_chat(history)):
			_note_turn_reply(history, turn_token, continuation_chi)

		# Final update to accumulator
		# NOTE: Do NOT clear IsToolCall - the accumulator must retain its tool_calls
		# for API serialization so subsequent requests see the proper message sequence
		if not is_instance_valid(model_chi.rendered_node):
			model_chi.rendered_node = history.VBox.add_history_item(model_chi)
		if is_instance_valid(model_chi.rendered_node):
			model_chi.rendered_node.loading_append = false
			model_chi.rendered_node.first_time_message = true
			model_chi.rendered_node.render()
			await get_tree().process_frame
			# Use bottom scroll to show the final response at the end
			history.VBox.ensure_node_bottom_is_visible(model_chi.rendered_node)

		# Voice mode: speak the final response via TTS (agentic mode)
		# Use continuation_chi.Message (clean final text) not model_chi.DisplayMessage
		# (which has accumulated tool block markers from all rounds)
		var final_text: String = continuation_chi.Message if continuation_chi else model_chi.DisplayMessage
		if not history.CallerDriven and not final_text.is_empty() and is_instance_valid(model_chi.rendered_node) and not _turn_stopped(history, turn_token) and not SingletonObject.is_cancelled(history.HistoryId):
			var user_text := user_history_item.Message if user_history_item else ""
			_voice_speak_chat_response(final_text, user_text, model_chi.rendered_node,
				_turn_origin(history, turn_token), history, _turn_uses_left_view(history, turn_token))

		_terminate_turn(history, turn_token, "completed" if unverified_notice.is_empty() else "error", unverified_notice)
		finish_with_signal.call()


## `promoted` carries the outgoing queue's exemption through to the shared
## trailing-USER decision (see _blocked_by_trailing_user).
var parallel_loading: = preload("res://Scenes/multi_message_loading.tscn")
const ChatParallelRun: = preload("res://Scripts/Models/ChatParallelRun.gd")
## The parallel run being STARTED. It is read once per worker, at the moment
## that worker connects its response handler, and bound into that handler — so
## every response pairs, counts and releases inside the run it belongs to, not
## inside whatever run happens to be current when it arrives late.
var _parallel_run: ChatParallelRun = null


func execute_parallel_chat(text_input: String, turn_token: int, promoted: bool = false) -> void:
	if text_input.is_empty(): return
	if not promoted and not ensure_chat_open():
		return
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	var run: = ChatParallelRun.new()
	run.history = history
	run.turn_token = turn_token
	# Check if we need to do chain of messages
	run.inputs = get_separated_messages(text_input)
	run.expected = run.inputs.size()
	_parallel_run = run
	var multi_message_container:  = MultiSliderContainer.new()
	run.usr_messages_container = SliderContainer.new()
	run.mdl_messages_container = SliderContainer.new()
	multi_message_container.add_child(run.usr_messages_container)
	multi_message_container.add_child(run.mdl_messages_container)
	var parallel_message_loading: = parallel_loading.instantiate()
	history.VBox.add_turn_node(parallel_message_loading)
	history.VBox.scroll_to_bottom()
	history.VBox.add_turn_node(multi_message_container)
	
	run.user_slider_uuid = SingletonObject.generate_UUID()
	run.model_slider_uuid = SingletonObject.generate_UUID()
	run.multi_slider_uuid = SingletonObject.generate_UUID()
	var task_id = WorkerThreadPool.add_group_task(create_message_new, run.expected)
	
	WorkerThreadPool.wait_for_group_task_completion(task_id)


## `user_msg` is the prompt this response answers, bound in by the worker that
## made it, and `run` is the parallel run that worker belongs to. The run
## carries the chat it was started on — the token alone only says WHICH turn,
## and two chats sitting on the same token number would release each other —
## and the delivered/expected count that ends the turn.
##
## The pairing is BOUND, not inferred from arrival order: workers append their
## prompts under the mutex but schedule their deferred emissions afterwards, so
## a worker paused between the two lets a later worker's response arrive first,
## and a queue popped in order then hands each response its neighbour's prompt.
##
## A run whose token the chat no longer holds was stopped, and its response is
## refused HERE, before it touches anything: counting first would leave the live
## run one short of the completion that ends its turn.
func _on_thread_bot_response_arrived(chat_hist_item: ChatHistoryItem = null,
		user_msg: ChatHistoryItem = null, run: ChatParallelRun = null) -> void:
	if chat_hist_item == null or user_msg == null or run == null:
		return
	var history: ChatHistory = run.history
	if history == null:
		history = SingletonObject.ChatList[current_tab]
	if run.turn_token != history.request_turn_token:
		return
	run.mutex.lock()
	run.delivered += 1
	var run_complete: bool = run.is_complete()
	run.mutex.unlock()
	var bot_response: ChatHistoryItem = chat_hist_item
	
	for i in get_tree().get_nodes_in_group("parallelLoadingNode"):
		i.queue_free()
	
	user_msg.SliderContainerId = run.user_slider_uuid
	bot_response.SliderContainerId = run.model_slider_uuid
	user_msg.MultiSliderContainerId = run.multi_slider_uuid
	bot_response.MultiSliderContainerId = run.multi_slider_uuid
	# Every worker's response counts: one that failed fails the turn, even when
	# a later worker's reply is the one reported.
	if not _is_model_item(bot_response) or not bot_response.Error.is_empty():
		_note_turn_termination(history, run.turn_token, "error")
	if run_complete:
		if history.provider is HumanProvider:
			_silence_turn(history, run.turn_token)
		_note_turn_reply(history, run.turn_token, bot_response)
		_release_chat_turn(history, run.turn_token)

	if SingletonObject.is_cancelled(history.HistoryId):
		SingletonObject.clear_cancelled(history.HistoryId)
		return
	var usr_msg_node: = history.VBox.add_history_item(user_msg, false)
	var mdl_msg_node: = history.VBox.add_history_item(bot_response, false)
	if user_msg.provider is HumanProvider:
		
		run.usr_messages_container.add_child(usr_msg_node)
		usr_msg_node.regeneratable = false
		usr_msg_node.render()
		
		run.mdl_messages_container.add_child(mdl_msg_node)
		mdl_msg_node.regeneratable = false
		mdl_msg_node.render()
		mdl_msg_node.set_edit()
	else:
		usr_msg_node.render()
		run.usr_messages_container.add_child(usr_msg_node)
		run.mdl_messages_container.add_child(mdl_msg_node)
		_add_plugin_activity_card(bot_response, mdl_msg_node)


func create_message_new(inputs_idx: int) -> void:
	var run: ChatParallelRun = _parallel_run
	if run == null:
		return
	print("paralel messages idx:" + str(inputs_idx))
	run.mutex.lock()
	var message = run.inputs.pop_front()
	run.mutex.unlock()
	print("message from thread #%d: %s" % [inputs_idx, message])
	var history: ChatHistory = run.history
	var user_history_item: ChatHistoryItem = create_user_history_item(message)
	
	# Bind THIS prompt and THIS run into the handler. The prompt, because the
	# response is paired with whatever the handler is handed, and the emissions
	# of concurrent workers reach the main thread in no fixed order. The run,
	# because a response that arrives after the run was cancelled and another
	# started must not release the replacement, and one that arrives after a tab
	# switch must not release whatever chat is current.
	user_history_item.response_arrived.connect(
		_on_thread_bot_response_arrived.bind(user_history_item, run))
	
	# The chat's own provider, not the item's: create_user_history_item leaves
	# the item's provider null, so testing the item here never took this branch.
	if history.provider is HumanProvider:
		# A human provider answers by hand: there is no request to make and no
		# bot response to wait for — the model half is the empty item the owner
		# types into. The worker still owns one share of the run, so it delivers
		# that half through the same handler as every other worker; a worker
		# that returned here left `delivered` short of `expected`, so the run
		# never completed and its turn was never released.
		user_history_item.provider = history.provider
		var human_answer: = ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT,
			ChatHistoryItem.ChatRole.MODEL, "")
		human_answer.provider = history.provider
		run.mutex.lock()
		history.HistoryItemList.append(user_history_item)
		history.HistoryItemList.append(human_answer)
		run.mutex.unlock()
		# Deferred for the same reason as the provider path below: the handler's
		# node work belongs on the main thread, and this runs on a worker.
		user_history_item.notify_response.call_deferred(human_answer, history)
		return

	# make a chat request
	var history_list: = await create_prompt(user_history_item, true, null, Callable(), history, run.turn_token)
	if _turn_stopped(history, run.turn_token):
		return
	
	user_history_item.EstimatedTokenCost = int(history.provider.estimate_tokens_from_prompt(history_list))
	
	
	var bot_response: BotResponse = await generate_content_from_provider(history, history_list)

	# Create history item from bot response
	var chi = process_bot_response(bot_response, history.provider)

	# Update user message node with input tokens (prompt tokens for this turn)
	if bot_response != null:
		user_history_item.InputTokens = bot_response.prompt_tokens
		if bot_response.recorded_cost_usd >= 0.0:
			user_history_item.add_recorded_cost(0.0)

	run.mutex.lock()
	history.HistoryItemList.append(user_history_item)
	history.HistoryItemList.append(chi)
	run.mutex.unlock()
	
	## Inform the user history item that the response has arrived. Deferred
	## because the handler adds and renders message nodes, refreshes controls
	## and can start the next turn — main-thread work, and this function is a
	## WorkerThreadPool task.
	user_history_item.notify_response.call_deferred(chi, history)


func check_for_create_files(input: String) -> bool:
	if input.split("\n")[0].to_lower().contains("create"):
		return true
	else:
		return false


func get_separated_messages(input: String) -> Array[String]:
	var _inputs_to_return : Array[String] = []
	for i in input.strip_edges().split("\n"):
		_inputs_to_return.append(i)
	return _inputs_to_return

# TODO: check if changing the active tab during the request causes any trouble
#signal my_signal(value)

	
## This function takes `partial_chi` and prompts model to finish the response
## merging the new and the initial response into one and returning it.
func continue_response(partial_chi: ChatHistoryItem) -> ChatHistoryItem:
	# make a chat request with temporary chat history item
	var history: ChatHistory = null
	for candidate in SingletonObject.ChatList:
		if partial_chi in candidate.HistoryItemList:
			history = candidate
			break
	if history == null:
		return partial_chi
	var provider := partial_chi.provider if partial_chi.provider != null else history.provider
	var request := GenerationOptions.request_from_history(history, partial_chi)
	var temp_chi = provider.continue_partial_response(partial_chi)
	# A turn starting on the chat while this prompt is built makes it stale.
	var turn_token := history.request_turn_token
	var history_list: Array[Variant] = await create_prompt(temp_chi, true, provider, Callable(), history, turn_token)
	if _turn_stopped(history, turn_token):
		return partial_chi
	var bot_response: BotResponse = await generate_content_from_provider(history, history_list, request, provider)

	if not bot_response:
		return partial_chi
	partial_chi.add_recorded_cost(bot_response.recorded_cost_usd)
	if not str(bot_response.error).is_empty():
		SingletonObject.create_toast_notification(str(bot_response.error), ToastNotification.Type.WARNING)
		if is_instance_valid(partial_chi.rendered_node):
			partial_chi.rendered_node.render()
		return partial_chi

	partial_chi.Message += " %s" % bot_response.text
	partial_chi.Complete = bot_response.complete

	# set the history item for the rendered node so it gets rerendered
	if is_instance_valid(partial_chi.rendered_node):
		partial_chi.rendered_node.history_item = partial_chi

	# var chi = ChatHistoryItem.new()
	# chi.Role = ChatHistoryItem.ChatRole.MODEL
	# # merge the two responses
	# chi.Message = "%s %s" % [partial_chi.Message, bot_response.text]

	# ## Inform the user history item that the response has arrived
	# partial_chi.response_arrived.emit(partial_chi)

	return partial_chi

## Render a full chat history response
func render_single_chat(item: ChatHistoryItem):
	SingletonObject.ChatList[current_tab].HistoryItemList.append(item)

	# Ask the Vbox to add the message
	# and save the rendered node to the chat history item, si we can delete it if needed
	item.rendered_node = SingletonObject.ChatList[current_tab].VBox.add_history_item(item)
	


## Will remove the chat history item from the history and remove the rendered node.
## if `auto_merge` is false, this function will only delete the given history item and it's rendered node,
## otherwise, it will automatically merge next message with previous so preserve the user/model turn
func remove_chat_history_item(item: ChatHistoryItem, history: ChatHistory = null, auto_merge:= true):
	if item.rendered_node:
		item.rendered_node.queue_free()
	else:
		push_warning("Trying to delete chat history item %s with no rendered node attached to it" % item)
		return
	
	# if `auto_merge` is true, keep the item until we find previous and next history items
	# and delete it at the end
	if not auto_merge:
		history.HistoryItemList.erase(item)
		return

	if not history:
		for h in SingletonObject.ChatList:
			if h.HistoryItemList.has(item):
				history = h
				break

	if not history:
		push_error("Trying to remove history item %s not present in any history item list" % item)
		return

	var item_index = history.HistoryItemList.find(item)

	var previous: ChatHistoryItem
	var next: ChatHistoryItem

	if item_index > 0:
		previous = history.HistoryItemList[item_index-1]

	if item_index < history.HistoryItemList.size()-1:
		next = history.HistoryItemList[item_index+1]

	# Removing this conditional check causes issues with instruction tuning, 
	# violating the expected User/Assistant/User/Assistant order.  
	# This block ensures that adjacent messages from the same role are merged,  
	# maintaining structured conversation flow.  
	#  
	# TODO: Implement an Unsplit function to reverse the merging process,  
	# allowing split messages to be recombined into a single entry.
	
	if previous and next and previous.Role == next.Role:
		previous.merge(next)
		previous.rendered_node.find_child("UnsplitButton").visible = true
		remove_chat_history_item(next, history, false)
		previous.rendered_node.history_item = previous
			
	history.HistoryItemList.erase(item)


## Will hide the chat history item. If `remove_pair` is true
## and the item is user message it will also hide the answer or 
## the question if the item is bot message if the item is present in any chat history.
func hide_chat_history_item(item: ChatHistoryItem, history: ChatHistory = null, remove_pair: = true):	
	item.Visible = false
	item.rendered_node.render()

	if not remove_pair: return
	
	if not history:
		for h in SingletonObject.ChatList:
			if h.HistoryItemList.has(item):
				history = h
				break

	if not history:
		push_warning("Hiding history item %s not present in any history item list" % item)
		return
		
	var item_index = history.HistoryItemList.find(item)
	## if the item is user message, check if there's next message that's model and hide it
	if item.Role == ChatHistoryItem.ChatRole.USER:
		if history.HistoryItemList.size() > item_index:
			var next_item = history.HistoryItemList[item_index+1]
			if next_item.Role == ChatHistoryItem.ChatRole.MODEL:
				next_item.Visible = false
				next_item.rendered_node.render()
	## if the item is user message, check if there's previous message that's user and hide it
	elif item.Role == ChatHistoryItem.ChatRole.MODEL:
		if item_index > 0:
			var previous_item = history.HistoryItemList[item_index-1]
			if previous_item.Role == ChatHistoryItem.ChatRole.USER:
				previous_item.Visible = false
				previous_item.rendered_node.render()


func _add_plugin_activity_card(item: ChatHistoryItem, reply_node: Control) -> void:
	var raw_activity: Variant = item.HcpData.get("activity", [])
	if not raw_activity is Array:
		return
	var activity: Array = raw_activity
	if activity.is_empty():
		return
	var message: MessageMarkdown = reply_node as MessageMarkdown
	if message == null:
		return
	var card: PluginChatActivityCardScript = PluginChatActivityCardScene.instantiate() as PluginChatActivityCardScript
	message.v_box_container.add_child(card)
	card.set_activity(activity, str(item.get_instance_id()))


func render_history(chat_history: ChatHistory):

	# The history owns this signal, so the bound value must not retain it.
	var report_change := _on_history_agent_mode_changed.bind(chat_history.get_instance_id())
	if not chat_history.agent_mode_changed.is_connected(report_change):
		chat_history.agent_mode_changed.connect(report_change)

	# Create wrapper VBoxContainer to hold header and scroll container
	var wrapper = VBoxContainer.new()
	wrapper.name = chat_history.HistoryName if not chat_history.HistoryName.is_empty() else "Chat"
	wrapper.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	wrapper.size_flags_vertical = Control.SIZE_EXPAND_FILL

	# Create and setup ChatHeader at top of each tab
	var ChatHeaderScript = load("res://Scripts/UI/Controls/ChatHeader.gd")
	var header: ChatHeader = ChatHeaderScript.new()
	var tool_manager: MCPManager = SingletonObject.get_mcp_manager()
	var skill_manager: SkillManager = SingletonObject.get_skill_manager()
	header.setup(chat_history, tool_manager, skill_manager)
	header.agent_mode_toggled.connect(_on_chat_header_agent_mode_toggled.bind(chat_history))
	wrapper.add_child(header)

	# Create a ScrollContainer and set flags
	var scroll_container = ScrollContainer.new()
	#scroll_container.follow_focus
	scroll_container.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll_container.size_flags_vertical = Control.SIZE_EXPAND_FILL

	# create a derived VBoxContainer for chats and add to the scroll container
	var vboxChat: VBoxChat = VBoxChat.new(self)
	vboxChat.chat_history = chat_history
	chat_history.VBox = vboxChat

	scroll_container.add_child(vboxChat)
	wrapper.add_child(scroll_container)

	# A chat created while a group is selected lands in that group. Otherwise the
	# filter hides it the instant it appears and the chat looks like it was never
	# created — worst for agent-spawned chats the user did not initiate.
	# _initializing_pane marks the load path, where memberships are already set.
	if not _initializing_pane and str(chat_history.ChatGroupId).is_empty() and not chat_history.Deleted:
		chat_history.ChatGroupId = default_group_for_new_chat()

	# set the scroll container name and add it to the pane.
	var _name = chat_history.HistoryName
	#scroll_container.name = _name
	%tcChats.add_child(wrapper)
	var tab_idx = %tcChats.get_tab_idx_from_control(wrapper)
	%tcChats.set_tab_title(tab_idx, _name)

	# Re-run the filter now that a tab exists. Adding a chat changes what the
	# strip should show — and, since the pane hides itself when nothing matches,
	# it is also what brings the pane BACK after the first chat is created.
	# Deferred so the new tab is fully registered first.
	call_deferred("_apply_tab_filters")
	call_deferred("_refresh_group_dock")
	if not _initializing_pane:
		_emit_directory_change(chat_history, ChatEventPayloads.CHANGE_CREATED)

	# Eagerly create the agent-notes tab for agent chats so it's visible
	# before any tool calls happen.
	if chat_history.AgentModeEnabled or chat_history.IsAgentChat:
		_get_agent_notes_tab(chat_history)
	
	var multi_slider_containers: = {}
	var slider_containers: = {}
	for item in chat_history.HistoryItemList:
		if item.is_cancelled_core_job():
			continue
		# if the SliderContainerId if empty it means is a stand alone item and we just add it
		if item.SliderContainerId == "" and item.MultiSliderContainerId == "": 
			vboxChat.add_history_item(item)
		elif multi_slider_containers.has(item.MultiSliderContainerId):
			if slider_containers.has(item.SliderContainerId):
				var slider: = slider_containers.get(item.SliderContainerId) as SliderContainer
				slider.add_child(vboxChat.add_history_item(item, false))
			else:
				var new_slider_cont = SliderContainer.new()
				new_slider_cont.add_child(vboxChat.add_history_item(item, false))
				var multi_slider: = multi_slider_containers.get(item.MultiSliderContainerId) as MultiSliderContainer
				multi_slider.add_child(new_slider_cont)
				slider_containers.set(item.SliderContainerId, new_slider_cont)
		else:
			var new_multi_slider_cont: = MultiSliderContainer.new()
			var slider: SliderContainer = SliderContainer.new()
			new_multi_slider_cont.add_child(slider)
			slider.add_child(vboxChat.add_history_item(item, false))
			slider_containers.set(item.SliderContainerId, slider)
			multi_slider_containers.set(item.MultiSliderContainerId, new_multi_slider_cont)
			vboxChat.add_child(new_multi_slider_cont)
		if is_instance_valid(item.rendered_node):
			_add_plugin_activity_card(item, item.rendered_node)

	if not chat_history.model_migration_notice.is_empty():
		vboxChat.add_program_message(chat_history.model_migration_notice)
	var unavailable := ModelResolver.unavailable_message(chat_history.provider)
	if not unavailable.is_empty():
		vboxChat.add_program_message(unavailable)
	call_deferred("_resume_core_jobs", chat_history)


# Called when the node enters the scene tree for the first time.
func _ready():
	var delivery: SpeechDelivery = SingletonObject.speech_delivery
	var count: Label = get_node_or_null("%SpeechMissedCount")
	if delivery != null and count != null:
		delivery.changed.connect(_refresh_speech_count.bind(delivery, count))
		_refresh_speech_count(delivery, count)

	self.get_tab_bar().tab_close_display_policy = TabBar.CLOSE_BUTTON_SHOW_ALWAYS
	self.get_tab_bar().tab_close_pressed.connect(_on_close_tab.bind(self))

	# The tab bar forwards all three drag callbacks here. The drop side already
	# handled note-onto-chat linking; the SOURCE slot was empty (Callable()) and
	# now supplies the chat-tab payload the group dock accepts.
	#
	# Supplying custom drag data supersedes TabBar.drag_to_rearrange_enabled, and
	# reordering is load-bearing — _on_child_order_changed() derives ChatList
	# from child order. So rather than lose it, the drop side below reimplements
	# reordering for our own payload: drop on a group card = regroup, drop on the
	# tab bar = reorder. Both gestures survive.
	self.get_tab_bar().mouse_filter = MOUSE_FILTER_PASS
	self.get_tab_bar().set_drag_forwarding(_get_chat_tab_drag_data, _can_drop_note_on_chat, _drop_note_on_chat)

	# Right-click a tab for group actions. Cleaner than overloading the
	# double-click timer, which already means "rename this chat".
	self.get_tab_bar().tab_rmb_clicked.connect(_on_tab_rmb_clicked)

	# SingletonObject.initialize_chats(self)
	%AISettings.create_system_prompt_message.connect(add_new_system_prompt_item)

	# Hide old AgentModeToggle in chat controls - agent mode is now per-chat via ChatHeader
	%AgentModeToggle.hide()

	# Recompute DisabledTools for focused chats when MCP connects (tool registry may differ).
	# IMPORTANT: Do NOT call get_mcp_manager() here — it would create the MCPManager before
	# initialize_mcp() runs, causing it to skip connect_minerva_server(). Defer the connection.
	call_deferred("_connect_mcp_signals")

	# Add Compact button to chat controls (before the stop button)
	_compact_button = Button.new()
	_compact_button.text = "C"
	_compact_button.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_compact_button.tooltip_text = "Compact chat history to reduce context size"
	_compact_button.pressed.connect(_on_compact_pressed)
	_compact_button.disabled = true
	audio_stop_1.get_parent().add_child(_compact_button)
	audio_stop_1.get_parent().move_child(_compact_button, audio_stop_1.get_index())

	# TTS playback player for voice conversation mode
	_tts_player = AudioStreamPlayer.new()
	add_child(_tts_player)

	# Connect transcription signal for voice mode auto-send + TTS
	SingletonObject.AtT.transcription_completed.connect(_on_voice_transcription_completed)

	# Local Voice Support client (always-listening mode).
	_voice_gateway = VoiceGatewayClientScript.new()
	add_child(_voice_gateway)
	_voice_gateway.engagement_changed.connect(_on_engagement_changed)
	_voice_gateway.transcription_ready.connect(_on_gateway_transcription_ready)
	_voice_gateway.transcription_stream_started.connect(_on_gateway_transcription_stream_started)
	_voice_gateway.transcription_stream_finished.connect(_on_gateway_transcription_stream_finished)
	_voice_gateway.connected_to_gateway.connect(_on_gateway_connected)
	_voice_gateway.disconnected_from_gateway.connect(_on_gateway_disconnected)
	_voice_gateway.gateway_start_failed.connect(_on_gateway_start_failed)
	_voice_gateway.wake_word_detected.connect(_on_gateway_wake_word)


	# Always-listening toggle switch with state label — top bar
	var listen_hbox := HBoxContainer.new()
	listen_hbox.add_theme_constant_override("separation", 4)

	_engagement_toggle = CheckButton.new()
	_engagement_toggle.text = ""
	_engagement_toggle.tooltip_text = "Toggle always-listening voice mode"
	_engagement_toggle.toggled.connect(_on_engagement_toggle_changed)
	listen_hbox.add_child(_engagement_toggle)

	_engagement_state_label = Label.new()
	_engagement_state_label.text = "Voice Off"
	_engagement_state_label.add_theme_color_override("font_color", Color(0.5, 0.5, 0.5))
	_engagement_state_label.add_theme_font_size_override("font_size", 11)
	listen_hbox.add_child(_engagement_state_label)
	_bind_voice_feedback_sources(SingletonObject.AtT, _voice_gateway)

	# Place in top bar, left of CloneChatButton
	var vbox3: Node = get_parent().get_parent().get_parent()
	if vbox3:
		var clone_btn: Node = vbox3.find_child("CloneChatButton", true, false)
		if clone_btn and clone_btn.get_parent():
			var parent_hbox: Node = clone_btn.get_parent()
			parent_hbox.add_child(listen_hbox)
			parent_hbox.move_child(listen_hbox, clone_btn.get_index())

			# "Focused Chat" button — creates a chat with a fixed tool set
			var new_chat_btn: Node = vbox3.find_child("btnNewChat", true, false)
			if new_chat_btn and new_chat_btn.get_parent():
				var focused_btn := Button.new()
				focused_btn.tooltip_text = "Create a focused chat with a fixed tool set (no dynamic tool discovery)"
				focused_btn.focus_mode = Control.FOCUS_NONE
				var bot_icon = load("res://assets/icons/robot_AI.png")
				if bot_icon:
					focused_btn.icon = bot_icon
				focused_btn.pressed.connect(_on_focused_chat_pressed)
				new_chat_btn.get_parent().add_child(focused_btn)
				new_chat_btn.get_parent().move_child(focused_btn, new_chat_btn.get_index())

				# "Passthrough Chat" button — chat bound to a terminal-backed plugin.
				var passthrough_btn := IconsButton.new()
				# Match New Chat's layout and themed button states; only the icon and
				# action differ.
				passthrough_btn.flat = new_chat_btn.flat
				passthrough_btn.size_flags_horizontal = new_chat_btn.size_flags_horizontal
				passthrough_btn.size_flags_vertical = new_chat_btn.size_flags_vertical
				passthrough_btn.custom_minimum_size = new_chat_btn.custom_minimum_size
				passthrough_btn.theme = new_chat_btn.theme
				passthrough_btn.theme_type_variation = new_chat_btn.theme_type_variation
				passthrough_btn.icon_24 = load("res://assets/icons/horizontal_arrows_24.svg") as Texture2D
				passthrough_btn.icon_48 = load("res://assets/icons/horizontal_arrows_48.svg") as Texture2D
				passthrough_btn.icon_68 = load("res://assets/icons/horizontal_arrows_68.svg") as Texture2D
				passthrough_btn.icon = passthrough_btn.icon_24
				passthrough_btn.tooltip_text = "New passthrough chat"
				passthrough_btn.focus_mode = new_chat_btn.focus_mode
				passthrough_btn.pressed.connect(_on_passthrough_chat_pressed)
				new_chat_btn.get_parent().add_child(passthrough_btn)
				new_chat_btn.get_parent().move_child(passthrough_btn, new_chat_btn.get_index())

	# Auto-start Voice Support if always_listening was previously enabled.
	var cfg := SingletonObject.get_voice_config()
	if cfg.always_listening:
		_engagement_toggle.set_pressed_no_signal(true)
		call_deferred("_auto_start_voice")

	#this is for overriding the separation in the open file dialog
	#this seems to be the only way I can access it
	var hbox: HBoxContainer = %AttachFileDialog.get_vbox().get_child(0)
	hbox.set("theme_override_constants/separation", 12)

	SingletonObject.note_toggled.connect(_on_note_toggled)
	SingletonObject.note_changed.connect(_on_note_changed)

	SingletonObject.Chats = self

	# Setup debounce timer for token estimation (300ms delay)
	_token_estimation_timer = Timer.new()
	_token_estimation_timer.one_shot = true
	_token_estimation_timer.wait_time = 0.3
	_token_estimation_timer.timeout.connect(_on_token_estimation_timer_timeout)
	add_child(_token_estimation_timer)

	# Apply the group/archive/delete filter after all chats are loaded (deferred
	# so the tabs exist).
	call_deferred("_apply_tab_filters")

	# Mount the group dock above the tab strip.
	call_deferred("_ensure_group_dock")


## Accept drops on the chat tab bar: a Note (links it to that chat) or a chat
## tab (reorders it, replacing the built-in rearrange that our drag source
## supersedes).
func _can_drop_note_on_chat(at_position: Vector2, data: Variant) -> bool:
	if data is Note:
		return get_tab_idx_at_point(at_position) != -1
	if data is Dictionary and str((data as Dictionary).get("kind", "")) == "chat_tab":
		return true
	return false


func _drop_note_on_chat(at_position: Vector2, data: Variant) -> void:
	if data is Dictionary and str((data as Dictionary).get("kind", "")) == "chat_tab":
		_reorder_chat_tab(at_position, data as Dictionary)
		return
	if not data is Note:
		return
	var tab_idx: int = get_tab_idx_at_point(at_position)
	if tab_idx < 0 or tab_idx >= SingletonObject.ChatList.size():
		return
	var history: ChatHistory = SingletonObject.ChatList[tab_idx]
	(data as Note).link_to_chat(history.HistoryId)
	SingletonObject.create_toast_notification("Linked \"%s\" to %s" % [(data as Note).title, history.HistoryName])


## Reorder a chat tab dropped back onto the tab bar.
##
## Moving the child is what actually reorders: _on_child_order_changed() then
## rebuilds ChatList from child order, which is why the payload's HistoryId is
## resolved to a CURRENT index here rather than trusting the index captured when
## the drag began.
func _reorder_chat_tab(at_position: Vector2, payload: Dictionary) -> void:
	var history := find_chat_by_id(str(payload.get("chat_id", "")))
	if history == null:
		return
	var from_idx := SingletonObject.ChatList.find(history)
	if from_idx < 0 or from_idx >= get_tab_count():
		return
	var to_idx: int = get_tab_idx_at_point(at_position)
	if to_idx < 0:
		to_idx = get_tab_count() - 1
	if to_idx == from_idx:
		return
	var moving := get_tab_control(from_idx)
	var target := get_tab_control(to_idx)
	if moving == null or target == null:
		return
	# A tab index is NOT a child index: _ready() also parents lifetime-of-pane
	# infrastructure here (the TTS player, Voice Support, the token-estimation
	# timer), so child N and tab N diverge. Passing the tab index straight to
	# move_child() drops the chat somewhere among those nodes and leaves the tab
	# order unchanged. Translate through the TARGET tab's real child index, the
	# way TabContainer's own rearrange does.
	move_child(moving, target.get_index())
	_apply_tab_filters()
	_refresh_group_dock()


## Handle global input - ESC key triggers stop
func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and event.keycode == KEY_ESCAPE:
		var esc_history: ChatHistory = SingletonObject.ChatList[current_tab] if current_tab >= 0 and current_tab < SingletonObject.ChatList.size() else null
		if esc_history and esc_history.is_request_active:
			_on_audio_stop_1_pressed()
			get_viewport().set_input_as_handled()


# if a note is enabled/disabled recalculate the token cost
func _on_note_toggled(_note: Note, _on: bool):
	update_token_estimation()

# if a note is changed recalculate the token cost
func _on_note_changed(_note: Note,):
	update_token_estimation()

## Closing a chat tab soft-deletes it (DCR 01a017494904).
##
## Previously this handed the Control to Undo.gd's 180-second timer and called
## remove_child(), so undo was time-limited, pinned a live Control in memory,
## and was lost on restart. Now the chat stays in ChatList with Deleted = true
## and the filter hides it, which makes undo unlimited and save/load-durable.
func _on_close_tab(tab: int, closed_tab_container: TabContainer):
	self.control = closed_tab_container.get_tab_control(tab)
	self.container = closed_tab_container
	if tab < 0 or tab >= SingletonObject.ChatList.size():
		# Nothing to soft-delete (index out of step with ChatList) — fall back to
		# the old removal so a stray tab can still be closed.
		if self.control:
			closed_tab_container.remove_child(self.control)
		if get_tab_count() < 1:
			buffer_control_chats.show()
		return
	delete_chat(SingletonObject.ChatList[tab])

## Feature development -- create a button and add it to the upper chat vbox?
func _on_btn_test_pressed():
	if len(SingletonObject.ChatList) <= current_tab:
		_on_new_chat()

	# Pretend we did a chat like "Write hello world in python" and got a BotResponse that made sense.
	var item:= ChatHistoryItem.new()
	#test_response.FullText = "Here is how you write hello world in python:\n```python\nprint (\"Hello World\")\n```"
	item.Message = """
		## Markdown
		Here is how you write hello world in python:
		print ("Hello World")
	"""
	self.render_single_chat(item)
	pass # Replace with function body.


func clear_all_chats():
	for entry: ChatOutgoingQueue.Entry in _outgoing_queue.clear_all():
		_free_pending_bubble(entry)
	_sequential_box_sends.clear()
	# This pane (the tcChats TabContainer) holds the chat tabs AS its children, but
	# _ready() also parents lifetime-of-pane infrastructure here: the TTS player and
	# always-listening Voice Support. Those are created ONCE in _ready and never
	# rebuilt, so freeing them on a chat wipe (which runs on New/Open/Load Project)
	# leaves voice TTS and wake-word listening silently dead for the rest of the
	# session. Wipe only the chat tabs; preserve the infrastructure nodes.
	for child in get_children():
		if child == _tts_player or child == _voice_gateway:
			continue
		remove_child(child)
		child.queue_free()


func update_token_estimation(provider: BaseProvider = null):

	if not provider:
		# if we don't have any chats use the selected provider from the dropdown
		var active := current_chat()
		if active == null:
			provider = _provider_option_button.get_selected_provider()
		else:
			provider = active.provider

	if provider == null:
		return

	# Use fast estimation that avoids expensive base64 encoding
	var token_count = await _estimate_tokens_fast(provider)

	%EstimatedTokensLabel.text = "%s¢" % [snapped( (provider.token_cost * token_count) * 100, 0.01)]
	if (provider.token_cost * token_count) * 100 < 0.01:
		%EstimatedTokensLabel.text = "%s¢" % 0.01


## Fast token estimation that avoids expensive operations like base64 encoding.
## Only does the full create_prompt() when actually sending messages.
func _estimate_tokens_fast(provider: BaseProvider) -> float:
	var token_count: float = 0.0

	# Estimate tokens from user input text
	token_count += provider.estimate_tokens(%txtMainUserInput.text)

	# Estimate tokens from chat history (text and images)
	var history: ChatHistory = current_chat()
	if history != null:
		for chat: ChatHistoryItem in history.HistoryItemList:
			token_count += provider.estimate_tokens(chat.Message)
			# Also count images in chat history
			for img: Image in chat.Images:
				if img:
					var tiles_x = ceil(img.get_width() / 512.0)
					var tiles_y = ceil(img.get_height() / 512.0)
					token_count += (tiles_x * tiles_y) * 170.0 + 85.0

	# Estimate tokens from enabled notes (text notes directly, images by dimensions)
	for i in SingletonObject.notes_container.get_tab_count():
		for note: Note in SingletonObject.notes_container.get_notes(i):
			if note.enabled:
				token_count += _estimate_note_tokens(note)

	for i in SingletonObject.drawer_notes_container.get_tab_count():
		for note: Note in SingletonObject.drawer_notes_container.get_notes(i):
			if note.enabled:
				token_count += _estimate_note_tokens(note)

	# Estimate tokens from detached notes (editor notes with "send to chat" enabled)
	for proxy_note in SingletonObject.detached_note_proxies:
		var note: Note = await proxy_note.create_note(true)  # use_cached=true
		if note:
			token_count += _estimate_note_tokens(note)

	return token_count


## Estimate tokens for a note without expensive encoding
func _estimate_note_tokens(note: Note) -> float:
	match note.type:
		Note.Type.TEXT:
			var controls = note.get_controls_container() as NoteTextControls
			if controls:
				return float(controls.content.length()) / 4.0  # Rough estimate: 4 chars per token
		Note.Type.IMAGE:
			var controls = note.get_controls_container() as NoteImageControls
			if controls:
				# Use cached image property (no GPU copy, no encoding)
				var img: Image = controls.image
				if img:
					# Estimate image tokens from dimensions (OpenAI formula)
					var tiles_x = ceil(img.get_width() / 512.0)
					var tiles_y = ceil(img.get_height() / 512.0)
					return (tiles_x * tiles_y) * 170.0 + 85.0
	return 0.0

# region Edit provider Title

func show_title_edit_dialog(tab: int):
	%EditTitleDialog.set_meta("mode", "chat")
	%EditTitleDialog.set_meta("tab", tab)
	%EditTitleDialog.title = "Change Chat Title"
	%LineEdit.text = get_tab_title(tab)
	%LineEdit.select_all()
	%LineEdit.call_deferred("grab_focus")
	%EditTitleDialog.popup_centered()


func _on_edit_title_dialog_confirmed():
	# The dialog is shared with group renames; "mode" says which. Absent meta
	# means a chat retitle, so pre-existing callers keep working unchanged.
	if str(%EditTitleDialog.get_meta("mode", "chat")) == "group":
		var gid := str(%EditTitleDialog.get_meta("group_id", ""))
		var proposed: String = %LineEdit.text
		if not gid.is_empty() and rename_group(gid, proposed):
			_refresh_group_dock()
		return

	var tab = %EditTitleDialog.get_meta("tab")
	var new_name: String = %LineEdit.text
	if tab == null:
		return
	rename_chat(int(tab), new_name)


## Retitle the chat at tab index `tab`. False when no chat is at that index.
func rename_chat(tab: int, new_name: String) -> bool:
	if tab < 0 or tab >= SingletonObject.ChatList.size():
		return false
	set_tab_title(tab, new_name)
	var history: ChatHistory = SingletonObject.ChatList[tab]
	history.HistoryName = new_name
	_sync_agent_notes_tab_title(history)
	_emit_directory_change(history, ChatEventPayloads.CHANGE_RENAMED)
	return true


func _on_line_edit_text_submitted(_new_text: String) -> void:
	_on_edit_title_dialog_confirmed()
	%EditTitleDialog.hide()


# Detect the double click and open the title edit popup
var clicked:= false
func _on_tab_clicked(tab: int):
	if clicked: show_title_edit_dialog(tab)
	clicked = true
	get_tree().create_timer(0.4).timeout.connect(func(): clicked = false)

# endregion

## Function:
# Loads a file and raises a signal to the singleton for the memory tabs
# to attach a file.
func _on_btn_attach_file_pressed():
	var size_x: = get_viewport_rect().size.x * 0.70
	var size_y: = 500
	
	%AttachFileDialog.popup_centered(Vector2(size_x, size_y))

func _on_attach_file_dialog_files_selected(paths: PackedStringArray):
	%AttachFileDialog.exclusive = false
	for fp in paths:
		var note: = Note.create_file_note(fp.get_file(), fp)
		note.initialized.connect(func(): note.expanded = false)
		SingletonObject.notes_container.add_note(note)


func _on_btn_chat_settings_pressed():
	%AISettings.load_current_chat_settings()
	%AISettings.popup_centered()


func _on_compact_pressed() -> void:
	if SingletonObject.ChatList.is_empty():
		return
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	if history.is_request_active:
		return
	if await compact_chat(history):
		_update_compact_button()
	else:
		SingletonObject.create_toast_notification("Nothing to compact while keeping the last exchange.", ToastNotification.Type.INFO)


func open_ledger_browser() -> void:
	%LedgerBrowser.open(false)


func archive_current_chat() -> void:
	if SingletonObject.ChatList.is_empty():
		return
	var idx: int = current_tab
	if idx < 0 or idx >= SingletonObject.ChatList.size():
		return
	var history: ServiceHistory = SingletonObject.ChatList[idx]
	if history.Archived:
		history.Archived = false
		SingletonObject.create_toast_notification("Chat restored: %s" % history.HistoryName)
	else:
		history.Archived = true
		SingletonObject.create_toast_notification("Chat archived: %s" % history.HistoryName)
	_apply_archive_filter()
	_emit_directory_change(history, ChatEventPayloads.CHANGE_CLOSED if history.Archived
		else ChatEventPayloads.CHANGE_RESTORED)


func set_show_archived(show_archived: bool) -> void:
	_showing_archived = show_archived
	_apply_archive_filter()


func is_showing_archived() -> bool:
	return _showing_archived


#region Chat groups + tab filtering (DCR 01a017494904)

## Emitted whenever group membership, the active group, or the deleted set
## changes — the dock re-renders from this rather than polling.
signal chat_groups_changed()

## One turn of a chat ended (see ChatEventPayloads.turn_completed): emitted
## once per turn, by _release_chat_turn or, for a stopped turn, _cancel_chat_turn.
signal chat_turn_completed(payload: Dictionary)

## A chat changed or the project replaced the whole directory.
signal chat_directory_changed(payload: Dictionary)


func _on_history_agent_mode_changed(_enabled: bool, history_id: int) -> void:
	var history := instance_from_id(history_id) as ServiceHistory
	if history != null and not _initializing_pane and history in SingletonObject.ChatList:
		_emit_directory_change(history, ChatEventPayloads.CHANGE_AGENT_MODE)


func emit_directory_reset() -> void:
	chat_directory_changed.emit({
		"change": ChatEventPayloads.CHANGE_RESET,
		"directory_epoch": SingletonObject.chat_directory_epoch,
	})


func _emit_directory_change(history: ServiceHistory, change: String) -> void:
	chat_directory_changed.emit(ChatEventPayloads.directory_changed(history, change, _membership_of(history)))
	_schedule_active_chat_check()


## The chat on screen, or its name or group, changed
## (ChatEventPayloads.active_chat); ActiveChatTracker decides when.
signal chat_active_changed(payload: Dictionary)

var _active_chat_tracker: ActiveChatTracker = ActiveChatTracker.new()


func active_chat_payload() -> Dictionary:
	var history: ChatHistory = current_chat()
	var group_id: String = _effective_group_id(history) if history != null else ChatGroupRegistry.UNGROUPED
	return ChatEventPayloads.active_chat(history, group_id, SingletonObject.chat_groups.get_name(group_id))


func _schedule_active_chat_check() -> void:
	if is_inside_tree() and _active_chat_tracker.request_check():
		get_tree().process_frame.connect(_check_active_chat, CONNECT_ONE_SHOT)


func _check_active_chat() -> void:
	var payload := active_chat_payload()
	if _active_chat_tracker.settle(payload):
		chat_active_changed.emit(payload)


## The input box and mic button, for callers outside the pane that drive them
## the way the Stream Deck does. Submitting goes through submit_chat.
func get_user_input_text() -> String:
	return txt_main_user_input.text


func set_user_input_text(text: String) -> void:
	txt_main_user_input.text = text


func get_mic_button() -> BaseButton:
	return get_node_or_null("%btnMicrophone") as BaseButton


## Currently selected group VIEW. Either a ChatGroupRegistry sentinel
## (VIEW_ALL / VIEW_UNGROUPED / VIEW_DELETED) or a real group id.
var _active_group_id: String = ChatGroupRegistry.VIEW_ALL


## The chat currently ON SCREEN, or null when the filter is showing none.
##
## `ChatList.is_empty()` is NOT a substitute: since the strip gained filtering, a
## populated list can still have nothing selected (current_tab == -1 while every
## tab is hidden). Every read of ChatList[current_tab] that can run while a
## filter is active must come through here.
func current_chat() -> ChatHistory:
	if current_tab < 0 or current_tab >= SingletonObject.ChatList.size():
		return null
	return SingletonObject.ChatList[current_tab]


func get_active_group_id() -> String:
	return _active_group_id


## Drop all per-project group state.
##
## MUST run whenever the project changes. The registry is replaced on load, but
## _active_group_id and the group-delete snapshot are NOT part of it, and a
## stale `grp_N` id survives into the next project: it either filters every chat
## out (the id is absent there) or — worse, because it looks like it worked —
## silently selects an UNRELATED group that happens to have been minted with the
## same ordinal. A carried-over undo snapshot can likewise recreate the previous
## project's group inside this one.
func reset_group_state() -> void:
	_active_group_id = ChatGroupRegistry.VIEW_ALL
	_last_dissolved_group = {}


## Select a group view and re-filter. Unknown ids fall back to All rather than
## stranding the user in a view that can never contain a tab.
func set_active_group(group_id: String) -> void:
	var target := group_id
	if not ChatGroupRegistry.is_view_sentinel(target) and not SingletonObject.chat_groups.has_group(target):
		target = ChatGroupRegistry.VIEW_ALL
	if target == _active_group_id:
		return
	_active_group_id = target
	_apply_tab_filters()
	chat_groups_changed.emit()


## The group a chat effectively belongs to. A ChatGroupId that no longer names a
## live group (project edited by hand, group pruned mid-flight) resolves to
## ungrouped instead of leaving the chat unreachable in every view.
func _effective_group_id(history: ServiceHistory) -> String:
	if history == null:
		return ChatGroupRegistry.UNGROUPED
	var gid := str(history.ChatGroupId)
	if gid.is_empty() or not SingletonObject.chat_groups.has_group(gid):
		return ChatGroupRegistry.UNGROUPED
	return gid


## The single visibility predicate. All THREE axes — group, archived, deleted —
## are combined in ChatGroupRegistry.should_show(), which is static and
## dependency-free so the full matrix is testable without a live pane.
func _tab_should_be_visible(history: ServiceHistory) -> bool:
	if history == null:
		return false
	return ChatGroupRegistry.should_show(
		_active_group_id,
		_effective_group_id(history),
		history.Archived,
		history.Deleted,
		_showing_archived
	)


## Apply the 3-axis filter to the tab strip.
##
## Filters by HIDING, never by reparenting: set_tab_hidden() drops a tab from
## the strip while its child stays in place, so the ChatList[i] <-> tab i
## coupling that 58 index sites and _on_child_order_changed() depend on
## survives untouched.
func _apply_tab_filters() -> void:
	var any_visible := false
	var current_is_visible := false
	var tab_count := get_tab_count()
	for i in range(SingletonObject.ChatList.size()):
		if i >= tab_count:
			break
		var visible_now := _tab_should_be_visible(SingletonObject.ChatList[i])
		set_tab_hidden(i, not visible_now)
		if visible_now:
			any_visible = true
			if i == current_tab:
				current_is_visible = true

	if not current_is_visible:
		if any_visible:
			for i in range(tab_count):
				if not is_tab_hidden(i):
					current_tab = i
					break
		elif tab_count > 0:
			# Deselect. TabContainer shows current_tab's control WITHOUT checking
			# whether that tab is hidden, so leaving a selection here keeps a
			# filtered-out chat rendering. It accepts -1 only once every tab is
			# hidden — which the loop above has just done.
			current_tab = -1

	# The gap inherited from the old archive-only filter: when NOTHING is
	# visible the "switch to first visible" loop silently did nothing, leaving
	# the last chat's content on screen under an empty tab strip. An empty group
	# hits this immediately, so surface the buffer control instead.
	if buffer_control_chats:
		if any_visible:
			buffer_control_chats.hide()
		else:
			buffer_control_chats.show()

	_set_pane_empty_state(not any_visible)
	_refresh_tab_tooltips()
	_schedule_active_chat_check()
	if SingletonObject.chat != null:
		SingletonObject.chat._queue_left_view_update()


## Show the whole tab container, or the empty-state placeholder instead.
##
## THE BUG THIS FIXES — reported as "making a group loses the chat": create a
## chat, create a group (which selects the new, empty group), then click All.
## The tab comes back but the pane under it is blank.
##
## Cause: when EVERY tab is hidden, `current_tab` still names one of them, and
## TabContainer keeps that control on screen — it does not consult the tab's
## hidden flag. So an empty group leaves the filtered-out chat rendering, and
## the container's own repaint then races the filter on the way back, resolving
## the contradiction by showing nothing.
##
## Trying to own child visibility directly loses that race: TabContainer
## re-shows the current tab's control right after.
##
## The fix is to DESELECT (current_tab = -1) in _apply_tab_filters, which the
## engine accepts once every tab is hidden and which stops the content drawing.
## This function must NOT touch `visible`: chat.gd's mode switcher already owns
## tcChats.visible for Chat/Notes/Coco, and a second writer with a different
## opinion is what made the pane's shading depend on which one ran last.
func _set_pane_empty_state(is_empty: bool) -> void:
	if buffer_control_chats:
		buffer_control_chats.visible = is_empty
	if _empty_group_label:
		_empty_group_label.visible = is_empty
		if is_empty:
			_empty_group_label.text = _empty_state_text()


## What to say when the strip is empty — an empty GROUP is a very different
## situation from having no chats at all, and looking identical is what made
## this read as data loss.
func _empty_state_text() -> String:
	if SingletonObject.ChatList.is_empty():
		return ""
	if _active_group_id == ChatGroupRegistry.VIEW_DELETED:
		return "No deleted chats."
	if _active_group_id == ChatGroupRegistry.VIEW_UNGROUPED:
		return "Every chat is in a group.  ·  Pick All above to see them."
	if not ChatGroupRegistry.is_view_sentinel(_active_group_id):
		return "\"%s\" has no chats yet.\n\nDrag a chat tab onto its card to move it in, or pick All above." % SingletonObject.chat_groups.get_name(_active_group_id)
	if not _showing_archived:
		return "Every chat is archived.  ·  Turn on Show Archived to see them."
	return ""


## Back-compat alias. External callers (MainScene's ledger menu) and the
## deferred call in _ready still name the archive filter.
func _apply_archive_filter() -> void:
	_apply_tab_filters()


## Say which group a tab is in, and that it has a context menu at all.
##
## Nothing else advertises the tab right-click, and it is the ONLY affordance
## that always works for moving a chat between groups — the dock cards can
## scroll out of view, and before this change the Ungrouped card disappeared
## entirely once every chat was grouped.
func _refresh_tab_tooltips() -> void:
	var n: int = min(get_tab_count(), SingletonObject.ChatList.size())
	for i in range(n):
		var history: ServiceHistory = SingletonObject.ChatList[i]
		if history == null:
			continue
		var lines: Array[String] = [str(history.HistoryName)]
		var gname := SingletonObject.chat_groups.get_name(_effective_group_id(history))
		if history.Deleted:
			lines.append("Deleted — right-click to restore")
		else:
			lines.append("Group: %s" % (gname if not gname.is_empty() else "Ungrouped"))
			lines.append("Right-click to move it, ungroup it, or delete it.")
			lines.append("Or drag it onto a group card.")
		set_tab_tooltip(i, "\n".join(lines))


## Ids of groups still referenced by a LIVE chat. Deleted chats park their group
## in PreDeleteGroupId and so do not keep an empty group alive.
func _live_group_ids() -> Array:
	var ids: Array = []
	for history in SingletonObject.ChatList:
		if history == null or history.Deleted:
			continue
		var gid := str(history.ChatGroupId)
		if not gid.is_empty() and not ids.has(gid):
			ids.append(gid)
	return ids


## Drop groups whose last chat has left, then make sure the active view still
## points at something that exists.
func prune_empty_groups() -> void:
	var removed := SingletonObject.chat_groups.prune_empty(_live_group_ids())
	if removed.is_empty():
		return
	# Pruning changes the registry, which no ServiceHistory setter covers.
	SingletonObject.save_state(false)
	if removed.has(_active_group_id):
		_active_group_id = ChatGroupRegistry.VIEW_ALL
		_apply_tab_filters()


## Move a chat into a group ("" = ungrouped). Returns false if the id names no
## known group, so a caller cannot silently strand a chat.
func set_chat_group(history: ServiceHistory, group_id: String) -> bool:
	if history == null:
		return false
	if not group_id.is_empty() and not SingletonObject.chat_groups.has_group(group_id):
		return false
	var previous_group := _membership_of(history)
	if history.Deleted:
		# A deleted chat's membership lives in PreDeleteGroupId; writing
		# ChatGroupId here would resurrect an empty group.
		history.PreDeleteGroupId = group_id
	else:
		history.ChatGroupId = group_id
	if not group_id.is_empty():
		# Arms the group for implicit destruction. Until a chat has joined, a new
		# empty group is left alone so it can be filled by dragging.
		SingletonObject.chat_groups.mark_populated(group_id)
	prune_empty_groups()
	_apply_tab_filters()
	chat_groups_changed.emit()
	if _membership_of(history) != previous_group:
		_emit_directory_change(history, ChatEventPayloads.CHANGE_REGROUPED)
	return true


func set_chat_group_by_index(tab_idx: int, group_id: String) -> bool:
	if tab_idx < 0 or tab_idx >= SingletonObject.ChatList.size():
		return false
	return set_chat_group(SingletonObject.ChatList[tab_idx], group_id)


func find_chat_by_id(history_id: String) -> ServiceHistory:
	for history in SingletonObject.ChatList:
		if history != null and str(history.HistoryId) == history_id:
			return history
	return null


## Create a group and select it. Optionally moves `history` in as its first
## member, which is what dropping a tab on the "+" card does.
func create_group(group_name: String = ChatGroupRegistry.DEFAULT_GROUP_NAME, history: ServiceHistory = null) -> String:
	var gid := SingletonObject.chat_groups.create_group(group_name)
	if history != null:
		set_chat_group(history, gid)
	set_active_group(gid)
	# The registry is not a ServiceHistory, so nothing auto-marks the project
	# dirty here. Without this an empty group — the one case deliberately kept
	# alive until explicitly deleted — is lost with no save prompt.
	SingletonObject.save_state(false)
	chat_groups_changed.emit()
	return gid


## Snapshot of the last group dissolved by delete_group(), so the destruction is
## undoable. Holds {id, name, chat_ids} — one group deep, which is what an
## accidental delete needs; older ones are recoverable by recreating and
## reassigning, and keeping a full stack would outlive the ids it references.
var _last_dissolved_group: Dictionary = {}


## Explicitly delete a group. Its chats are NOT deleted — they move to
## `reassign_to` ("" = ungrouped), which must name a real group if non-empty.
##
## Groups also die implicitly when their last chat leaves (prune_empty_groups);
## this is the deliberate version, for dissolving a group whose chats you want
## to keep. Undoable via undo_group_delete().
func delete_group(group_id: String, reassign_to: String = ChatGroupRegistry.UNGROUPED) -> Dictionary:
	if not SingletonObject.chat_groups.has_group(group_id):
		return {"ok": false, "error": "Unknown group: %s" % group_id}
	if not reassign_to.is_empty():
		if reassign_to == group_id:
			return {"ok": false, "error": "Cannot reassign a group's chats to itself"}
		if not SingletonObject.chat_groups.has_group(reassign_to):
			return {"ok": false, "error": "Unknown reassign target: %s" % reassign_to}

	var moved: Array[String] = []
	for history in SingletonObject.ChatList:
		if history == null:
			continue
		var touched := false
		# Deleted chats park their membership in PreDeleteGroupId; rewrite that
		# too, or restoring one later would resurrect a group that is gone. It
		# must ALSO be recorded — a chat whose only reference was the parked one
		# would otherwise never be reattached by undo.
		if str(history.PreDeleteGroupId) == group_id:
			history.PreDeleteGroupId = reassign_to
			touched = true
		if str(history.ChatGroupId) == group_id:
			history.ChatGroupId = reassign_to
			touched = true
		if touched:
			moved.append(str(history.HistoryId))
			_emit_directory_change(history, ChatEventPayloads.CHANGE_REGROUPED)

	_last_dissolved_group = {
		"id": group_id,
		"name": SingletonObject.chat_groups.get_name(group_id),
		"chat_ids": moved,
		# Undo must be able to tell "this chat is where the delete left it" from
		# "the user has since moved it somewhere else".
		"reassigned_to": reassign_to,
		"was_populated": SingletonObject.chat_groups.is_populated(group_id),
	}
	SingletonObject.chat_groups.remove_group(group_id)
	if _active_group_id == group_id:
		_active_group_id = ChatGroupRegistry.VIEW_ALL
	_apply_tab_filters()
	chat_groups_changed.emit()
	SingletonObject.save_state(false)
	return {"ok": true, "group_id": group_id, "reassigned_to": reassign_to, "chat_ids": moved}


## Which field currently holds a chat's group membership. A deleted chat's live
## ChatGroupId is cleared and its membership parked, so the authoritative field
## depends on the chat's state — and it can change between a delete_group() and
## its undo, if the chat is deleted or restored in between.
static func _membership_of(history: ServiceHistory) -> String:
	if history == null:
		return ""
	return str(history.PreDeleteGroupId) if history.Deleted else str(history.ChatGroupId)


static func _set_membership(history: ServiceHistory, group_id: String) -> void:
	if history == null:
		return
	if history.Deleted:
		history.PreDeleteGroupId = group_id
	else:
		history.ChatGroupId = group_id


## Undo the last delete_group(): recreate it with its original id and name, and
## put back the members that are still where the delete left them.
##
## A chat the user has moved elsewhere since the delete is LEFT ALONE — undoing
## a group must not silently yank chats out of wherever they now live. The test
## is whether the chat's current membership still equals the reassign target;
## that also covers chats deleted or restored in the interim, because
## _membership_of() follows the state change.
func undo_group_delete() -> Dictionary:
	if _last_dissolved_group.is_empty():
		return {"ok": false, "error": "No group deletion to undo"}

	var gid := str(_last_dissolved_group.get("id", ""))
	if SingletonObject.chat_groups.has_group(gid):
		# Something has re-minted this id. Keep the snapshot rather than
		# discarding it on a failed attempt.
		return {"ok": false, "error": "Group %s already exists" % gid}

	var snapshot: Dictionary = _last_dissolved_group.duplicate(true)
	_last_dissolved_group = {}
	var reassigned_to := str(snapshot.get("reassigned_to", ""))

	# forced_id keeps every chat's stored ChatGroupId meaningful without a
	# rewrite, which is the same reason chats store ids rather than names.
	var restored := SingletonObject.chat_groups.create_group(str(snapshot.get("name", "")), gid)

	var reattached: Array[String] = []
	var skipped: Array[String] = []
	for raw_id in snapshot.get("chat_ids", []):
		var history := find_chat_by_id(str(raw_id))
		if history == null:
			continue
		if _membership_of(history) != reassigned_to:
			skipped.append(str(raw_id))
			continue
		_set_membership(history, restored)
		reattached.append(str(raw_id))
		_emit_directory_change(history, ChatEventPayloads.CHANGE_REGROUPED)

	# Restore the prunable-or-not state rather than inferring it: a group that
	# was populated before the delete stays prunable even if every one of its
	# chats has since been moved away.
	if bool(snapshot.get("was_populated", not reattached.is_empty())):
		SingletonObject.chat_groups.mark_populated(restored)

	# A group that comes back with no members and WAS populated would be pruned
	# by the next sweep, so run one now rather than leaving a doomed card up.
	prune_empty_groups()
	_apply_tab_filters()
	chat_groups_changed.emit()
	SingletonObject.save_state(false)
	return {
		"ok": true,
		"group_id": restored,
		"name": SingletonObject.chat_groups.get_name(restored),
		"chat_ids": reattached,
		"skipped_chat_ids": skipped,
	}


func can_undo_group_delete() -> bool:
	return not _last_dissolved_group.is_empty()


func rename_group(group_id: String, group_name: String) -> bool:
	if not SingletonObject.chat_groups.rename_group(group_id, group_name):
		return false
	SingletonObject.save_state(false)
	chat_groups_changed.emit()
	_schedule_active_chat_check()
	return true


## Live (non-deleted, non-archived-unless-shown) chat count for a group card.
func count_in_group(group_id: String) -> int:
	var n := 0
	for history in SingletonObject.ChatList:
		if history == null:
			continue
		if group_id == ChatGroupRegistry.VIEW_DELETED:
			if history.Deleted:
				n += 1
			continue
		if history.Deleted:
			continue
		if history.Archived and not _showing_archived:
			continue
		if group_id == ChatGroupRegistry.VIEW_ALL:
			n += 1
		elif group_id == ChatGroupRegistry.VIEW_UNGROUPED:
			if _effective_group_id(history) == ChatGroupRegistry.UNGROUPED:
				n += 1
		elif _effective_group_id(history) == group_id:
			n += 1
	return n


## Group a newly created chat should land in.
##
## Without this, creating a chat while a group is selected drops it into
## Ungrouped and the filter hides it instantly — the chat looks like it never
## appeared. Matters most for agent-spawned chats, which the user did not
## initiate and would not think to go looking for.
func default_group_for_new_chat() -> String:
	if ChatGroupRegistry.is_view_sentinel(_active_group_id):
		return ChatGroupRegistry.UNGROUPED
	return _active_group_id


#region Delete-as-state

## Soft-delete a chat: hide it and park its group, rather than removing the tab.
##
## Nothing leaves ChatList, so _on_child_order_changed() has nothing to rebuild
## and every index stays valid. Undo is therefore unlimited in time and survives
## save/load, because the state serialises with the chat like Archived does.
func delete_chat(history: ServiceHistory) -> bool:
	if history == null or history.Deleted:
		return false
	history.PreDeleteGroupId = str(history.ChatGroupId)
	history.ChatGroupId = ChatGroupRegistry.UNGROUPED
	history.DeletedAt = int(Time.get_unix_time_from_system())
	history.DeletedSeq = _next_delete_seq()
	history.Deleted = true
	for entry: ChatOutgoingQueue.Entry in _outgoing_queue.clear_sequential(history.HistoryId):
		_free_pending_bubble(entry)
	history.LeftViewPluginId = ""
	history.LeftViewId = ""
	# Soft-delete leaves the request running and the history restorable. Its
	# report is consumed by release/cancel, including while the tab is hidden.
	prune_empty_groups()
	_apply_tab_filters()
	chat_groups_changed.emit()
	_emit_directory_change(history, ChatEventPayloads.CHANGE_CLOSED)
	SingletonObject.create_toast_notification("Chat deleted: %s (restore from the Deleted group)" % history.HistoryName)
	return true


## Restore a soft-deleted chat to the group it came from, or to Ungrouped if
## that group has since been pruned.
func restore_chat(history: ServiceHistory) -> bool:
	if history == null or not history.Deleted:
		return false
	var target := str(history.PreDeleteGroupId)
	if not target.is_empty() and not SingletonObject.chat_groups.has_group(target):
		target = ChatGroupRegistry.UNGROUPED
	history.Deleted = false
	history.DeletedAt = 0
	history.DeletedSeq = 0
	history.ChatGroupId = target
	history.PreDeleteGroupId = ""
	_apply_tab_filters()
	chat_groups_changed.emit()
	_emit_directory_change(history, ChatEventPayloads.CHANGE_RESTORED)
	SingletonObject.create_toast_notification("Chat restored: %s" % history.HistoryName)
	# Bring the restored chat back on screen.
	var idx := SingletonObject.ChatList.find(history)
	if idx >= 0 and idx < get_tab_count() and not is_tab_hidden(idx):
		current_tab = idx
	return true


## Next monotonic deletion sequence number.
##
## Derived from the live set rather than a member counter so it survives project
## load without a separate restore step: whatever the highest stored sequence
## is, the next delete beats it.
func _next_delete_seq() -> int:
	var highest := 0
	for history in SingletonObject.ChatList:
		if history != null and int(history.DeletedSeq) > highest:
			highest = int(history.DeletedSeq)
	return highest + 1


## Return deleted chats in reverse deletion order.
##
## Ordered by DeletedSeq, NOT DeletedAt: two chats closed in the same second
## share a timestamp, and an untied sort then picks an arbitrary one. HistoryId
## breaks any residual tie (chats deleted before DeletedSeq existed all carry 0)
## so the order is at least stable rather than sort-implementation-defined.
func list_deleted_chats() -> Array[ServiceHistory]:
	var out: Array[ServiceHistory] = []
	for history in SingletonObject.ChatList:
		if history != null and history.Deleted:
			out.append(history)
	out.sort_custom(func(a, b):
		var sa := int(a.DeletedSeq)
		var sb := int(b.DeletedSeq)
		if sa != sb:
			return sa > sb
		var ta := int(a.DeletedAt)
		var tb := int(b.DeletedAt)
		if ta != tb:
			return ta > tb
		return str(a.HistoryId) > str(b.HistoryId)
	)
	return out


func restore_last_deleted_chat() -> bool:
	var deleted := list_deleted_chats()
	if deleted.is_empty():
		return false
	return restore_chat(deleted[0])


## Permanently drop soft-deleted chats.
##
## NOTHING is purged automatically: a deleted chat keeps its full
## HistoryItemList, so the Deleted group grows the .minproj without bound, but
## silently discarding a user's chat is the worse failure. Purging is an
## explicit action; `older_than_days` < 0 empties the whole Deleted group.
## Returns the number of chats freed.
func purge_deleted_chats(older_than_days: int = -1) -> int:
	var cutoff := 0
	if older_than_days >= 0:
		cutoff = int(Time.get_unix_time_from_system()) - older_than_days * 86400
	var doomed: Array[ServiceHistory] = []
	for history in SingletonObject.ChatList:
		if history == null or not history.Deleted:
			continue
		if older_than_days < 0 or int(history.DeletedAt) <= cutoff:
			doomed.append(history)
	if doomed.is_empty():
		return 0
	# Remove the tab controls back-to-front so the indices of the not-yet-removed
	# entries stay valid; _on_child_order_changed then rebuilds ChatList from
	# what is left.
	var indices: Array[int] = []
	for history in doomed:
		var idx := SingletonObject.ChatList.find(history)
		if idx >= 0:
			indices.append(idx)
	indices.sort()
	indices.reverse()
	for idx in indices:
		if idx < get_tab_count():
			var tab_control := get_tab_control(idx)
			if tab_control:
				remove_child(tab_control)
				tab_control.queue_free()
	prune_empty_groups()
	_apply_tab_filters()
	chat_groups_changed.emit()
	SingletonObject.save_state(false)
	return doomed.size()

#endregion Delete-as-state


#region Group dock

const ChatGroupDockScript = preload("res://Scripts/UI/Controls/ChatGroupDock/ChatGroupDock.gd")
const ChatGroupCardScript = preload("res://Scripts/UI/Controls/ChatGroupDock/ChatGroupCard.gd")

var _group_dock: ChatGroupDock = null
## Placeholder shown in place of the tab strip when the active filter matches
## nothing. Explains WHY it is empty; a blank pane reads as lost data.
var _empty_group_label: Label = null


## Mount the dock directly above the tab strip, inside the chats pane.
##
## Built in code rather than in Chat.tscn so the dock has no scene-order
## coupling: it is inserted at this TabContainer's own index in its parent, so
## it lands above the tabs wherever the pane is placed.
func _ensure_group_dock() -> void:
	if is_instance_valid(_group_dock):
		return
	var host := get_parent()
	if host == null:
		return
	_group_dock = ChatGroupDockScript.new()
	_group_dock.name = "ChatGroupDock"
	host.add_child(_group_dock)
	host.move_child(_group_dock, get_index())

	# The dock takes over BufferControlChats' vertical reserve instead of adding
	# to it. That spacer is an empty 27.5px Control shown when there are no
	# chats; with the dock above the strip, it was pushing the chats content box
	# ~28px below the Editor's and Notes' — visibly making one of the three panes
	# start lower and run shorter than the other two.
	#
	# Zeroing its MINIMUM SIZE rather than hiding it is deliberate:
	# ProjectMenuActions.update_buffer_controls() owns its VISIBILITY, and taking
	# that over would recreate exactly the two-writer conflict that made the
	# pane's shading depend on call ordering. Size and visibility stay with
	# different owners.
	if buffer_control_chats:
		buffer_control_chats.custom_minimum_size.y = 0.0

	_empty_group_label = Label.new()
	_empty_group_label.name = "ChatGroupEmptyState"
	_empty_group_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_empty_group_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_empty_group_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_empty_group_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_empty_group_label.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_empty_group_label.add_theme_color_override("font_color", Color("#8fb2bc"))
	_empty_group_label.visible = false
	host.add_child(_empty_group_label)
	host.move_child(_empty_group_label, get_index() + 1)

	_group_dock.group_selected.connect(_on_dock_group_selected)
	_group_dock.group_rename_requested.connect(_on_dock_group_rename_requested)
	_group_dock.chat_dropped_on_group.connect(_on_dock_chat_dropped)
	_group_dock.create_group_requested.connect(_on_dock_create_group_requested)
	_group_dock.card_context_menu_requested.connect(_on_dock_card_context_menu)

	apply_default_dock_state()

	if not chat_groups_changed.is_connected(_refresh_group_dock):
		chat_groups_changed.connect(_refresh_group_dock)
	if not SingletonObject.chat_groups.groups_changed.is_connected(_refresh_group_dock):
		SingletonObject.chat_groups.groups_changed.connect(_refresh_group_dock)

	_refresh_group_dock()


func get_group_dock() -> ChatGroupDock:
	return _group_dock


## Set the dock's collapse state to suit the project that just opened.
##
## A project with no groups gets a COLLAPSED dock: the owner runs 1-3 chats most
## of the time and wants no grouping chrome at all then, so 68px of a 545px pane
## should not be spent advertising a feature nothing is using. A project that
## HAS groups opens expanded, because the groups are the navigation.
##
## Called only at project-open boundaries, never on refresh — otherwise it would
## keep overriding a collapse the user performed by hand.
func apply_default_dock_state() -> void:
	if not is_instance_valid(_group_dock):
		return
	_group_dock.set_collapsed(SingletonObject.chat_groups.size() == 0)


## Build the card row: All, Ungrouped (only when non-empty), every group in
## creation order, Deleted (only when non-empty), then "+".
##
## Ungrouped and Deleted are hidden while empty so the common case — a few
## chats, no groups — costs no horizontal room beyond "All" and "+".
func build_group_card_snapshot() -> Array[Dictionary]:
	var cards: Array[Dictionary] = []
	cards.append({
		"kind": ChatGroupCardScript.Kind.ALL,
		"id": ChatGroupRegistry.VIEW_ALL,
		"name": "All",
		"color": ChatGroupRegistry.NEUTRAL_COLOR,
		"count": count_in_group(ChatGroupRegistry.VIEW_ALL),
	})

	# Shown whenever ANY group exists, even at count 0. It is the only drop
	# target for taking a chat back OUT of a group, and gating it on
	# ungrouped_count > 0 meant it vanished the moment you grouped your last
	# loose chat — the drag gesture disappeared exactly when it became the one
	# you needed.
	var ungrouped_count := count_in_group(ChatGroupRegistry.VIEW_UNGROUPED)
	if SingletonObject.chat_groups.size() > 0:
		cards.append({
			"kind": ChatGroupCardScript.Kind.UNGROUPED,
			"id": ChatGroupRegistry.VIEW_UNGROUPED,
			"name": "Ungrouped",
			"color": ChatGroupRegistry.NEUTRAL_COLOR,
			"count": ungrouped_count,
		})

	for g in SingletonObject.chat_groups.list_groups():
		cards.append({
			"kind": ChatGroupCardScript.Kind.GROUP,
			"id": str(g["id"]),
			"name": str(g["name"]),
			"color": g["color"],
			"count": count_in_group(str(g["id"])),
		})

	var deleted_count := count_in_group(ChatGroupRegistry.VIEW_DELETED)
	if deleted_count > 0:
		cards.append({
			"kind": ChatGroupCardScript.Kind.DELETED,
			"id": ChatGroupRegistry.VIEW_DELETED,
			"name": "Deleted",
			"color": Color("#ff7a7a"),
			"count": deleted_count,
		})

	# No trailing "+" card: creating a group moved to the dock header, where it
	# is reachable whether the row has overflowed or the dock is collapsed.
	return cards


func _refresh_group_dock() -> void:
	if not is_instance_valid(_group_dock):
		return
	_group_dock.render_cards(build_group_card_snapshot(), _active_group_id)


func _on_dock_group_selected(group_id: String) -> void:
	set_active_group(group_id)
	_refresh_group_dock()


func _on_dock_group_rename_requested(group_id: String) -> void:
	show_group_rename_dialog(group_id)


func _on_dock_chat_dropped(group_id: String, chat_id: String) -> void:
	var history := find_chat_by_id(chat_id)
	if history == null:
		return
	var target := group_id
	if target == ChatGroupRegistry.VIEW_UNGROUPED:
		target = ChatGroupRegistry.UNGROUPED
	if set_chat_group(history, target):
		var label := SingletonObject.chat_groups.get_name(target)
		SingletonObject.create_toast_notification(
			"Moved \"%s\" to %s" % [history.HistoryName, label if not label.is_empty() else "Ungrouped"]
		)
	_refresh_group_dock()


## "+" pressed, or a chat dropped on it. A dropped chat becomes the new group's
## first member and the rename editor opens immediately, so naming is the next
## keystroke rather than a separate act.
func _on_dock_create_group_requested(chat_id: String) -> void:
	var history := find_chat_by_id(chat_id) if not chat_id.is_empty() else null
	var gid := create_group(ChatGroupRegistry.DEFAULT_GROUP_NAME, history)
	# "+" works while collapsed, but a new group is empty and gets selected — so
	# a collapsed dock would leave the user with an emptied tab strip and no
	# visible card explaining why. Expand so the new card and the name picker
	# arrive together.
	if is_instance_valid(_group_dock):
		_group_dock.set_collapsed(false)
	_refresh_group_dock()
	show_group_rename_dialog(gid)


## Right-click menu for a dock card. The pane builds it because the available
## actions depend on pane state the card cannot see (whether a group delete is
## waiting to be undone).
var _card_menu: PopupMenu = null
var _card_menu_group_id: String = ""

const _CARD_MENU_RENAME := 1
const _CARD_MENU_DELETE := 2
const _CARD_MENU_UNDO_DELETE := 3
const _CARD_MENU_PURGE := 4


func _on_dock_card_context_menu(group_id: String, kind: int) -> void:
	_card_menu_group_id = group_id
	if _card_menu == null:
		_card_menu = PopupMenu.new()
		_card_menu.id_pressed.connect(_on_card_menu_selected)
		add_child(_card_menu)
	_card_menu.clear()

	if kind == ChatGroupCardScript.Kind.GROUP:
		_card_menu.add_item("Rename group…", _CARD_MENU_RENAME)
		_card_menu.add_item("Delete group (keeps its chats)", _CARD_MENU_DELETE)
	elif kind == ChatGroupCardScript.Kind.DELETED:
		_card_menu.add_item("Empty Deleted — permanent", _CARD_MENU_PURGE)

	if can_undo_group_delete():
		if _card_menu.item_count > 0:
			_card_menu.add_separator()
		_card_menu.add_item("Undo group delete", _CARD_MENU_UNDO_DELETE)

	if _card_menu.item_count == 0:
		return
	_card_menu.popup(Rect2i(get_viewport().get_mouse_position(), Vector2i.ZERO))


func _on_card_menu_selected(id: int) -> void:
	match id:
		_CARD_MENU_RENAME:
			show_group_rename_dialog(_card_menu_group_id)
		_CARD_MENU_DELETE:
			var group_name := SingletonObject.chat_groups.get_name(_card_menu_group_id)
			var res := delete_group(_card_menu_group_id, ChatGroupRegistry.UNGROUPED)
			if bool(res.get("ok", false)):
				SingletonObject.create_toast_notification(
					"Group deleted: %s — its chats are now ungrouped (right-click to undo)" % group_name
				)
		_CARD_MENU_UNDO_DELETE:
			var undone := undo_group_delete()
			if bool(undone.get("ok", false)):
				SingletonObject.create_toast_notification("Group restored: %s" % str(undone.get("name", "")))
		_CARD_MENU_PURGE:
			var n := purge_deleted_chats(-1)
			if n > 0:
				SingletonObject.create_toast_notification("Purged %d deleted chat%s — permanently" % [n, "" if n == 1 else "s"])
	_refresh_group_dock()


## Reuse %EditTitleDialog for group renames. The dialog carries a "mode" meta so
## the shared confirm handler knows whether it is retitling a chat or a group.
func show_group_rename_dialog(group_id: String) -> void:
	%EditTitleDialog.set_meta("mode", "group")
	%EditTitleDialog.set_meta("group_id", group_id)
	%EditTitleDialog.title = "Rename Group"
	%LineEdit.text = SingletonObject.chat_groups.get_name(group_id)
	%LineEdit.select_all()
	%LineEdit.call_deferred("grab_focus")
	%EditTitleDialog.popup_centered()

#endregion Group dock


#region Chat-tab drag source

## Drag payload for a chat tab. Carries HistoryId, NEVER the tab index — indices
## shift as the filter hides and shows tabs, so an index would move a different
## chat than the one the user picked up.
func _get_chat_tab_drag_data(at_position: Vector2) -> Variant:
	var tab := get_tab_bar().get_tab_idx_at_point(at_position)
	if tab < 0 or tab >= SingletonObject.ChatList.size():
		return null
	var history: ServiceHistory = SingletonObject.ChatList[tab]
	if history == null:
		return null

	var preview := Label.new()
	preview.text = get_tab_title(tab)
	preview.add_theme_color_override("font_color", Color("#eaf6ff"))
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color("#1e2024")
	sb.set_corner_radius_all(4)
	sb.content_margin_left = 8
	sb.content_margin_right = 8
	sb.content_margin_top = 4
	sb.content_margin_bottom = 4
	var frame := PanelContainer.new()
	frame.add_theme_stylebox_override("panel", sb)
	frame.add_child(preview)
	set_drag_preview(frame)

	return {"kind": "chat_tab", "chat_id": str(history.HistoryId), "tab": tab}

#endregion Chat-tab drag source


#region Tab context menu

var _tab_context_menu: PopupMenu = null
## Menu item id -> group id for the current popup. Rebuilt on every open, since
## groups come and go.
var _tab_menu_targets: Dictionary = {}
var _tab_menu_chat_id: String = ""

const _TAB_MENU_NEW_GROUP := 9000
const _TAB_MENU_DELETE := 9001
const _TAB_MENU_RESTORE := 9002


func _on_tab_rmb_clicked(tab: int) -> void:
	if tab < 0 or tab >= SingletonObject.ChatList.size():
		return
	var history: ServiceHistory = SingletonObject.ChatList[tab]
	if history == null:
		return
	_tab_menu_chat_id = str(history.HistoryId)

	if _tab_context_menu == null:
		_tab_context_menu = PopupMenu.new()
		_tab_context_menu.id_pressed.connect(_on_tab_menu_selected)
		add_child(_tab_context_menu)

	_tab_context_menu.clear()
	_tab_menu_targets.clear()

	var current := _effective_group_id(history)
	var next_id := 0
	_tab_context_menu.add_radio_check_item("Ungrouped", next_id)
	_tab_context_menu.set_item_checked(_tab_context_menu.get_item_index(next_id), current == ChatGroupRegistry.UNGROUPED)
	_tab_menu_targets[next_id] = ChatGroupRegistry.UNGROUPED
	next_id += 1

	for g in SingletonObject.chat_groups.list_groups():
		var gid := str(g["id"])
		_tab_context_menu.add_radio_check_item(str(g["name"]), next_id)
		_tab_context_menu.set_item_checked(_tab_context_menu.get_item_index(next_id), current == gid)
		_tab_menu_targets[next_id] = gid
		next_id += 1

	_tab_context_menu.add_separator()
	_tab_context_menu.add_item("New group with this chat…", _TAB_MENU_NEW_GROUP)
	_tab_context_menu.add_separator()
	if history.Deleted:
		_tab_context_menu.add_item("Restore chat", _TAB_MENU_RESTORE)
	else:
		_tab_context_menu.add_item("Delete chat", _TAB_MENU_DELETE)

	_tab_context_menu.popup(Rect2i(get_viewport().get_mouse_position(), Vector2i.ZERO))


func _on_tab_menu_selected(id: int) -> void:
	var history := find_chat_by_id(_tab_menu_chat_id)
	if history == null:
		return
	match id:
		_TAB_MENU_NEW_GROUP:
			_on_dock_create_group_requested(_tab_menu_chat_id)
		_TAB_MENU_DELETE:
			delete_chat(history)
		_TAB_MENU_RESTORE:
			restore_chat(history)
		_:
			if _tab_menu_targets.has(id):
				set_chat_group(history, str(_tab_menu_targets[id]))
	_refresh_group_dock()

#endregion Tab context menu


#endregion Chat groups + tab filtering



## Stop owns the current text request plus this pane's capture and speech work.
func _update_stop_button() -> void:
	if not is_instance_valid(audio_stop_1):
		return
	var voice_active := _tts_busy or not _gateway_transcriptions.is_empty() or not _voice_utterance_queue.is_empty()
	var chat: Chat = SingletonObject.chat
	voice_active = voice_active or (chat != null and chat.is_left_view_speaking())
	if is_instance_valid(SingletonObject.AtT):
		voice_active = voice_active or SingletonObject.AtT.ptt_state != SingletonObject.AtT.PTTState.READY
	if current_tab >= 0 and current_tab < SingletonObject.ChatList.size():
		var h: ChatHistory = SingletonObject.ChatList[current_tab]
		audio_stop_1.disabled = not h.is_request_active and not voice_active
	else:
		audio_stop_1.disabled = not voice_active


func _update_compact_button() -> void:
	if not _compact_button:
		return
	var history: ChatHistory = current_chat()
	if history == null or history.provider == null:
		_compact_button.disabled = true
		return
	var context := GenerationOptions.context_for(history.provider)
	var values: Dictionary = context.get("values", {})
	var threshold: int = values.get("auto_compact_at", 0)
	var estimated = estimate_agent_context_size(history) if not history.HistoryItemList.is_empty() else 0
	_compact_button.disabled = not context.success or history.is_request_active or _compaction_boundary(history) <= (1 if not history.HistoryItemList.is_empty() and history.HistoryItemList[0].Role == ChatHistoryItem.ChatRole.SYSTEM else 0)
	if estimated > 0:
		_compact_button.tooltip_text = "Compact chat (~%d tokens, threshold: %d)" % [estimated, threshold]


func _on_btn_clear_pressed():
	%txtMainUserInput.text = ""


## Handle Agent Mode toggle from ChatHeader (per-chat)
func _on_chat_header_agent_mode_toggled(toggled_on: bool, history: ChatHistory) -> void:
	if toggled_on:
		# Initialize MCP manager if not already done
		var mcp = SingletonObject.get_mcp_manager()
		var tools = mcp.get_available_tools(history)
		print("[Agent Mode] Enabled for '%s' with %d tools available" % [history.HistoryName, tools.size()])
		if tools.is_empty():
			push_warning("Agent Mode enabled but no MCP tools are available. Connect to MCP servers first.")
		# Eagerly create agent-notes tab so it's visible immediately
		_get_agent_notes_tab(history)
	else:
		print("[Agent Mode] Disabled for '%s'" % history.HistoryName)


## Handle Agent Mode toggle (legacy - kept for compatibility)
func _on_agent_mode_toggled(_toggled_on: bool) -> void:
	# Legacy handler - agent mode is now per-chat via ChatHeader
	pass


## When user types in the chat box, estimate tokens count based on selected provider
## Uses debouncing to avoid expensive recalculation on every keystroke
func _on_txt_main_user_input_text_changed():
	if %txtMainUserInput.text == "":
		%EstimatedTokensLabel.text = "%s¢" % 0.00
		if _token_estimation_timer != null:
			_token_estimation_timer.stop()
		return
	# Restart debounce timer - actual estimation runs after 300ms of no typing
	if _token_estimation_timer != null:
		_token_estimation_timer.start()

func _on_txt_main_user_input_text_set():
	# Direct call for programmatic text setting (not continuous typing)
	update_token_estimation()

## Called when debounce timer expires - actually run the expensive token estimation
func _on_token_estimation_timer_timeout():
	update_token_estimation()

func _on_btn_microphone_pressed():
	var stop_button: BaseButton = %AudioStop1
	var err := start_chat_ptt(stop_button)
	if err != OK:
		push_warning("ChatPane PTT failed: %s" % error_string(err))


func start_chat_ptt(stop_button: BaseButton = null) -> int:
	var capture := SingletonObject.AtT
	if not capture.is_recording():
		var blocker := foreground_chat_blocker()
		if not blocker.is_empty():
			SingletonObject.create_toast_notification(blocker, ToastNotification.Type.WARNING)
			return ERR_UNAVAILABLE
	var req := AudioToTexts.PTTRequest.new()
	req.target = txt_main_user_input
	req.mic_button = get_mic_button()
	req.stop_button = stop_button
	req.voice_gateway = _voice_gateway
	req.delivery_error = _ptt_delivery_error.bind(current_chat())
	return capture.start_ptt(req)


func foreground_chat_blocker() -> String:
	var blocker := SingletonObject.project_open_blocker()
	if not blocker.is_empty():
		return blocker
	var left_pane := SingletonObject.chat
	var view := left_pane.get_left_view() if is_instance_valid(left_pane) else "chat"
	if view == "hidden":
		return "The left pane is hidden."
	if view == "autocoder":
		return "Autocoder is in front."
	if view.is_empty() or (view == "chat" and not is_visible_in_tree()) or current_chat() == null \
			or current_tab >= get_tab_count() or is_tab_hidden(current_tab):
		return "No chat is in front."
	return ""


func _ptt_delivery_error(origin: ChatHistory) -> String:
	var blocker := foreground_chat_blocker()
	if not blocker.is_empty():
		return blocker
	return "Your chat is no longer in front." if current_chat() != origin else ""


## After transcription completes, auto-send if configured in Voice Preferences.
func _on_voice_transcription_completed(text: String) -> void:
	SingletonObject.AtT.stop_ptt()

	if text.is_empty() or not SingletonObject.AtT.is_ptt_target(txt_main_user_input):
		return

	var cfg := SingletonObject.get_voice_config()
	if cfg.auto_send_transcription:
		_on_send_message_button_item_selected(0)


## Create a voice status label placed outside the collapsible area so it remains visible when collapsed.
func _create_voice_status_label(msg_node: Control) -> RichTextLabel:
	var label := RichTextLabel.new()
	label.bbcode_enabled = true
	label.selection_enabled = true
	label.fit_content = true
	label.scroll_active = false
	# Dark muted color readable against green model-message background
	label.add_theme_color_override("default_color", Color(0.2, 0.25, 0.2, 0.7))
	label.add_theme_font_size_override("normal_font_size", 12)
	# Place in the main VBox (parent of ResizeScrollContainer) so it stays visible when collapsed
	var scroll: ScrollContainer = msg_node.find_child("ResizeScrollContainer", true, false)
	if scroll and scroll.get_parent():
		var vbox: VBoxContainer = scroll.get_parent()
		vbox.add_child(label)
		vbox.move_child(label, scroll.get_index() + 1)
	else:
		msg_node.add_child(label)
	return label


## Speak the assistant's response via TTS based on Voice Preferences speak mode.
## Serialized: only one TTS at a time. New requests cancel the pending one.
var _speech_operation: SpeechOperation
var _gateway_transcriptions: Array[VoiceOperation] = []
var _gateway_stream_generations: Dictionary = {}
var _gateway_generation := 0
var _gateway_stopped := false
var _voice_tearing_down := false
@warning_ignore("unused_private_class_variable") # Read by voice lifecycle tests.
var _tts_busy: bool:
	get: return _speech_operation != null and not _speech_operation.done

## Stop the pane's current speech, including speech requested by a linked view.
func cancel_tts() -> void:
	var active := _speech_operation
	_speech_operation = null
	if active != null:
		active.cancel()
	var chat: Chat = SingletonObject.chat
	if is_instance_valid(chat):
		chat.cancel_left_view_speech()
	_update_stop_button()

func _enter_tree() -> void:
	_voice_tearing_down = false

func _exit_tree() -> void:
	_voice_tearing_down = true
	_cancel_gateway_transcriptions()
	cancel_tts()


## Dismiss a status label with a terminal message; auto-free after hold_seconds.
## Safe to call with null or freed labels. Fire-and-forget.
func _dismiss_status_label(label: RichTextLabel, final_text: String, hold_seconds: float = 2.0) -> void:
	if not is_instance_valid(label):
		return
	label.text = final_text
	if not is_inside_tree():
		label.queue_free()
		return
	var timer := get_tree().create_timer(hold_seconds)
	timer.timeout.connect(func():
		if is_instance_valid(label):
			label.queue_free()
	, CONNECT_ONE_SHOT)

## Ordinary sends and Retry share speech admission; provider identity is irrelevant.
func _speak_chat_reply(history: ChatHistory, reply: ChatHistoryItem, user_text: String,
		reply_node: Control, turn_token: int, origin: Dictionary, left_view_owned: bool) -> void:
	if history.CallerDriven or reply == null or reply.Message.is_empty():
		return
	if SingletonObject.is_cancelled(history.HistoryId) or (turn_token >= 0 and _turn_stopped(history, turn_token)):
		return
	_voice_speak_chat_response(reply.Message, user_text, reply_node, origin, history, left_view_owned)


func _voice_speak_chat_response(response_text: String, user_text: String, msg_node: Control,
		origin: Dictionary, history: ChatHistory, left_view_owned: bool) -> void:
	if _voice_tearing_down:
		return
	var chat: Chat = SingletonObject.chat
	if left_view_owned or (is_instance_valid(chat) and chat.uses_left_view_chat_panel(history)):
		_voice_on_response_complete()
		return
	_voice_speak_response(response_text, user_text, msg_node, origin)


func _voice_speak_response(response_text: String, user_text: String = "", msg_node: Control = null,
		origin: Dictionary = {}) -> void:
	if _voice_tearing_down:
		return
	if not preload("res://Scripts/Services/Voice/VoiceFeatureControl.gd").is_enabled():
		_voice_on_response_complete()
		return
	var cfg: VoiceConfig = SpeechDelivery.snapshot(SingletonObject.get_voice_config())
	if cfg.speak_mode == VoiceConfig.SpeakMode.OFF or cfg.tts_provider == VoiceConfig.TTSProvider.NONE:
		_voice_on_response_complete()
		return
	cancel_tts()
	var operation := SpeechOperation.new()
	_speech_operation = operation
	var delivery: SpeechDelivery = SingletonObject.speech_delivery
	var prepared: Dictionary = {"success": true, "log_id": ""}
	if delivery != null:
		prepared = delivery.prepare(operation, _tts_player, cfg, response_text, origin)
	elif SingletonObject.plugin_audio_devices != null:
		operation.bind_output(SingletonObject.plugin_audio_devices.speech_output(_tts_player, origin))
	_update_stop_button()
	var status_label: RichTextLabel = _create_voice_status_label(msg_node) if is_instance_valid(msg_node) else null
	var context := {"status": status_label, "summary": cfg.speak_mode == VoiceConfig.SpeakMode.SUMMARIZE, "text": response_text}
	operation.finished.connect(_finish_speech.bind(operation, context), CONNECT_ONE_SHOT)
	operation.playback_began.connect(_on_speech_playback_began.bind(operation, cfg, msg_node, context), CONNECT_ONE_SHOT)
	if not prepared.success or operation.done:
		_finish_speech(operation.completion_outcome if operation.done else prepared, operation, context)
		return
	var voice_client := SingletonObject.get_voice_client()
	if cfg.speak_mode == VoiceConfig.SpeakMode.SUMMARIZE:
		if cfg.summary_model.is_empty():
			operation.finish(VoiceServiceClient.failure("summary_unconfigured", "No summary model configured."))
			return
		if is_instance_valid(status_label):
			status_label.text = "Voice: Summarizing via %s..." % cfg.summary_model
		var summary := await voice_client.summarize_for_speech_result(user_text, response_text, cfg.summary_model, cfg.summary_timeout, operation)
		if operation.done:
			return
		if not summary.success:
			operation.finish(summary)
			return
		context.text = summary.text
		context["fallback"] = summary.get("fallback_reason", "")
		context["status_text"] = "Voice: Shortened response (%s): %s" % [context.fallback, context.text] if not context.fallback.is_empty() else "Voice: %s" % context.text
	if is_instance_valid(status_label):
		status_label.text = "Voice: Using shortened response (%s); synthesizing..." % context.fallback if not str(context.get("fallback", "")).is_empty() else "Voice: Synthesizing speech..."
	if delivery != null:
		var saved: Dictionary = delivery.save_spoken(str(prepared.log_id), str(context.text), str(context.get("fallback", "")))
		if not saved.success:
			operation.finish(saved)
			return
	var synthesized := await voice_client.synthesize_auto_playback_result(context.text, cfg, operation, _tts_player)
	if operation.done:
		return
	if not synthesized.success:
		operation.finish(synthesized)
		return

func _on_speech_playback_began(operation: SpeechOperation, cfg: VoiceConfig, msg_node: Control, context: Dictionary) -> void:
	if operation.done or _speech_operation != operation:
		return
	if is_instance_valid(_voice_gateway):
		_voice_gateway.notify_tts_started()
	_set_voice_indicator("Speaking", Color(0.2, 0.9, 0.2))
	if cfg.speak_mode == VoiceConfig.SpeakMode.SUMMARIZE and is_instance_valid(msg_node) and msg_node is MessageMarkdown and msg_node._expanded:
		msg_node._expanded = false
		msg_node.contract_message()
	var status_label: RichTextLabel = context.get("status")
	if is_instance_valid(status_label):
		status_label.text = context.status_text if context.summary else "Voice: Speaking..."

func _finish_speech(outcome: Dictionary, operation: SpeechOperation, context: Dictionary) -> void:
	if _speech_operation == operation:
		_speech_operation = null
	var status: RichTextLabel = context.status if is_instance_valid(context.status) else null
	if not outcome.success:
		_dismiss_status_label(status, "Voice: %s" % outcome.error_message, 2.0)
	elif is_instance_valid(status):
		if context.summary and not _voice_tearing_down:
			status.text = context.status_text
		else:
			status.queue_free()
	if is_instance_valid(_voice_gateway):
		_voice_gateway.notify_tts_finished()
	else:
		_set_voice_indicator("Voice Off")
	if _voice_tearing_down:
		_voice_llm_busy = false
	else:
		_voice_on_response_complete()
	_update_stop_button()


## Toggle always-listening mode via CheckButton
func _on_engagement_toggle_changed(enabled: bool) -> void:
	var cfg := SingletonObject.get_voice_config()
	if enabled:
		cfg.always_listening = true
		cfg.save()
		start_voice_gateway()
	else:
		cfg.always_listening = false
		cfg.save()
		stop_voice_gateway()


## Voice Support detector connection state.
func _bind_voice_feedback_sources(capture: AudioToTexts, gateway: Node) -> void:
	if is_instance_valid(capture) and not capture.feedback_changed.is_connected(_on_ptt_feedback_changed):
		capture.feedback_changed.connect(_on_ptt_feedback_changed)
	if is_instance_valid(gateway) and not gateway.is_connected("feedback_changed", _on_gateway_feedback_changed):
		gateway.connect("feedback_changed", _on_gateway_feedback_changed)


## PTT owns the visible indicator while held/transcribing. Background detector
## and playback feedback continues updating so cancellation restores current mode.
func _set_voice_indicator(text: String, color: Color = Color(0.5, 0.5, 0.5), from_ptt: bool = false) -> void:
	if not from_ptt:
		_voice_feedback_background_text = text
		_voice_feedback_background_color = color
		if _voice_feedback_manual_active:
			return
	if is_instance_valid(_engagement_state_label):
		_engagement_state_label.text = text
		_engagement_state_label.add_theme_color_override("font_color", color)


func is_recording_voice() -> bool:
	var capture: AudioToTexts = SingletonObject.AtT
	var gateway := _voice_gateway as VoiceGatewayClient
	return (capture != null and capture.is_recording()) or (gateway != null and gateway.is_recording())


## Keep the detector's own playback suppression in sync with the linked view.
func notify_left_view_playback(playing: bool) -> void:
	if is_instance_valid(_voice_gateway):
		if playing:
			_voice_gateway.call("notify_tts_started")
		else:
			_voice_gateway.call("notify_tts_finished", true)


func _on_gateway_wake_word(confidence: float) -> void:
	print("[ChatPane] Wake word detected (%.3f)" % confidence)
	_interrupt_left_view_speech()


func _interrupt_left_view_speech() -> void:
	var chat: Chat = SingletonObject.chat
	if is_instance_valid(chat) and chat.is_left_view_speaking():
		cancel_tts()


func _on_gateway_feedback_changed(state: VoiceGatewayClient.FeedbackState) -> void:
	match state:
		VoiceGatewayClient.FeedbackState.OFF:
			_set_voice_indicator("Voice Off")
		VoiceGatewayClient.FeedbackState.CONNECTING:
			_set_voice_indicator("Connecting...", Color(0.9, 0.7, 0.2))
		VoiceGatewayClient.FeedbackState.OFFLINE:
			_set_voice_indicator("Voice Offline", Color(0.9, 0.3, 0.3))
		VoiceGatewayClient.FeedbackState.STANDBY:
			_set_voice_indicator("STANDBY")
		VoiceGatewayClient.FeedbackState.LISTENING:
			_set_voice_indicator("Listening", Color(0.2, 0.9, 0.2))
		VoiceGatewayClient.FeedbackState.WAKE_WORD_HEARD:
			_set_voice_indicator("Wake word heard", Color(0.2, 0.9, 0.2))
		VoiceGatewayClient.FeedbackState.RECORDING:
			_interrupt_left_view_speech()
			_set_voice_indicator("Recording", Color(0.2, 0.9, 0.2))
		VoiceGatewayClient.FeedbackState.TRANSCRIBING:
			_set_voice_indicator("Transcribing", Color(0.2, 0.9, 0.2))
		VoiceGatewayClient.FeedbackState.SPEAKING:
			_set_voice_indicator("Speaking", Color(0.2, 0.9, 0.2))


func _voice_composer_name(target: Control) -> String:
	if target == %txtMainUserInput:
		return "Chat composer"
	var ancestor: Node = target
	while is_instance_valid(ancestor):
		if ancestor is Editor:
			var editor: Editor = ancestor
			if not editor.tab_title.is_empty():
				return "%s composer" % editor.tab_title
		if ancestor is Window:
			var window: Window = ancestor
			if not window.title.is_empty():
				return "%s composer" % window.title
		ancestor = ancestor.get_parent()
	return "focused composer"


func _on_ptt_feedback_changed(state: AudioToTexts.FeedbackState, target: Control, message: String) -> void:
	_voice_feedback_manual_active = state in [AudioToTexts.FeedbackState.HELD, AudioToTexts.FeedbackState.TRANSCRIBING]
	match state:
		AudioToTexts.FeedbackState.IDLE:
			_set_voice_indicator(_voice_feedback_background_text, _voice_feedback_background_color, true)
		AudioToTexts.FeedbackState.HELD:
			_set_voice_indicator("PTT held", Color(0.2, 0.9, 0.2), true)
		AudioToTexts.FeedbackState.TRANSCRIBING:
			_set_voice_indicator("PTT transcribing", Color(0.2, 0.9, 0.2), true)
		AudioToTexts.FeedbackState.DELIVERED:
			_set_voice_indicator("PTT delivered to %s" % _voice_composer_name(target), Color(0.2, 0.9, 0.2), true)
		AudioToTexts.FeedbackState.ERROR:
			_set_voice_indicator("PTT error: %s" % message if not message.is_empty() else "PTT error", Color(0.9, 0.3, 0.3), true)


func _on_gateway_connected() -> void:
	_set_voice_indicator("STANDBY")


func _on_gateway_disconnected() -> void:
	_set_voice_indicator("Voice Offline", Color(0.9, 0.3, 0.3))


## Voice Support detector startup failed.
func _on_gateway_start_failed(reason: String) -> void:
	push_warning("[ChatPane] Voice Support failed: %s" % reason)
	_set_voice_indicator("Failed", Color(0.9, 0.3, 0.3))
	SingletonObject.create_toast_notification(
		"Voice Support failed: %s" % reason, ToastNotification.Type.ERROR)
	_engagement_toggle.set_pressed_no_signal(false)
	var cfg := SingletonObject.get_voice_config()
	cfg.always_listening = false
	cfg.save()
	stop_voice_gateway()


## Voice Support engagement state changed.
func _on_engagement_changed(state: String) -> void:
	_set_voice_indicator("Listening" if state == "ENGAGED" else "STANDBY", Color(0.2, 0.9, 0.2) if state == "ENGAGED" else Color(0.5, 0.5, 0.5))


## Voice Support produced VAD-endpointed audio for STT.
func _on_gateway_transcription_ready(audio_wav: PackedByteArray) -> void:
	if audio_wav.is_empty() or _voice_tearing_down or _gateway_stopped:
		return

	var cfg := SingletonObject.get_voice_config()
	var client := SingletonObject.get_voice_client()
	var generation := _gateway_generation
	var operation := VoiceOperation.new()
	_gateway_transcriptions.append(operation)

	# Send to STT
	var outcome := await client.transcribe_auto_result(audio_wav, cfg, operation)
	_gateway_transcriptions.erase(operation)
	_handle_gateway_transcription_outcome(operation, outcome, generation)


func _on_gateway_transcription_stream_started(operation: VoiceOperation) -> void:
	if operation == null or _voice_tearing_down or _gateway_stopped:
		if operation != null:
			operation.cancel()
		return
	_gateway_transcriptions.append(operation)
	_gateway_stream_generations[operation] = _gateway_generation
	_update_stop_button()


func _on_gateway_transcription_stream_finished(operation: VoiceOperation, outcome: Dictionary) -> void:
	_gateway_transcriptions.erase(operation)
	var generation: int = int(_gateway_stream_generations.get(operation, -1))
	_gateway_stream_generations.erase(operation)
	_update_stop_button()
	_handle_gateway_transcription_outcome(operation, outcome, generation)


func _handle_gateway_transcription_outcome(_operation: VoiceOperation, outcome: Dictionary, generation: int) -> void:
	if generation != _gateway_generation or _voice_tearing_down:
		return
	# Completion can produce no text. Refresh the source mode before mapping
	# an error or delivery, so an empty/cancelled result cannot strand activity.
	if is_instance_valid(_voice_gateway):
		_voice_gateway.call("refresh_feedback")
	if not outcome.success:
		if outcome.get("error_code") in ["not_speech", "cancelled"]:
			return
		_set_voice_indicator("Voice: %s" % outcome.error_message, Color(0.9, 0.3, 0.3))
		push_warning("Voice transcription failed: %s" % outcome.error_message)
		return
	var text: String = outcome.text
	if text.is_empty():
		return

	# T6: Check for dismiss phrase
	if _voice_gateway and _voice_gateway.check_dismiss_phrase(text):
		return  # "stop listening" — don't send to chat

	print("[ChatPane] Voice transcription: '%s' (llm_busy=%s)" % [text, _voice_llm_busy])

	# Queue utterance — only send when LLM is idle (one utterance → one response)
	if _voice_llm_busy:
		_voice_utterance_queue.append(text)
		_set_voice_indicator("Transcript queued for Chat composer", Color(0.2, 0.9, 0.2))
		print("[ChatPane] Queued utterance (%d in queue)" % _voice_utterance_queue.size())
		return

	_voice_send_utterance(text)


func _voice_send_utterance(text: String) -> void:
	_voice_llm_busy = true
	%txtMainUserInput.text = text
	_set_voice_indicator("Transcript delivered to Chat composer", Color(0.2, 0.9, 0.2))
	_on_send_message_button_item_selected(0)


func _voice_on_response_complete() -> void:
	"""Call after LLM response + TTS playback complete to process next queued utterance."""
	_voice_llm_busy = false
	if _voice_utterance_queue.size() > 0:
		var next_text: String = _voice_utterance_queue.pop_front()
		print("[ChatPane] Dequeuing utterance: '%s'" % next_text)
		_voice_send_utterance(next_text)


## Start local Voice Support when always-listening is enabled.
func start_voice_gateway() -> void:
	_gateway_stopped = false
	if _voice_gateway:
		_set_voice_indicator("Connecting...", Color(0.9, 0.7, 0.2))
		_voice_gateway.start()
		print("[ChatPane] Voice Support started")


func _auto_start_voice() -> void:
	start_voice_gateway()


## Stop local Voice Support.
func stop_voice_gateway() -> void:
	_cancel_gateway_transcriptions()
	if _voice_gateway:
		_voice_gateway.stop()
		_set_voice_indicator("Voice Off")
		print("[ChatPane] Voice Support stopped")


## Disable Voice Support-owned work without disturbing chat or OpenAI STT.
func deactivate_turnrock_voice() -> void:
	_voice_utterance_queue.clear()
	if is_instance_valid(_voice_gateway):
		_voice_gateway.cancel_active_transcription()
		_voice_gateway.stop()
	var operations: Array[VoiceOperation] = _gateway_transcriptions.duplicate()
	for operation: VoiceOperation in operations:
		if operation.voice_owner == "turnrock":
			_gateway_transcriptions.erase(operation)
			_gateway_stream_generations.erase(operation)
			operation.cancel()
	cancel_tts()
	if is_instance_valid(_engagement_toggle):
		_engagement_toggle.set_pressed_no_signal(false)
	_set_voice_indicator("Voice Off")


func update_voice_detector_configuration() -> void:
	if is_instance_valid(_voice_gateway):
		_voice_gateway.update_detector_configuration()


func _cancel_gateway_transcriptions() -> void:
	_gateway_stopped = true
	_gateway_generation += 1
	_voice_utterance_queue.clear()
	var operations := _gateway_transcriptions.duplicate()
	_gateway_transcriptions.clear()
	_gateway_stream_generations.clear()
	for operation in operations:
		operation.cancel()


func _on_child_order_changed():
	if _initializing_pane or SingletonObject.project_opening: return

	# Update ChatList in the SingletonObject
	# Each tab is now a VBoxContainer wrapper containing [ChatHeader, ScrollContainer]
	SingletonObject.ChatList = []
	for child in get_children():
		if child is VBoxContainer:
			# New structure: VBoxContainer wrapper > ChatHeader + ScrollContainer
			for sub_child in child.get_children():
				if sub_child is ScrollContainer:
					var vbox_chat = sub_child.get_child(0)
					if vbox_chat is VBoxChat:
						SingletonObject.ChatList.append(vbox_chat.chat_history)
					break
		elif child is ScrollContainer:
			# Legacy structure for backwards compatibility
			var vbox_chat = child.get_child(0)
			if vbox_chat is VBoxChat:
				SingletonObject.ChatList.append(vbox_chat.chat_history)


func _on_system_button_pressed() -> void:
	%SystemPrompt.popup()



func _on_provider_option_button_provider_selected(provider_: BaseProvider):
	var history := current_chat()
	if history != null and provider_ is HumanProvider and not history.allows_human_provider():
		if provider_ != history.provider and not provider_.is_inside_tree():
			provider_.free()
		sync_provider_picker_to_chat(history.HistoryId)
		return
	update_token_estimation(provider_)

	if provider_ is CoreProvider:
		var core_provider := provider_ as CoreProvider

		# Check if this is an OpenAI-compatible chat service (like model-chat)
		# These should use the normal text input, not dynamic UI
		if core_provider._is_openai_compatible_service():
			txt_main_user_input.visible = true
			dynamic_ui_container.visible = false
		else:
			# HCP services use dynamic UI based on input_parameters
			var o_params: = core_provider.action.input_parameters

			var controls: = Core.dynamic_ui_generator.process_parameters(o_params)

			for ch in dynamic_ui_container.get_children():
				ch.queue_free()

			for ctrl in controls:
				dynamic_ui_container.add_child(ctrl)

			txt_main_user_input.visible = false
			dynamic_ui_container.visible = true

			_chat_button.enabled = false
			_chat_button.hide_overhang_button()
	else:
		txt_main_user_input.visible = true
		dynamic_ui_container.visible = false
		_chat_button.enabled = true

	if history == null:
		_remember_model_selection(_provider_option_button, SingletonObject.save_to_config_file)
		_refresh_open_settings()
		return

	# Passthrough chats are contractually bound to their terminal provider —
	# the chooser is locked in the UI, and this guard backstops every other
	# selection route (keyboard, programmatic select, late signals).
	var bound_key := ""
	if history.provider is PluginProvider:
		var plugin_provider: PluginProvider = history.provider
		bound_key = plugin_provider.entry_key
	if history.PassthroughMode and not (provider_ is PluginProvider and provider_.entry_key == bound_key):
		sync_provider_picker_to_chat(history.HistoryId)
		return

	_remember_model_selection(_provider_option_button, SingletonObject.save_to_config_file)
	history.provider = provider_
	if not provider_.is_inside_tree():
		history.VBox.add_child(provider_)

	# If provider requires a default system prompt and none is set, add it
	# This makes it visible in the chat settings so the user can see/edit it
	if provider_.requires_default_system_prompt and not history.HasUsedSystemPrompt:
		add_new_system_prompt_item(provider_.default_system_prompt)
		print("[Chat] Added default system prompt for %s" % provider_.model_name)

	history.VBox.add_program_message("Changed provider to %s %s" % [provider_.provider_name, provider_.display_name])


func _remember_model_selection(picker: ProviderOptionButton, save_setting: Callable) -> void:
	save_setting.call("Providers", "DefaultProviderId", picker.get_selected_id())
	save_setting.call("Providers", "DefaultProviderName", picker.get_item_text(picker.selected))


# when tab changes, set the provider picker to the provider that chat tab is using
func _on_tab_changed(tab: int):
	sync_provider_picker_to_chat(tab)
	_schedule_active_chat_check()

	# Passthrough chats lock the chooser onto their bound entry; switching to a
	# normal chat unlocks it (chat-passthrough W2).
	_update_passthrough_chooser_lock(tab)

	_update_compact_button()
	_update_stop_button()


## Sync the visible model picker to a chat tab without changing that chat's provider.
## Used by tab changes and MCP-driven provider mutations.
func sync_provider_picker_to_chat(tab_or_chat_id: Variant = -1) -> void:
	var tab: int = current_tab
	if tab_or_chat_id is int:
		tab = int(tab_or_chat_id)
	elif tab_or_chat_id is String and not str(tab_or_chat_id).is_empty():
		tab = -1
		for i in range(SingletonObject.ChatList.size()):
			if SingletonObject.ChatList[i].HistoryId == str(tab_or_chat_id):
				tab = i
				break

	if tab < 0 or tab >= SingletonObject.ChatList.size():
		if current_chat() == null:
			_provider_option_button.allows_human_provider = true
		_refresh_open_settings()
		return

	# The picker describes the currently visible chat. If an MCP call changes a
	# background chat, the picker will update when that tab becomes active.
	if tab != current_tab:
		return

	var history: ChatHistory = SingletonObject.ChatList[tab]
	_provider_option_button.allows_human_provider = history.allows_human_provider()
	var active_provider: BaseProvider = history.provider
	if not is_instance_valid(active_provider):
		return

	_provider_option_button.clear_plugin_display_items()
	_provider_option_button.clear_unavailable_model_item()
	var item_index := -1 if not ModelResolver.unavailable_message(active_provider).is_empty() else _provider_option_button.get_item_index_for_provider(active_provider)
	if item_index >= 0:
		_provider_option_button.select(item_index)
	else:
		item_index = _add_temporary_provider_picker_item(active_provider)
		if item_index >= 0:
			_provider_option_button.select(item_index)

	SingletonObject.last_tab_index = tab
	update_token_estimation(active_provider)
	_refresh_open_settings()


func _refresh_open_settings() -> void:
	if _switching_tab_for_sequential_promotion:
		return
	var settings: AISettingsWindow = %AISettings
	if settings.visible:
		if SingletonObject.ChatList.is_empty() or current_tab >= 0 and current_tab < SingletonObject.ChatList.size():
			settings.load_current_chat_settings()
		else:
			settings.hide()


func _add_temporary_provider_picker_item(active_provider: BaseProvider) -> int:
	var spec := ModelResolver.spec_for(active_provider)
	if spec.get("kind") in ["builtin", "dynamic"] and not ModelResolver.unavailable_message(active_provider).is_empty():
		_provider_option_button.show_unavailable_model(MCPToolUtils.coerce_int(spec["model_id"], -1))
		return _provider_option_button.selected
	if active_provider is PluginProvider:
		_provider_option_button._show_plugin_selection(active_provider.entry_key, active_provider.display_name)
		return _provider_option_button.selected
	if active_provider is CoreProvider and not CoreModelCatalog.resolve(active_provider.get_model_spec()).success:
		_provider_option_button._show_unavailable_core(active_provider.get_model_spec(), active_provider.display_name)
		return _provider_option_button.selected
	var item_id: int = 100000
	while _provider_option_button.get_item_index(item_id) != -1:
		item_id += 1

	_provider_option_button.add_item(active_provider.display_name, item_id)
	var item_index: int = _provider_option_button.get_item_count() - 1

	if active_provider is CoreProvider:
		var core_provider := active_provider as CoreProvider
		_provider_option_button.set_item_metadata(item_index, core_provider.get_model_spec())
		var availability := CoreModelCatalog.resolve(core_provider.get_model_spec())
		if not availability.success:
			_provider_option_button.set_item_disabled(item_index, true)
			_provider_option_button.set_item_tooltip(item_index, availability.error_message)
		return item_index

	var enum_id: int = _resolve_provider_enum_id(active_provider)
	if enum_id >= 0:
		_provider_option_button.set_item_id(item_index, enum_id)
		return item_index

	_provider_option_button.remove_item(item_index)
	return -1


## Preserve exact saved identity, including retired dynamic model entries.
func _resolve_provider_enum_id(provider: BaseProvider) -> int:
	var model_id: int = ModelResolver.spec_for(provider).get("model_id", -1)
	return model_id


## if enter is pressed, accept the event and trigger chat
func _on_txt_main_user_input_gui_input(event: InputEvent):
	if event.is_action_pressed("control_enter"):
		_on_chat_pressed()
		accept_event()


#region Add New HistoryItem

func add_new_system_prompt_item(message: String):
	if not ensure_chat_open():
		return
	
	var new_chat_history_item: ChatHistoryItem = ChatHistoryItem.new()# we create the chat item
	new_chat_history_item.Message = message
	new_chat_history_item.Role = ChatHistoryItem.ChatRole.SYSTEM
	
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	
	# we check if there is already a System prompt item in the history and remove it if so
	if history.HistoryItemList.size() > 0:
		if history.HasUsedSystemPrompt: #history.HistoryItemList[0].Role == ChatHistoryItem.ChatRole.SYSTEM:
			history.HistoryItemList.pop_front()
	
	# we add the system prompt to the first place in the chat
	history.HasUsedSystemPrompt = true #we save the state so we can replace the chat item
	history.HistoryItemList.insert(0,new_chat_history_item)


func get_first_chat_item() -> ChatHistoryItem:
	var history: ChatHistory = SingletonObject.ChatList[current_tab]
	return history.HistoryItemList.front()

#endregion Add New HistoryItem

func _on_audio_stop_1_pressed() -> void:
	# Clear queued/in-flight voice work before cancel_tts: speech completion is
	# synchronous and otherwise advances the hands-free utterance queue.
	_voice_utterance_queue.clear()
	_gateway_generation += 1
	if is_instance_valid(_voice_gateway):
		_voice_gateway.cancel_active_transcription()
	var voice_operations := _gateway_transcriptions.duplicate()
	_gateway_transcriptions.clear()
	_gateway_stream_generations.clear()
	for operation: VoiceOperation in voice_operations:
		operation.cancel()
	cancel_tts()
	_voice_llm_busy = false
	if is_instance_valid(SingletonObject.AtT):
		SingletonObject.AtT._StopConverting()
	if current_tab >= 0 and current_tab < SingletonObject.ChatList.size():
		var history: ChatHistory = SingletonObject.ChatList[current_tab]
		if not history.is_request_active:
			_update_stop_button()
			return

		_clear_outgoing_queue(history)
		# Passthrough providers can interrupt their terminal operation while the
		# same request keeps listening for its partial answer and completion.
		if _try_interrupt_plugin_turn(history):
			_update_stop_button()
			return

		# Track this history as cancelled so agentic loops can check
		SingletonObject.cancelled_history_ids.append(history.HistoryId)

		var report := _turn_report(history, history.request_turn_token)
		if report != null:
			# The provider may settle synchronously and consume the report during Stop.
			var pending_item := report.pending_core_item
			if report.submitted_user != null and (report.left_view_owned or pending_item != null):
				report.submitted_user.RequestCancelled = true
			if pending_item != null:
				pending_item.RequestCancelled = true

		# Emit signal with current tab's identity - only matching providers will cancel
		SingletonObject.stop_all_requests.emit(history.HistoryId)

		# Clean up loading messages only in current tab
		for child in history.VBox.get_children():
			if child is MessageMarkdown:
				# Clear loading animation (used during initial response)
				if child.loading:
					child.loading = false
					history.VBox.remove_child(child)
					child.queue_free()
				# Clear loading_append animation (used during agent mode)
				elif child.loading_append:
					child.loading_append = false

		# Finish agent mode if active
		_finish_agent_mode()

		# Notify trigger/batch system that this agent chat was stopped
		# (the zombie coroutine in execute_regular_chat will never reach
		# the agent_chat_finished emit at line 1036, so we emit it here)
		if history.IsAgentChat and not history.AgentDefinitionId.is_empty():
			SingletonObject.agent_chat_finished.emit(history.HistoryId, history.AgentDefinitionId)

		_cancel_chat_turn(history)

		# Cascade stop to all workers spawned by this chat
		var registry = SingletonObject.worker_registry
		if registry:
			var workers = registry.get_workers_for_parent(history.HistoryId)
			for worker in workers:
				if not registry.is_terminal_status(worker.status):
					SingletonObject.cancelled_history_ids.append(worker.worker_chat_id)
					var worker_chat_id: String = worker.worker_chat_id
					var worker_chat: ServiceHistory = find_chat_by_id(worker_chat_id)
					if worker_chat != null:
						_note_turn_outcome(worker_chat, worker_chat.request_turn_token, ChatEventPayloads.OUTCOME_CANCELLED)
						_clear_outgoing_queue(worker_chat)
					SingletonObject.stop_all_requests.emit(worker.worker_chat_id)
					registry.update_worker_status(worker.worker_id, "cancelled", "Parent supervisor stopped")
					print("[ChatPane] Cascade stop: cancelled worker '%s'" % worker.worker_name)

		_update_stop_button()
	else:
		_update_stop_button()


func _try_interrupt_plugin_turn(history: ChatHistory) -> bool:
	if history.provider == null \
			or not history.provider.has_method("supports_in_place_interrupt") \
			or not history.provider.supports_in_place_interrupt():
		return false
	if not history.provider.interrupt_active_request():
		return false
	_note_turn_outcome(history, history.request_turn_token, ChatEventPayloads.OUTCOME_CANCELLED)
	return true


func clone_chat(tab_idx: int) -> void:
	if not SingletonObject.project_open_blocker(true).is_empty():
		return
	var chat_to_clone: ChatHistory = SingletonObject.ChatList[tab_idx]

	var selection := ModelResolver.copy_selection(chat_to_clone.provider)
	if not selection.success:
		SingletonObject.create_toast_notification(selection.error_message, ToastNotification.Type.WARNING)
		return
	var new_provider: BaseProvider = selection.provider
	var new_chat_history: ChatHistory = ChatHistory.new(new_provider)
	new_chat_history.HistoryName = chat_to_clone.HistoryName + " clone"
	new_chat_history.Temperature = chat_to_clone.Temperature
	new_chat_history.GenerationOverrides = chat_to_clone.GenerationOverrides.duplicate(true)
	new_chat_history.TopP = chat_to_clone.TopP
	new_chat_history.PresencePenalty = chat_to_clone.PresencePenalty
	new_chat_history.FrequencyPenalty = chat_to_clone.FrequencyPenalty
	new_chat_history.SystemPromptEnabled = chat_to_clone.SystemPromptEnabled
	new_chat_history.AgenticSystemPromptEnabled = chat_to_clone.AgenticSystemPromptEnabled
	new_chat_history.AgentModeEnabled = chat_to_clone.AgentModeEnabled
	new_chat_history.AgenticSystemPrompt = chat_to_clone.AgenticSystemPrompt
	new_chat_history.DisabledTools = chat_to_clone.DisabledTools.duplicate()
	new_chat_history.StaticToolMode = chat_to_clone.StaticToolMode
	new_chat_history.ConfiguredTools = chat_to_clone.ConfiguredTools.duplicate()
	new_chat_history.ConfiguredSkills = chat_to_clone.ConfiguredSkills.duplicate()
	# A clone belongs beside its original, not in whatever group happens to be
	# selected — so set membership explicitly rather than letting render_history
	# apply the active-view default.
	new_chat_history.ChatGroupId = chat_to_clone.ChatGroupId

	# Deep clone history items
	for item in chat_to_clone.HistoryItemList:
		var serialized = item.Serialize().duplicate(true)
		var cloned_item = ChatHistoryItem.Deserialize(serialized)
		if cloned_item.RecordedCostUsd >= 0.0:
			cloned_item.RecordedCostUsd = 0.0
		new_chat_history.HistoryItemList.append(cloned_item)

	SingletonObject.ChatList.append(new_chat_history)
	render_history(new_chat_history)


func _on_clone_chat_button_pressed() -> void:
	if %tcChats.current_tab < 0:
		return
	clone_chat(%tcChats.current_tab)


## Returns the currently-selected chat model descriptor.
## Used by plugin panels (e.g. scansort) that want their LLM calls to
## inherit chat's model selection without forcing the user to configure
## a separate model per plugin.
##
## Returns: {model_name: String, provider: String} or {} if no selection.
## - model_name: the string passed to host.providers.chat (e.g. "claude-opus-4-7", "default")
## - provider: lowercase provider hint for disambiguation (e.g. "anthropic", "openrouter")
func get_active_model_descriptor() -> Dictionary:
	if _provider_option_button == null:
		return {}
	var selected_id: int = _provider_option_button.get_selected_id()
	if selected_id < 0:
		return {}
	var provider_obj = _provider_option_button.get_selected_provider()
	if not is_instance_valid(provider_obj):
		return {}
	var model_name: String = str(provider_obj.model_name) if "model_name" in provider_obj else ""
	if model_name.is_empty():
		return {}
	var provider_name: String = str(provider_obj.provider_name).to_lower() if "provider_name" in provider_obj else ""
	return {"model_name": model_name, "provider": provider_name}


## Returns the full provider spec for the currently-selected model in chat's
## ProviderOptionButton — the same shape as get_item_provider_spec() returns
## ({kind, ...}). Empty Dictionary if no chat is initialized, no selection,
## or the selected item is a sentinel/separator with no backing spec.
##
## Plugins that want to inherit the chat model's exact routing target should
## use this; get_active_model_descriptor() returns only the model name, which
## isn't enough to address Core-action / model-chat models.
func get_active_model_spec() -> Dictionary:
	if _provider_option_button == null:
		return {}
	var idx: int = _provider_option_button.get_selected()
	if idx < 0:
		return {}
	return _provider_option_button.get_item_provider_spec(idx)


## Returns the full list of provider/model items currently shown in chat's
## ProviderOptionButton, suitable for plugin panels that want to mirror the
## chat dropdown.
##
## Returns: Array of Dictionaries, one per dropdown item:
##   { id: int, display_name: String, spec: Dictionary, selected: bool }
## where `spec` is the same shape as ProviderOptionButton.get_item_provider_spec()
## ({kind, ...}), and `selected` is true on the currently-selected item.
## Returns [] if no chat is initialized or button has no items.
func get_available_models() -> Array:
	if _provider_option_button == null:
		return []
	var count: int = _provider_option_button.get_item_count()
	if count <= 0:
		return []
	var result: Array = []
	var selected_index: int = _provider_option_button.get_selected()
	for i in range(count):
		var spec: Dictionary = _provider_option_button.get_item_provider_spec(i)
		# Skip sentinel/separator rows that have no backing provider spec.
		if spec.is_empty():
			continue
		result.append({
			"id": _provider_option_button.get_item_id(i),
			"display_name": _provider_option_button.get_item_text(i),
			"spec": spec,
			"selected": (i == selected_index),
		})
	return result


func _refresh_speech_count(delivery: SpeechDelivery, label: Label) -> void:
	if not is_instance_valid(label):
		return
	var state: Dictionary = delivery.state()
	var unheard: int = state.unheard
	label.text = "%d speech missed" % unheard
	label.visible = unheard > 0 or not state.errors.is_empty() or not state.success
	var errors: PackedStringArray = state.errors
	label.tooltip_text = "; ".join(errors) if not errors.is_empty() else "Open the missed list on the remote."

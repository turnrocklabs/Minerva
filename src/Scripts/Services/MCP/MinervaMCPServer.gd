class_name MinervaMCPServer
extends RefCounted
## Internal MCP server — thin dispatch core.
## Domain logic lives in MCP/Modules/MCP*Tools.gd files.
## This file handles: module lifecycle, tool registration, dispatch routing,
## duplicate call detection, tool search, and plugin routing.

const MCPToolDefinitionScript := preload("res://Scripts/Services/MCP/MCPToolDefinition.gd")
const _MCPAnnotationReplyToolsScript := preload("res://Scripts/Services/MCP/Modules/MCPAnnotationReplyTools.gd")
const _MCPSessionToolsScript := preload("res://Scripts/Services/MCP/Modules/MCPSessionTools.gd")
const _MCPAgentSessionToolsScript := preload("res://Scripts/Services/MCP/Modules/MCPAgentSessionTools.gd")
## Host-owned legacy names; populated when canonical providers replace core tools.
const LEGACY_TOOL_ALIASES: Dictionary[String, String] = {}
## Operation aliases are invocation-only names; they never enter the catalog.
const OP_ALIASES: Dictionary[String, Dictionary] = {
	"minerva_docker_status": {"canonical": "minerva_container", "inject": {"op": "docker_status"}},
	"minerva_container_list": {"canonical": "minerva_container", "inject": {"op": "list"}},
	"minerva_container_status": {"canonical": "minerva_container", "inject": {"op": "status"}},
	"minerva_container_build": {"canonical": "minerva_container", "inject": {"op": "build"}},
	"minerva_container_start": {"canonical": "minerva_container", "inject": {"op": "start"}},
	"minerva_container_stop": {"canonical": "minerva_container", "inject": {"op": "stop"}},
	"minerva_container_remove": {"canonical": "minerva_container", "inject": {"op": "remove"}},
	"minerva_container_add": {"canonical": "minerva_container", "inject": {"op": "add"}},
}


var _tool_aliases: Dictionary[String, String] = {}

## Non-owning parent link; MCPManager owns this server.
var _mcp_manager_ref: WeakRef = null
var mcp_manager:
	get:
		return _mcp_manager_ref.get_ref() if _mcp_manager_ref != null else null
	set(value):
		_mcp_manager_ref = weakref(value) if value != null else null

## Whether the minerva server is connected (enabled)
var server_enabled: bool = false
var plugin_admission: Callable = Callable()
var plugin_tool_registry: PluginToolRegistry = null

## Server name for tool registration
const SERVER_NAME: String = "minerva"

## Session-wide tracking of iterative generation attempts (prevents bypass via new editors)
var _session_iterative_attempts: int = 0
var _session_attempts_reset_time: int = 0
var session_iterative_epoch: int = 0

## Automatic tool management
var tool_search_index: ToolSearchIndex = ToolSearchIndex.new()
## Fallback for internal callers without a chat; HTTP never activates tools.
var tool_budget_manager: ToolBudgetManager = ToolBudgetManager.new()
var _tool_budget_defaults: Dictionary[String, int] = {
	"budget": ToolBudgetManager.DEFAULT_BUDGET,
	"idle_turns": ToolBudgetManager.DEFAULT_MAX_IDLE_TURNS,
}
var _tool_budget_seeds: Array[String] = []
var auto_tool_management: bool = true  # toggled via preferences

## Policy engine — evaluates tool calls against Docket-sourced rules
var policy_engine: PolicyEngine

const ExecutionContext = preload("res://Scripts/Services/MCP/MCPExecutionContext.gd")

## Domain modules
var _modules: Array = []
var _agent_module: MCPAgentTools  # cached for signal wiring

const TOOL_MEMORY_HYDRATION_TOOLS := {
	"minerva_tool_memory_search": true,
	"minerva_list_agent_notes": true,
	"minerva_get_agent_note": true,
	"minerva_read_agent_note": true,
}


func _init(manager = null, aliases: Dictionary[String, String] = LEGACY_TOOL_ALIASES) -> void:
	_tool_aliases.assign(aliases)
	mcp_manager = manager
	# Load auto tool management setting
	if SingletonObject and SingletonObject.config_file:
		auto_tool_management = SingletonObject.config_file.get_value("Tools", "auto_tool_management", true)
		var budget: int = SingletonObject.config_file.get_value("Tools", "tool_token_budget", ToolBudgetManager.DEFAULT_BUDGET)
		set_tool_budget(budget)
		var idle_turns: int = SingletonObject.config_file.get_value("Tools", "tool_max_idle_turns", ToolBudgetManager.DEFAULT_MAX_IDLE_TURNS)
		set_tool_idle_turns(idle_turns)

	if mcp_manager:
		_init_modules()
		_register_tool_search()
		print("[MinervaMCPServer] Registered %d tools (%d indexed for search)" % [get_tool_count(), tool_search_index.get_tool_count()])

		seed_tool_budget("minerva_tool_search")
		tool_budget_manager = _new_tool_budget()


## Registration records names; every new chat gets its own seed schemas.
func seed_tool_budget(tool_name: String) -> void:
	if tool_name not in _tool_budget_seeds:
		_tool_budget_seeds.append(tool_name)


func _new_tool_budget() -> ToolBudgetManager:
	var budget: ToolBudgetManager = ToolBudgetManager.new(_tool_budget_defaults["budget"])
	budget.set_max_idle_turns(_tool_budget_defaults["idle_turns"])
	if mcp_manager != null:
		var registry_owner: Object = mcp_manager
		var registered_tools: Dictionary = registry_owner.get("tool_registry")
		for name: String in _tool_budget_seeds:
			var tool: MCPToolDefinition = registered_tools.get(name)
			if tool != null:
				budget.activate_tool(name, tool.to_anthropic_format())
	return budget


## MCPManager also accepts non-chat history adapters; those retain the fallback.
func get_tool_budget(history: Variant = null) -> ToolBudgetManager:
	if history is ChatHistory:
		var chat: ChatHistory = history
		if chat.tool_budget_manager == null:
			chat.tool_budget_manager = _new_tool_budget()
		return chat.tool_budget_manager
	return tool_budget_manager


func get_context_tool_budget(context: ExecutionContext) -> ToolBudgetManager:
	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(context.caller_chat_id) if context != null else null
	return get_tool_budget(history)


## A skill changes this chat and the defaults for future chats, not other chats.
func set_tool_budget(value: int, history: ServiceHistory = null) -> Dictionary:
	var budget: ToolBudgetManager = get_tool_budget(history)
	var result: Dictionary = budget.set_budget(value)
	if result.get("applied", false):
		_tool_budget_defaults["budget"] = budget.get_budget()
	return result


func set_tool_idle_turns(value: int, history: ServiceHistory = null) -> void:
	_tool_budget_defaults["idle_turns"] = value
	get_tool_budget(history).set_max_idle_turns(value)


#region Module Lifecycle

func _init_modules() -> void:
	var annotation_tools := MCPAnnotationTools.new(self)
	_modules = [
		MCPChatTools.new(self),
		MCPNotesTools.new(self),
		MCPNoteEntryTools.new(self),
		MCPEditorTools.new(self),
		MCPKanbanTools.new(self),
		MCPVideoTools.new(self),
		MCPAgentTools.new(self),
		MCPAutocoderTools.new(self),
		MCPModelTools.new(self),
		MCPGenerationTools.new(self),
		MCPSkillTools.new(self),
		MCPContainerTools.new(self),
		_MCPAgentSessionToolsScript.new(self),
		# MCPCodeTools removed (DCR 019e7b6609 P2.3): the file-primitive tools
		# (minerva_file_glob/grep, minerva_bash, minerva_cwd) now live in the
		# optional `codetools` marketplace plugin as minerva_codetools_*.
		MCPTerminalTools.new(self),
		_MCPSessionToolsScript.new(self),
		MCPWebviewTools.new(self),
		MCPHttpTools.new(self),
		annotation_tools,
		_MCPAnnotationReplyToolsScript.new(self, annotation_tools),
		MCPSnapshotTools.new(self),
		# PCB panel surface — MCPPcbPanelTools.gd deleted (DCR 019f6c3d0e3d, C3
		# round docket 019f6c4604ba): every minerva_pcb_* tool is now
		# executor:"panel" in the pcb plugin's own manifest.json, dispatched
		# through PluginToolRegistry -> pcb/ui/panel_tools.gd. Minerva core is
		# no longer aware of PCB workflows at all.
		# T6 tail R6 (2026-05-12): MCPPresentationTools.gd deleted — every
		# minerva_presentation_* tool now lives in ~/github/plugins/presentation.
		MCPGeneralTools.new(self),
		MCPDocTools.new(self),
		MCPDiskTools.new(self),
		MCPDocumentTools.new(self),
		MCPOSTools.new(self),
		MCPPreferenceTools.new(self),
	]

	# Cache agent module for signal wiring
	for module in _modules:
		if module is MCPAgentTools:
			_agent_module = module

	# Register all module tools
	for module in _modules:
		module.register_tools()

	# Initialize policy engine (loads rules from Docket)
	policy_engine = PolicyEngine.new()
	policy_engine.reload()

	# Register policy meta-tools
	_register_policy_tools()

#endregion


#region Tool Registration

func _register_tool(name: String, description: String, input_schema: Dictionary, p_tool_set: String = "") -> void:
	var tool = MCPToolDefinitionScript.new()
	tool.name = name
	tool.description = description
	tool.input_schema = input_schema
	tool.server_name = SERVER_NAME
	tool.tool_set = p_tool_set
	mcp_manager.tool_registry[name] = tool

	# Also index for search-based discovery
	var full_schema: Dictionary = {
		"name": name,
		"description": description,
		"input_schema": input_schema,
	}
	tool_search_index.register_tool(name, description, full_schema, p_tool_set)
	if mcp_manager.http_server != null:
		mcp_manager.http_server.invalidate_tools_catalog("Minerva tool registered")


## Register all minerva_* tools in the MCPManager's tool_registry
func register_tools() -> void:
	# Tools are registered in _init via modules — this is called by connect_server
	pass


## Get the count of registered minerva tools
func get_tool_count() -> int:
	var count := 0
	for tool_name in mcp_manager.tool_registry:
		if mcp_manager.tool_registry[tool_name].server_name == SERVER_NAME:
			count += 1
	return count


func consume_session_iterative_attempt(reset_threshold_ms: int) -> int:
	var current_time := Time.get_ticks_msec()
	if current_time - _session_attempts_reset_time > reset_threshold_ms:
		reset_session_iterative_attempts()
	_session_iterative_attempts += 1
	_session_attempts_reset_time = current_time
	return _session_iterative_attempts


func reset_session_iterative_attempts() -> void:
	session_iterative_epoch += 1
	_session_iterative_attempts = 0
	_session_attempts_reset_time = Time.get_ticks_msec()


func return_unused_iterative_attempt(epoch: int) -> void:
	if epoch == session_iterative_epoch:
		_session_iterative_attempts = maxi(0, _session_iterative_attempts - 1)


## Unregister all minerva tools
func unregister_tools() -> void:
	if not mcp_manager:
		return

	var to_remove: Array[String] = []
	for tool_name in mcp_manager.tool_registry:
		if mcp_manager.tool_registry[tool_name].server_name == SERVER_NAME:
			to_remove.append(tool_name)

	for tool_name in to_remove:
		mcp_manager.tool_registry.erase(tool_name)
		tool_search_index.unregister_tool(tool_name)
	if mcp_manager.http_server != null:
		mcp_manager.http_server.invalidate_tools_catalog("Minerva tools unregistered")

	print("[MinervaMCPServer] Unregistered %d tools" % to_remove.size())

#endregion


#region Server Connect/Disconnect

## Connect (enable) the minerva server
func connect_server() -> void:
	if server_enabled:
		return

	register_tools()
	server_enabled = true

	# Connect completion routing for sub-agent workers
	if _agent_module:
		_agent_module.connect_signals()

	print("[MinervaMCPServer] Connected")


## Disconnect (disable) the minerva server
func disconnect_server() -> void:
	if not server_enabled:
		return

	if _agent_module:
		_agent_module.disconnect_signals()

	server_enabled = false
	print("[MinervaMCPServer] Disconnected")

#endregion


#region Tool Execution

## Execute a minerva_* tool (requires internal connection to be enabled)
func execute_tool(tool_name: String, arguments: Dictionary, caller_chat_id: String = "",
		context: ExecutionContext = null) -> Dictionary:
	if not server_enabled:
		return {"error": "Minerva server not connected", "success": false}
	if context == null:
		context = ExecutionContext.create("internal", caller_chat_id)
	var result: Dictionary = await _execute_tool_impl(tool_name, arguments, context)
	if context.is_stopped():
		return result
	_maybe_capture_chat_knowledge(tool_name, result, context.caller_chat_id)
	return result


## HTTP deliberately does not require the internal connection to be enabled.
func execute_tool_for_http(tool_name: String, arguments: Dictionary, agent_id: String = "",
		context: ExecutionContext = null) -> Dictionary:
	var outcome = await execute_tool_for_http_outcome(tool_name, arguments, agent_id, context)
	return outcome.application


func execute_tool_for_http_outcome(tool_name: String, arguments: Dictionary, agent_id: String = "",
		context: ExecutionContext = null):
	if context == null:
		context = ExecutionContext.create("http", "", agent_id)
	var holder := {}
	var result: Dictionary = await _execute_tool_impl(tool_name, arguments, context, holder, false)
	var outcome: MCPToolCallOutcome = holder.get("outcome")
	if outcome == null:
		outcome = load("res://Scripts/Services/MCP/MCPToolCallOutcome.gd").new()
	if context.is_stopped():
		# A completed plugin call can race a synchronous cancellation callback.
		# Keep its envelope for diagnostics, but never expose it as this request's
		# authoritative wire result after the request lifetime has ended.
		outcome.wire_authoritative = false
	outcome.application = result
	outcome.alias_of = str(holder.get("alias_of", ""))
	return outcome


## Nested native calls retain their explicit parent lifetime and identity.
## `write_binding`, when given, belongs to this one call only: a plugin tool
## hands it to its plugin's backend tool guard (DocketHost._guard holds a
## skill write to its target with it). Nothing it calls inherits it.
## A public capability proxy counts as a tool invocation in the caller's scope.
func call_tool(tool_name: String, arguments: Dictionary, context: ExecutionContext = null,
		write_binding: Dictionary = {}, track_loop := false) -> Dictionary:
	if context == null:
		context = ExecutionContext.create("module")
	return await _execute_tool_impl(tool_name, arguments, context, {}, true, write_binding, track_loop)


## Shared pure lookup for transport metadata and execution; aliases never chain.
func canonical_tool_name(tool_name: String) -> String:
	return resolve_tool_alias(tool_name).canonical


func resolve_tool_alias(tool_name: String) -> Dictionary:
	if OP_ALIASES.has(tool_name):
		return OP_ALIASES[tool_name].duplicate(true)
	return {"canonical": _tool_aliases.get(tool_name, tool_name), "inject": {}}


func tool_alias_names() -> Array[String]:
	var names: Array[String] = []
	names.assign(_tool_aliases.keys())
	for alias_name: String in OP_ALIASES:
		if alias_name not in names:
			names.append(alias_name)
	return names


## A stop unregisters the backend tools. An existing caller can still get a
## retryable result through the Docket plugin's reserved namespace.
func docket_tool_unavailable_result(tool_name: String, origin: String) -> Dictionary:
	if not tool_name.begins_with("minerva_docket_"):
		return {}
	var host = SingletonObject.get("docket_host") if SingletonObject else null
	if host == null:
		return {}
	var problem: Dictionary = host.connection_problem()
	if problem.is_empty():
		return {}
	if origin == "internal":
		return PolicyEngine.docket_unreachable_result(str(problem.error))
	if problem.get("stopped", false):
		return {"success": false, "error": str(problem.error), "error_code": "docket_stopped", "retryable": true}
	return {}


## Internal tool execution — routes to modules, plugins, or tool search
func _execute_tool_impl(tool_name: String, arguments: Dictionary, context: ExecutionContext = null,
		outcome_holder: Dictionary = {}, coerce_arguments := true, write_binding: Dictionary = {},
		track_loop := true) -> Dictionary:
	# Resolve once, before policy, coercion and dispatch; aliases never chain.
	if context == null:
		context = ExecutionContext.create("module")
	var resolution: Dictionary = resolve_tool_alias(tool_name)
	var canonical: String = resolution.canonical
	var resolved_arguments: Dictionary = arguments.duplicate(true)
	var injected: Dictionary = resolution.inject
	resolved_arguments.merge(injected, true)
	if canonical != tool_name:
		print("[MinervaMCPServer] Alias %s -> %s" % [tool_name, canonical])
	var result := await context.run(_execute_canonical_tool.bind(canonical, resolved_arguments, context, outcome_holder, coerce_arguments, write_binding))
	if track_loop and not context.is_stopped():
		var outcome: MCPToolCallOutcome = outcome_holder.get("outcome")
		var original := result.duplicate(true) if outcome != null else {}
		result = context.loop_tracker.check(canonical, resolved_arguments, result)
		if outcome != null and result != original:
			outcome.wire_authoritative = false
	if canonical != tool_name:
		result = result.duplicate()
		result["alias_of"] = canonical
		outcome_holder["alias_of"] = canonical
	return result


func _execute_canonical_tool(tool_name: String, arguments: Dictionary, context: ExecutionContext,
		outcome_holder: Dictionary, coerce_arguments: bool, write_binding: Dictionary) -> Dictionary:
	if context == null:
		context = ExecutionContext.create("module")
	if context.is_stopped():
		return context.stopped_result()
	print("[MinervaMCPServer] Executing: %s" % tool_name)

	# Policy override tool — handled before policy check so it can't be blocked
	if tool_name == "minerva_policy_override":
		return await _handle_policy_override(arguments)

	# Policy reload tool — handled before policy check
	if tool_name == "minerva_policy_reload":
		var host: DocketHost = SingletonObject.docket_host
		if host != null:
			host.clear_skill_catalog()
		policy_engine.reload()
		var unread := await policy_engine.refresh()
		if not unread.is_empty():
			return policy_engine.unavailable_result(unread)
		return {"success": true, "rules_loaded": policy_engine.rule_count()}

	# PRE-TOOL POLICY CHECK — before tool_budget_manager and advisory hooks
	var policy_result: Dictionary = {}
	var injected_knowledge: Array = []
	if policy_engine:
		policy_result = await policy_engine.admit(tool_name, arguments, context.caller_chat_id, context.origin)
		if context.is_stopped():
			return context.stopped_result()
		if not policy_result["allowed"]:
			# Pre-activate tools the agent needs to comply with the policy
			_activate_policy_tools(policy_result, context)
			SingletonObject.emit_mcp_tool_blocked(tool_name, arguments, policy_result, context.agent_id)
			return policy_result
		# Observation telemetry is best effort and never waits: written for an
		# admitted call whether or not it is then made.
		_write_observation_telemetry(policy_result.get("observations", []))
		# The knowledge the call's rules inject is read before the call is made:
		# a call whose knowledge cannot be read is not made.
		var knowledge := await _resolve_policy_injections(policy_result.get("injections", []))
		if context.is_stopped():
			return context.stopped_result()
		if knowledge.has("error"):
			SingletonObject.emit_mcp_tool_blocked(tool_name, arguments, knowledge, context.agent_id)
			return knowledge
		injected_knowledge = knowledge.knowledge

	var unavailable := docket_tool_unavailable_result(tool_name, context.origin)
	if not unavailable.is_empty():
		return unavailable

	# Track tool usage for LRU (blocked calls don't count)
	var budget: ToolBudgetManager = get_context_tool_budget(context)
	budget.mark_used(tool_name)

	# Emit pre-execution signal for hook triggers (PreToolUse)
	if arguments is Dictionary and SingletonObject.trigger_manager and not SingletonObject.trigger_manager.triggers.is_empty():
		SingletonObject.emit_mcp_tool_about_to_execute(tool_name, arguments)

	# Coerce argument types to match declared schema (LLMs send arrays/objects as JSON strings)
	if coerce_arguments and arguments is Dictionary:
		var schema_for_coerce: Dictionary = {}
		if budget.is_active(tool_name):
			var tool_info := budget.try_call(tool_name)
			schema_for_coerce = tool_info.get("schema", {})
		elif tool_search_index:
			var search_hits: Array[Dictionary] = tool_search_index.search(tool_name, "", 1)
			if not search_hits.is_empty() and search_hits[0].get("name", "") == tool_name:
				schema_for_coerce = search_hits[0].get("schema", {})
		if not schema_for_coerce.is_empty():
			arguments = MCPToolUtils.coerce_args_to_schema(arguments, schema_for_coerce)

	if context.is_stopped():
		return context.stopped_result()

	# Dispatch to the appropriate handler and collect the result
	var dispatch_result: Dictionary = {}
	var dispatched := false

	# Tool search (always available, handled here to avoid module overhead)
	if tool_name == "minerva_tool_search":
		dispatch_result = _tool_search(arguments, context)
		dispatched = true

	# Tool memory search — retrieval from the calling chat's ToolMemoryManager recovery index
	if not dispatched and tool_name == "minerva_tool_memory_search":
		if not _tool_memory_optimization_enabled():
			return {"error": "Tool memory optimization is disabled", "success": false}
		var history = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
		if history and history is ChatHistory and history.tool_memory_manager:
			dispatch_result = history.tool_memory_manager.handle_recall(arguments)
		else:
			dispatch_result = {"error": "No active chat with tool memory manager"}
		dispatched = true

	# Route to domain modules
	if not dispatched:
		for module in _modules:
			if module.can_handle(tool_name):
				if module.has_method("handle_with_context"):
					dispatch_result = await module.handle_with_context(tool_name, arguments, context)
				else:
					dispatch_result = await module.handle(tool_name, arguments)
				dispatched = true
				break

	if not dispatched and plugin_admission.is_valid():
		var admitted: Dictionary = await plugin_admission.call(tool_name, context)
		if context.is_stopped():
			return context.stopped_result()
		if not admitted.get("ok", false):
			return admitted

	# Plugin-contributed tools (minerva_<plugin_id>_*) — check first since
	# is_plugin_tool() is an exact-match lookup and avoids prefix collisions.
	if not dispatched and SingletonObject.plugin_tool_registry != null and SingletonObject.plugin_tool_registry.is_plugin_tool(tool_name):
		# A pending provider may only publish its schema during admission.
		# HTTP calls keep strict native arguments; internal calls retain coercion.
		if coerce_arguments:
			var plugin_registry: PluginToolRegistry = SingletonObject.plugin_tool_registry
			var entry: Dictionary = plugin_registry.find_tool(tool_name)
			var input_schema: Dictionary = entry.get("input_schema", {})
			arguments = MCPToolUtils.coerce_args_to_schema(arguments, input_schema)
		var plugin_outcome
		if write_binding.is_empty():
			plugin_outcome = await SingletonObject.plugin_tool_registry.handle_tool_call_outcome(
				tool_name, arguments, context)
		else:
			plugin_outcome = await SingletonObject.plugin_tool_registry.handle_tool_call_outcome(
				tool_name, arguments, context, write_binding)
		outcome_holder["outcome"] = plugin_outcome
		dispatch_result = plugin_outcome.application
		dispatched = true

	# Plugin management tools (minerva_plugin_list, etc.)
	if not dispatched and tool_name.begins_with("minerva_plugin_") and SingletonObject.plugin_mcp_tools != null:
		dispatch_result = await SingletonObject.plugin_mcp_tools.handle_tool_call(tool_name, arguments)
		dispatched = true

	if not dispatched:
		# If auto tool management is on and tool exists but isn't active, hint to search
		if auto_tool_management and mcp_manager.tool_registry.has(tool_name):
			dispatch_result = {"error": "Tool '%s' is not loaded. Call minerva_tool_search('%s') to activate it." % [tool_name, tool_name], "success": false}
		else:
			dispatch_result = {"error": "Unknown minerva tool: %s" % tool_name, "success": false}

	if context.is_stopped():
		return context.stopped_result()

	# POST-DISPATCH: a call that succeeded activates the scopes its rules
	# staged and carries the knowledge they injected.
	if policy_engine and policy_call_succeeded(dispatch_result):
		policy_engine.commit_scopes(policy_result)
		if not injected_knowledge.is_empty():
			dispatch_result["_injected_knowledge"] = injected_knowledge
			if outcome_holder.has("outcome"):
				outcome_holder.outcome.wire_authoritative = false

	return dispatch_result


## Whether a governed call's `result` is a success, for the scopes its policy
## rules staged (PolicyEngine.commit_scopes).
static func policy_call_succeeded(result: Dictionary) -> bool:
	return result.get("success", not result.has("error")) != false


func _record_history_knowledge_telemetry(history, update: Dictionary) -> void:
	if history == null:
		return
	var telemetry: Dictionary = history.AgentContextTelemetry.duplicate(true)
	for key in update.keys():
		telemetry[key] = update[key]
	history.AgentContextTelemetry = telemetry


func _maybe_capture_chat_knowledge(tool_name: String, result: Dictionary, caller_chat_id: String) -> void:
	if caller_chat_id.is_empty():
		return
	if result.is_empty() or result.get("success", true) == false:
		return

	var history = MCPToolUtils.find_chat_by_id(caller_chat_id)
	if history == null:
		return

	var knowledge_entries := _extract_knowledge_entries(tool_name, result)
	if knowledge_entries.is_empty():
		_record_history_knowledge_telemetry(history, {
			"last_knowledge_capture_tool": tool_name,
			"last_knowledge_capture_status": "pure_read_internal",
		})
		return

	var acquired: Array[Dictionary] = history.AcquiredKnowledge.duplicate(true)
	var changed_count := 0
	for knowledge_entry in knowledge_entries:
		var entry_id := str(knowledge_entry.get("id", ""))
		var entry_type := str(knowledge_entry.get("type", "knowledge"))
		var replaced := false
		for i in range(acquired.size()):
			if str(acquired[i].get("id", "")) == entry_id and str(acquired[i].get("type", "")) == entry_type and not entry_id.is_empty():
				acquired[i] = knowledge_entry
				replaced = true
				changed_count += 1
				break
		if not replaced:
			acquired.append(knowledge_entry)
			changed_count += 1
	history.AcquiredKnowledge = acquired
	_record_history_knowledge_telemetry(history, {
		"last_knowledge_capture_tool": tool_name,
		"last_knowledge_capture_status": "captured",
		"last_knowledge_capture_count": knowledge_entries.size(),
		"last_knowledge_capture_changed": changed_count,
		"knowledge_items": acquired.size(),
	})


func _build_knowledge_entry(item_type: String, item_id: String, title: String, description: String, content: String) -> Dictionary:
	if item_id.is_empty() and title.is_empty() and content.is_empty():
		return {}
	return {
		"id": item_id,
		"type": item_type,
		"title": title,
		"description": description,
		"content": content,
	}


func _extract_content_field(result: Dictionary, fields: Array[String]) -> String:
	for field in fields:
		var value = result.get(field, "")
		if value is String and not value.is_empty():
			return str(value)
	return ""


func _extract_knowledge_entries(tool_name: String, result: Dictionary) -> Array[Dictionary]:
	match tool_name:
		"minerva_get_skill":
			var minerva_skill_entry := _build_knowledge_entry(
				"skill",
				str(result.get("id", "")),
				str(result.get("name", "")),
				str(result.get("description", "")),
				_extract_content_field(result, ["instructions", "steps", "outcome"])
			)
			var minerva_skill_entries: Array[Dictionary] = []
			if not minerva_skill_entry.is_empty():
				minerva_skill_entries.append(minerva_skill_entry)
			return minerva_skill_entries
		"minerva_docket_hint_get":
			var hint_entry := _build_knowledge_entry(
				"hint",
				str(result.get("id", "")),
				str(result.get("title", "")),
				str(result.get("summary", "")),
				_extract_content_field(result, ["value", "article"])
			)
			var hint_entries: Array[Dictionary] = []
			if not hint_entry.is_empty():
				hint_entries.append(hint_entry)
			return hint_entries
		"minerva_docket_hint_query", "minerva_docket_context":
			var entries: Array[Dictionary] = []
			var items = result.get("items", [])
			if items is Array:
				for item in items:
					if not (item is Dictionary):
						continue
					var dict_item: Dictionary = item
					var item_type := str(dict_item.get("type", ""))
					if tool_name == "minerva_docket_hint_query" and item_type.is_empty():
						item_type = "hint"
					if item_type not in ["kb", "hint", "insight", "skill"]:
						continue
					var entry := _build_knowledge_entry(
						item_type,
						str(dict_item.get("id", "")),
						str(dict_item.get("title", "")),
						str(dict_item.get("summary", dict_item.get("description", ""))),
						_extract_content_field(dict_item, ["value", "steps", "article", "answer", "corrected"])
					)
					if not entry.is_empty():
						entries.append(entry)
						if entries.size() >= 12:
							break
			return entries
		"minerva_docket_skill_get":
			var docket_skill_entry := _build_knowledge_entry(
				"skill",
				str(result.get("id", "")),
				str(result.get("title", "")),
				str(result.get("description", "")),
				_extract_content_field(result, ["steps", "outcome", "preconditions"])
			)
			var docket_skill_entries: Array[Dictionary] = []
			if not docket_skill_entry.is_empty():
				docket_skill_entries.append(docket_skill_entry)
			return docket_skill_entries
		"minerva_docket_get":
			var item_type := str(result.get("type", ""))
			if item_type in ["kb", "hint", "insight", "skill"]:
				var docket_entry := _build_knowledge_entry(
					item_type,
					str(result.get("id", "")),
					str(result.get("title", "")),
					str(result.get("summary", "")),
					_extract_content_field(result, ["value", "steps", "article", "answer", "corrected"])
				)
				var docket_entries: Array[Dictionary] = []
				if not docket_entry.is_empty():
					docket_entries.append(docket_entry)
				return docket_entries
	var empty_entries: Array[Dictionary] = []
	return empty_entries


#endregion


#region Tool Search

func _register_tool_search() -> void:
	_register_tool("minerva_tool_search",
		"Discover tools by keyword, category, or installed plugin. Pass names to look up or activate exact tools together. Empty query or '*' browses without activation; activate=false also browses any query. HTTP/external callers get listings only, without activation. Result descriptions are first sentences capped at 240 characters; full schemas arrive on activation. Invalid categories and unfiltered browse-all return category counts. Use include_categories to request counts explicitly. Stopped plugins expose their manifest tools with a start hint; start the plugin to use them. Keyword results activate up to limit tools unless browsing.",
		{"type": "object", "properties": {
			"query": {"type": "string", "description": "Optional keyword filter or exact tool name; empty or '*' lists tools."},
			"names": {"type": "array", "maxItems": 500, "items": {"type": "string"}, "description": "Exact tool names in request order. Use instead of query. Category and plugin filters still apply; limit bounds admission."},
			"include_categories": {"type": "boolean", "description": "Include the global category counts in this result."},
			"category": {"type": "string", "description": "Exact functional category. An unknown value returns the available categories."},
			"plugin": {"type": "string", "description": "Installed plugin id or display name, e.g. 'codetools' or 'Code Tools'."},
			"activate": {"type": "boolean", "description": "False surveys tools without changing the active budget (default true for keyword queries)."},
			"limit": {"type": "integer", "minimum": 1, "maximum": 500, "description": "Max results: default 5 when activating, 500 when browsing."},
		}, "required": []}, "meta")

	_register_tool("minerva_tool_memory_search",
		"Search or retrieve archived tool results from earlier in this conversation. Two modes: (1) Search: pass 'query' to filter by tool name or description, returns compact index entries. (2) Retrieve: pass 'note_id' to get full archived result content. Use when the floating summary lacks detail you need.",
		{"type": "object", "properties": {
			"query": {"type": "string", "description": "Filter archived results by tool name or keyword"},
			"note_id": {"type": "string", "description": "Retrieve full content of a specific archived result by its note ID"},
			"limit": {"type": "integer", "description": "Max results to return in search mode (default: 10)"},
		}, "required": []}, "meta")


static func _tool_description_summary(description: String) -> String:
	var summary: String = description.replace("\n", " ").strip_edges()
	var boundary: RegEx = RegEx.create_from_string("[.!?](?:\\s|$)")
	var sentence: RegExMatch = boundary.search(summary)
	if sentence != null:
		summary = summary.left(sentence.get_start() + 1)
	if summary.length() > 240:
		var prefix: String = summary.left(239)
		var word_end: int = prefix.rfind(" ")
		summary = prefix.left(word_end).strip_edges() + "…" if word_end >= 0 else "…"
	return summary


func _tool_search(arguments: Dictionary, context: ExecutionContext = null) -> Dictionary:
	var manager: MCPManager = mcp_manager
	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(context.caller_chat_id) if context != null and context.origin != "http" else null
	var effective_sets: Array[String] = []
	if manager != null:
		effective_sets = manager._effective_tool_sets_for_history(history)
	var query: String = str(arguments.get("query", "")).strip_edges()
	var category: String = str(arguments.get("category", ""))
	var requested_activation: bool = arguments.get("activate", true)
	var activate: bool = requested_activation and not query.is_empty() and query != "*" \
		and (context == null or context.origin != "http")
	var limit: int = clampi(int(arguments.get("limit", 5 if activate else 500)), 1, 500)
	var plugins: Array[Dictionary] = []
	if plugin_tool_registry != null:
		plugins = plugin_tool_registry.discovery_plugins()
	var stopped_index: ToolSearchIndex = plugin_tool_registry.stopped_tool_index() if plugin_tool_registry != null else ToolSearchIndex.new()
	var categories: Dictionary = tool_search_index.categories()
	var stopped_categories: Dictionary = stopped_index.categories()
	for key: String in stopped_categories:
		var active_count: int = categories.get(key, 0)
		var stopped_count: int = stopped_categories[key]
		categories[key] = active_count + stopped_count
	if not category.is_empty() and not categories.has(category):
		return {"success": false, "error": "Unknown category '%s'" % category, "categories": categories}
	var plugin_query: String = str(arguments.get("plugin", "")).strip_edges()
	var plugin_id: String = ""
	if not plugin_query.is_empty():
		var matches: Array[Dictionary] = []
		for plugin: Dictionary in plugins:
			if plugin.id == plugin_query:
				matches = [plugin]
				break
			if str(plugin.name).nocasecmp_to(plugin_query) == 0:
				matches.append(plugin)
		if matches.size() != 1:
			return {"success": false, "error": "Plugin must match one installed id or display name", "plugins": plugins}
		plugin_id = str(matches[0].id)
	var names: Variant = arguments.get("names", [])
	var named: bool = true
	if names is Array:
		var requested_names: Array = names
		named = not requested_names.is_empty()
	var include_categories: bool = arguments.get("include_categories", false) or (
		not named and (query.is_empty() or query == "*") and category.is_empty() and plugin_query.is_empty())
	if named:
		if not query.is_empty():
			return {"success": false, "error": "Use names or query, not both"}
		var exact_result := _search_exact_names(arguments, context, history, effective_sets,
			stopped_index, category, plugin_id, requested_activation, limit)
		if include_categories:
			exact_result["categories"] = categories
		return exact_result
	var raw_results: Array[Dictionary] = tool_search_index.search(query, category, 500, plugin_id)
	var filtered: Array[Dictionary] = []
	for result: Dictionary in raw_results:
		var name: String = result.name
		if not _tool_memory_optimization_enabled() and TOOL_MEMORY_HYDRATION_TOOLS.has(name):
			continue
		if not mcp_manager or not mcp_manager.tool_registry.has(name):
			continue
		var tool: MCPToolDefinition = mcp_manager.tool_registry[name]
		if tool.server_name != "minerva" and not mcp_manager.is_server_connected(tool.server_name):
			continue
		if not manager._passes_tool_set_filter(tool, effective_sets):
			continue
		if history != null and name in history.DisabledTools:
			continue
		result["running"] = true
		filtered.append(result)
	var hints: Array[Dictionary] = []
	var hinted: Dictionary = {}
	for result: Dictionary in stopped_index.search(query, category, 500, plugin_id):
		# Panel tools may remain registered while the backend is stopped.
		if filtered.any(func(item: Dictionary) -> bool: return item.name == result.name):
			continue
		result["running"] = false
		if not activate:
			filtered.append(result)
		var origin: String = result.plugin_id
		if not hinted.has(origin):
			for plugin: Dictionary in plugins:
				if plugin.id == origin:
					hints.append({"plugin_id": origin, "name": plugin.name, "message": "Installed but not running; start it to use these tools."})
			hinted[origin] = true
	var summaries: Array[Dictionary] = []
	for result: Dictionary in filtered.slice(0, limit):
		summaries.append({"name": result.name, "description": _tool_description_summary(str(result.description)),
			"category": result.category, "plugin_id": result.plugin_id, "running": result.running})
	if not activate or filtered.is_empty():
		var browse := {"success": true, "tools": summaries, "count": summaries.size(),
			"total_matches": filtered.size(), "activated": [], "hints": hints}
		if include_categories:
			browse["categories"] = categories
		return browse

	# Top N are activated (full schema sent to API tools array).
	# Chat result is minimal — schemas are already in the tools array where models read them.
	var activated: Array[String] = []
	var also_available: Array[String] = []
	var requested_schemas: Array[Dictionary] = []

	for i in range(filtered.size()):
		var result: Dictionary = filtered[i]
		var name: String = result.get("name", "")

		if i < limit:
			var schema: Dictionary = result.get("schema", {})
			if not name.is_empty() and not schema.is_empty():
				requested_schemas.append(schema)
		else:
			also_available.append(name)
	var admission: Dictionary = get_context_tool_budget(context).activate_group(requested_schemas)
	activated.assign(admission.get("activated", []))
	var unavailable: Array[String] = []
	for rejected: Dictionary in admission.get("rejected", []):
		unavailable.append(str(rejected.get("name", "")))

	var message: String
	if not unavailable.is_empty():
		message = "%d tools activated. %d could not fit the active tool budget." % [
			activated.size(), unavailable.size()]
	elif filtered.size() <= limit:
		message = "%d tools activated and ready to call." % activated.size()
	else:
		message = "%d tools activated. %d more available — search by exact name to activate." % [activated.size(), also_available.size()]

	var result_dict: Dictionary = {
		"success": true,
		"activated": activated,
		"tools": summaries,
		"hints": hints,
		"total_matches": filtered.size(),
		"message": message,
	}
	if include_categories:
		result_dict["categories"] = categories
	if not unavailable.is_empty():
		result_dict["unavailable"] = unavailable
		result_dict["activation_failures"] = admission.get("rejected", [])
	if not (admission.get("evicted", []) as Array).is_empty():
		result_dict["evicted"] = admission.get("evicted", [])
	# Only include overflow list if small enough to be useful; omit when too large
	if not also_available.is_empty() and also_available.size() <= 20:
		result_dict["also_available"] = also_available
	elif not also_available.is_empty():
		result_dict["remaining_count"] = also_available.size()
	return result_dict


func _search_exact_names(arguments: Dictionary, context: ExecutionContext, history: ServiceHistory,
		effective_sets: Array[String], stopped_index: ToolSearchIndex, category: String,
		plugin_id: String, requested_activation: bool, limit: int) -> Dictionary:
	var manager: MCPManager = mcp_manager
	var names: Array = arguments.get("names", [])
	var results: Dictionary[String, Dictionary] = {}
	var schemas: Array[Dictionary] = []
	var budget: ToolBudgetManager = get_context_tool_budget(context) if requested_activation and history != null else null
	for raw_name: Variant in names:
		var name := str(raw_name)
		if results.has(name):
			continue
		var entry: Dictionary = tool_search_index.exact(name)
		var running := not entry.is_empty()
		if not running:
			entry = stopped_index.exact(name)
		var result: Dictionary = {"name": name}
		results[name] = result
		if entry.is_empty():
			result["status"] = "not_found"
			continue
		var reason := ""
		var tool: MCPToolDefinition = manager.tool_registry.get(name) if manager != null else null
		if (not category.is_empty() and entry.category != category) or (not plugin_id.is_empty() and entry.plugin_id != plugin_id):
			reason = "Does not match the category or plugin filter."
		elif not running or tool == null or (tool.server_name != "minerva" and not manager.is_server_connected(tool.server_name)):
			reason = "Tool server is stopped or disconnected."
		elif not manager._passes_tool_set_filter(tool, effective_sets) or (history != null and name in history.DisabledTools):
			reason = "Tool is disabled by this chat's tool settings."
		elif not _tool_memory_optimization_enabled() and TOOL_MEMORY_HYDRATION_TOOLS.has(name):
			reason = "Tool memory is disabled."
		elif requested_activation and budget == null:
			reason = "Activation requires a live Minerva chat."
		elif requested_activation and schemas.size() >= limit:
			reason = "Batch activation limit reached."
		if not reason.is_empty():
			result.merge({"status": "unavailable", "reason": reason})
		elif not requested_activation:
			result.merge({"status": "available", "description": _tool_description_summary(str(entry.get("description", "")))})
		else:
			result["status"] = "already_active" if budget.is_active(name) else "activated"
			schemas.append(entry.schema)
	var activated: Array = []
	var evicted: Array = []
	if not schemas.is_empty():
		var admission: Dictionary = budget.activate_group(schemas)
		activated = admission.get("activated", [])
		evicted = admission.get("evicted", [])
		for rejected: Dictionary in admission.get("rejected", []):
			var result: Dictionary = results[rejected.name]
			result.merge({"status": "unavailable", "reason": rejected.reason}, true)
	return {"success": true, "results": results.values(), "activated": activated, "evicted": evicted}


func _tool_memory_optimization_enabled() -> bool:
	if SingletonObject == null or SingletonObject.config_file == null:
		return false
	return bool(SingletonObject.config_file.get_value("ToolMemoryManager", "enabled", false))

#endregion


#region Policy Tools

func _register_policy_tools() -> void:
	_register_tool(
		"minerva_policy_reload",
		"Reload policy rules from Docket. Call after editing policy items.",
		{"type": "object", "properties": {}, "required": []},
		"meta"
	)

	_register_tool(
		"minerva_policy_override",
		"Override a blocking policy rule for this session. Requires rule_id.",
		{"type": "object", "properties": {
			"rule_id": {"type": "string", "description": "ID of the policy rule to override"},
			"reason": {"type": "string", "description": "Why the override is needed"}
		}, "required": ["rule_id"]},
		"meta"
	)


func _handle_policy_override(arguments: Dictionary) -> Dictionary:
	var rule_id: String = arguments.get("rule_id", "")
	var reason: String = arguments.get("reason", "")
	if rule_id.is_empty():
		return {"error": "rule_id is required", "success": false}

	# Human-gated: require UI confirmation for policy overrides.
	var approved := await _request_policy_override_approval(rule_id, reason)
	if not approved:
		return {"error": "Policy override denied — human approval required", "success": false}

	policy_engine.add_session_override(rule_id)
	return {"success": true, "message": "Rule %s overridden for this session" % rule_id}


func _request_policy_override_approval(rule_id: String, reason: String) -> bool:
	var dialog := ConfirmationDialog.new()
	dialog.title = "Policy Override — Human Approval Required"
	var msg := "An agent is requesting to override a blocking policy rule for this session.\n\nRule: %s" % rule_id
	if not reason.is_empty():
		msg += "\nReason: %s" % reason
	msg += "\n\nApprove only if you intended this."
	dialog.dialog_text = msg
	dialog.ok_button_text = "Approve Override"
	dialog.cancel_button_text = "Deny"
	dialog.initial_position = Window.WINDOW_INITIAL_POSITION_CENTER_PRIMARY_SCREEN
	dialog.size = Vector2i(500, 200)

	var tree := Engine.get_main_loop()
	if tree == null or not tree is SceneTree:
		return false
	(tree as SceneTree).root.add_child(dialog)
	dialog.popup_centered()

	var result := [false]
	var done := [false]
	dialog.confirmed.connect(func():
		result[0] = true
		done[0] = true
	)
	dialog.canceled.connect(func():
		result[0] = false
		done[0] = true
	)
	while not done[0]:
		await (tree as SceneTree).process_frame

	dialog.queue_free()
	return result[0]


## Write observation telemetry to Docket as comments on rule items.
## Best effort: a failure never breaks tool dispatch (through the Docket
## plugin it is logged).
## Goes through DocketHost directly to avoid policy dispatch recursion.
func _write_observation_telemetry(observations: Array) -> void:
	var host = SingletonObject.get("docket_host") if SingletonObject else null
	for obs in observations:
		var rule_id: String = str(obs.get("rule_id", ""))
		if rule_id.is_empty():
			continue
		var comment_text := "[Observation] Tool: %s | Would-have: %s | Time: %s\nFacts: %s" % [
			str(obs.get("tool_name", "?")),
			str(obs.get("would_have_effect", "?")),
			Time.get_datetime_string_from_system(),
			str(obs.get("facts", {})),
		]
		# Best-effort write — never disrupts the tool call path.
		if host != null:
			_write_observation_through(host, rule_id, comment_text)


# Writes one observation through the Docket plugin's host, not awaited by
# the call it observes; a write that fails is logged with its rule and cause.
func _write_observation_through(host, rule_id: String, text: String) -> void:
	var failed: String = await host.write_policy_observation(rule_id, text)
	if not failed.is_empty():
		push_warning("[MinervaMCPServer] the observation for policy %s could not be written: %s" % [rule_id, failed])


## Activates the tools a policy block response names, so the agent can
## comply: minerva_docket_get when the rule names knowledge, and registered
## tools named in its alternatives, as a workflow of the calling chat
## (MCPManager.activate_tools_for_workflow). The result says what the agent
## still cannot call: knowledge_unavailable for minerva_docket_get when the
## rule names knowledge, and unavailable_tools ({name, reason}) otherwise.
func _activate_policy_tools(policy_result: Dictionary, context: ExecutionContext) -> void:
	if context.caller_chat_id.is_empty() or context.origin == "http":
		return
	var knowledge_ref: String = str(policy_result.get("knowledge_ref", ""))
	var names: Array[String] = []
	if not knowledge_ref.is_empty():
		names.append("minerva_docket_get")
	var re := RegEx.new()
	re.compile(r"\b([a-z][a-z0-9]*_[a-z0-9_]+)\b")
	for alt in policy_result.get("allowed_next_actions", []):
		for m in re.search_all(str(alt)):
			var tool_name: String = m.get_string(1)
			if mcp_manager.tool_registry.has(tool_name) and not tool_name in names:
				names.append(tool_name)
	if names.is_empty():
		return

	var activation: Dictionary = mcp_manager.activate_tools_for_workflow(
		names, MCPToolUtils.find_chat_by_id(context.caller_chat_id))
	var unavailable: Array = []
	for entry: Dictionary in activation.unavailable:
		if entry.name == "minerva_docket_get" and not knowledge_ref.is_empty():
			policy_result["knowledge_unavailable"] = "minerva_docket_get cannot be called now (%s), so the knowledge this rule names (%s) cannot be read" % [
				entry.reason, knowledge_ref]
			push_warning("[MinervaMCPServer] %s" % policy_result.knowledge_unavailable)
		else:
			unavailable.append(entry)
	if not unavailable.is_empty():
		policy_result["unavailable_tools"] = unavailable


## The knowledge a call's inject rules name (the injections array from
## PolicyEngine.admit(); knowledge_ref may list several item ids, comma
## separated), read before the call is made: {knowledge: [compact entries]},
## or, when an item cannot be read, a refusal naming the rule, the item and
## why (error_code "policy_knowledge_unavailable"), through DocketHost.
func _resolve_policy_injections(injections: Array) -> Dictionary:
	var wanted: Array = []  # [rule_id, item id], in order
	for injection in injections:
		for ref_id in str(injection.get("knowledge_ref", "")).split(",", false):
			if not ref_id.strip_edges().is_empty():
				wanted.append([str(injection.get("rule_id", "")), ref_id.strip_edges()])
	if wanted.is_empty():
		return {"knowledge": []}
	var items: Array = []
	var host = SingletonObject.get("docket_host") if SingletonObject else null
	if host != null:
		var refs := PackedStringArray()
		for pair in wanted:
			refs.append(pair[1])
		var read: Dictionary = await host.policy_knowledge(refs)
		if read.has("error"):
			var index := int(read.get("index", -1))
			if index < 0:
				return _knowledge_refusal("", _pair_ids(wanted), str(read.error))
			return _knowledge_refusal(wanted[index][0], wanted[index][1], str(read.error))
		items = read.items
	else:
		return _knowledge_refusal("", _pair_ids(wanted), "no Docket owns Minerva's projects")

	var resolved: Array = []
	for index in wanted.size():
		var item_result: Dictionary = items[index]
		var item_type: String = str(item_result.get("type", ""))
		var entry := {
			"id": wanted[index][1],
			"type": item_type,
			"title": str(item_result.get("title", "")),
			"from_rule": wanted[index][0],
		}
		match item_type:
			"hint":
				entry["value"] = str(item_result.get("value", ""))
			"insight":
				entry["assumed"] = str(item_result.get("assumed", ""))
				entry["corrected"] = str(item_result.get("corrected", ""))
			"kb":
				entry["summary"] = str(item_result.get("summary", ""))
				if entry["summary"].is_empty():
					entry["article"] = str(item_result.get("article", "")).left(500)
			_:
				entry["description"] = str(item_result.get("description", "")).left(500)
		resolved.append(entry)
	return {"knowledge": resolved}


static func _pair_ids(wanted: Array) -> String:
	var ids := PackedStringArray()
	for pair in wanted:
		ids.append(pair[1])
	return ", ".join(ids)


# The refusal of a call whose policy knowledge could not be read.
static func _knowledge_refusal(rule_id: String, refs: String, why: String) -> Dictionary:
	return {
		"allowed": false,
		"effect": "unavailable",
		"blocked_by_rule": rule_id,
		"reason": why,
		"allowed_next_actions": [],
		"success": false,
		"error": "Policy knowledge %s%s could not be read, so the call was not made: %s"
			% [refs, (" (rule %s)" % rule_id) if not rule_id.is_empty() else "", why],
		"error_code": "policy_knowledge_unavailable",
	}

#endregion

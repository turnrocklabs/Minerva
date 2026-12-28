class_name PluginToolRegistry
extends RefCounted

const ExecutionContext = preload("res://Scripts/Services/MCP/MCPExecutionContext.gd")
const Profile = preload("res://Scripts/Services/MCP/MCPProfile.gd")
const ToolCallOutcome = preload("res://Scripts/Services/MCP/MCPToolCallOutcome.gd")
const ToolSchemaRuntime = preload("res://Scripts/Services/MCP/MCPToolSchemaRuntime.gd")
const NativeWireAdapter = preload("res://Scripts/Services/MCP/MCPNativeWireAdapter.gd")
const PANEL_LOCATOR_GUIDANCE := "Omit the locator when exactly one panel can run this tool. Otherwise supply editor_name, view_id, or document_id."
## The Docket plugin, whose own tools keep the names Minerva's policies,
## skills and prompts use for them (see _apply_prefix).
const DOCKET_PLUGIN_ID := "docket"
## Bridges plugin tools into Minerva's MCP tool system.
##
## Maintains a registry of tools contributed by installed plugins and handles
## forwarding tool call requests to the correct plugin's MCPServerConnection.
##
## Tool name convention enforced here: every plugin tool MUST start with
## "minerva_<plugin_id>_". This is also validated by PluginDefinition, so by
## the time tools reach this registry they should already conform — but we
## re-validate defensively.
##
## Integration points (see bottom of this file for the MinervaMCPServer integration plan):
##   - Called by MinervaMCPServer._execute_tool_impl() for any tool name that is
##     not in the built-in match block (checked via is_plugin_tool()).
##   - Called after plugin_started / plugin_stopped / plugin_crashed signals to
##     keep the registry in sync with running state.

# ---------------------------------------------------------------------------
# Signals
# ---------------------------------------------------------------------------

## Emitted when tools are registered for a plugin.
signal tools_registered(plugin_id: String, tool_names: Array)

## Emitted when tools are unregistered for a plugin.
signal tools_unregistered(plugin_id: String, tool_names: Array)


# ---------------------------------------------------------------------------
# Dependencies (set via _init or property assignment)
# ---------------------------------------------------------------------------

## PluginManager instance — used to look up plugin state and MCPServerConnection.
var plugin_manager: PluginManager = null

## PluginPolicy instance — used to check policy before forwarding tool calls.
var plugin_policy: PluginPolicy = null

## PluginAuditLog instance — used to record tool call events.
var audit_log: PluginAuditLog = null

## CapabilityBroker instance — used to dispatch host capability requests from plugins.
var capability_broker = null  # CapabilityBroker

## PluginScenePanelBroker instance — used to resolve live scene panels for
## panel-executed tools (executor == "panel"). Untyped for testability (tests
## assign it directly). When null, _resolve_scene_panel_broker() falls back to
## the SingletonObject autoload's `plugin_scene_panel_broker` property (same
## duck-typed lookup PluginScenePanelHost uses).
var scene_panel_broker = null  # PluginScenePanelBroker
var open_editors := Callable()


# ---------------------------------------------------------------------------
# Internal state
# ---------------------------------------------------------------------------

## Map of plugin_id -> Array[Dictionary] where each dict has:
##   name: String
##   description: String
##   input_schema: Dictionary
##   source: String  ("plugin:<id>")
##   executor: String  ("panel" | "backend"; absent in manifest ⇒ "backend")
var _tools_by_plugin: Dictionary = {}

## Reverse index: tool_name -> plugin_id for fast lookup.
var _plugin_by_tool: Dictionary = {}

## Built-in tool name set: populated via set_builtin_tool_names() so that
## register_plugin_tools() can reject conflicts without importing MinervaMCPServer.
var _builtin_tool_names: Dictionary = {}

## Stderr toast rate limiting: plugin_id -> { window_start: float, count: int }
## Prevents log spam from flooding toasts — max 5 toasts per plugin per 30 seconds
var _stderr_toast_counts: Dictionary = {}

## Stderr toast rate limit configuration (per plugin, fixed)
var _stderr_toast_limit := {
	"max_toasts": 5,
	"window_seconds": 30.0,
}


# ---------------------------------------------------------------------------
# Construction
# ---------------------------------------------------------------------------

func _init(
	p_plugin_manager: PluginManager = null,
	p_plugin_policy: PluginPolicy = null,
	p_audit_log: PluginAuditLog = null
) -> void:
	plugin_manager = p_plugin_manager
	plugin_policy = p_plugin_policy
	audit_log = p_audit_log


# ---------------------------------------------------------------------------
# Built-in tool name set
# ---------------------------------------------------------------------------

## Supply the set of names already claimed by Minerva's built-in tool system.
## Call this once during initialisation, before any plugins are registered.
## tool_names: Array[String] — all built-in tool names.
func set_builtin_tool_names(tool_names: Array) -> void:
	_builtin_tool_names.clear()
	for n in tool_names:
		_builtin_tool_names[str(n)] = true


# ---------------------------------------------------------------------------
# Registration / unregistration
# ---------------------------------------------------------------------------

## Register all tools declared in a plugin's manifest array.
##
## tools: the Array[Dictionary] from PluginDefinition.tools — each entry must
##        have "name", "description", and "input_schema" keys.
##
## Returns {"ok": true, "registered": [<names>]} on success.
## Returns {"error": "..."} if any tool fails validation (no tools are
## registered for this plugin — all-or-nothing per plugin).
func register_plugin_tools(plugin_id: String, tools: Array) -> Dictionary:
	if plugin_id.is_empty():
		return {"error": "plugin_id must not be empty"}

	if tools.is_empty():
		# Nothing to register — valid but a no-op.
		_tools_by_plugin[plugin_id] = []
		return {"ok": true, "registered": []}

	var expected_prefix := "minerva_%s_" % plugin_id

	# Validate all tools before registering any (atomic).
	var validated: Array[Dictionary] = []
	var seen := {}
	for tool_entry in tools:
		if not tool_entry is Dictionary:
			return {"error": "Tool entry is not a Dictionary for plugin '%s'" % plugin_id}

		var tool_name: String = tool_entry.get("name", "")
		if tool_name.is_empty():
			return {"error": "Tool entry is missing 'name' field for plugin '%s'" % plugin_id}
		# One tool per public name: two entries (backend or panel) that would
		# answer to the same name are refused together.
		if seen.has(tool_name):
			return {"error": "Tool '%s' is declared twice by plugin '%s'" % [tool_name, plugin_id]}
		seen[tool_name] = true

		# Enforce naming convention.
		if not tool_name.begins_with(expected_prefix):
			return {
				"error": "Tool '%s' in plugin '%s' must start with '%s'" % [
					tool_name, plugin_id, expected_prefix
				]
			}

		# Reject conflicts with built-in tools.
		if _builtin_tool_names.has(tool_name):
			return {
				"error": "Tool '%s' conflicts with a built-in Minerva tool" % tool_name
			}

		# Reject conflicts with tools from OTHER plugins (allow re-registration
		# from the SAME plugin — handled by unregistering first below).
		var existing_owner: String = _plugin_by_tool.get(tool_name, "")
		if not existing_owner.is_empty() and existing_owner != plugin_id:
			return {
				"error": "Tool '%s' is already registered by plugin '%s'" % [
					tool_name, existing_owner
				]
			}

		var declared_tool: Dictionary = tool_entry
		var membership: Variant = declared_tool.get("tool_set", "")
		if not membership is String:
			return {"error": "tool_set_invalid:%s (tool_set must be a string)" % tool_name}

		# Executor: "panel" tools dispatch host-side to the plugin's live scene
		# panel; "backend" (default when absent) forwards to the subprocess.
		# PluginDefinition.validate() already rejects other values — this is
		# the same defensive re-validation the prefix check above performs.
		var executor := str(tool_entry.get("executor", "backend"))
		if executor != "panel" and executor != "backend":
			return {
				"error": "tool_executor_invalid:%s (plugin '%s': executor must be 'panel' or 'backend', got '%s')" % [
					tool_name, plugin_id, executor
				]
			}

		var input_value: Variant = tool_entry.get("input_schema", tool_entry.get("inputSchema",
			{"type": "object", "properties": {}}))
		if not input_value is Dictionary:
			return {"error": "Tool '%s' input schema must be a Dictionary" % tool_name}
		var input_schema: Dictionary = input_value.duplicate(true)
		if executor == "panel":
			input_schema = DocumentIdentity.panel_schema(input_schema)
		var mcp_definition := {}
		var preserved_value: Variant = tool_entry.get("_mcp_definition", tool_entry.get("mcp_definition", null))
		if preserved_value != null:
			if not preserved_value is Dictionary:
				return {"error": "Tool '%s' preserved MCP definition must be a Dictionary" % tool_name}
			mcp_definition = preserved_value.duplicate(true)
		else:
			mcp_definition = {"name": tool_name, "description": str(tool_entry.get("description", "")),
				"inputSchema": input_schema.duplicate(true)}
			for field in ["outputSchema", "annotations", "icons", "execution"]:
				if tool_entry.has(field):
					var optional: Variant = tool_entry[field]
					if field == "icons" and not optional is Array:
						return {"error": "Tool '%s' icons must be an Array" % tool_name}
					if field != "icons" and not optional is Dictionary:
						return {"error": "Tool '%s' %s must be a Dictionary" % [tool_name, field]}
					mcp_definition[field] = optional.duplicate(true)
		for field in ["outputSchema", "annotations", "execution"]:
			if mcp_definition.has(field) and not mcp_definition[field] is Dictionary:
				return {"error": "Tool '%s' %s must be a Dictionary" % [tool_name, field]}
		if mcp_definition.has("icons"):
			if not mcp_definition.icons is Array:
				return {"error": "Tool '%s' icons must be an Array" % tool_name}
			for icon in mcp_definition.icons:
				if not icon is Dictionary:
					return {"error": "Tool '%s' icons entries must be Dictionaries" % tool_name}
		# The host namespace is deliberate; every other peer field stays intact.
		mcp_definition["name"] = tool_name
		if preserved_value == null:
			mcp_definition["description"] = str(tool_entry.get("description", ""))
			mcp_definition["inputSchema"] = input_schema.duplicate(true)
		elif executor == "panel":
			# Panel identity augmentation is an explicit host schema adaptation.
			mcp_definition["inputSchema"] = input_schema.duplicate(true)
		var description := str(tool_entry.get("description", ""))
		if executor == "panel":
			description = str(mcp_definition.get("description", description))
			if not description.contains(PANEL_LOCATOR_GUIDANCE):
				description = (description + "\n\n" + PANEL_LOCATOR_GUIDANCE).strip_edges()
			mcp_definition["description"] = description
		var entry := {
			"name": tool_name,
			"description": description,
			"input_schema": input_schema,
			"llm_input_schema": input_schema.duplicate(true),
			"source": "plugin:%s" % plugin_id,
			"tool_set": membership,
			"executor": executor,
			"mcp_definition": mcp_definition,
		}
		# Preserve _backend_name so handle_tool_call can strip the auto-prefix
		# before forwarding to the plugin's stdio channel. Backend-discovered
		# tools (round 1) set this to the unprefixed name from tools/list;
		# manifest-declared tools omit it (the manifest name is already what
		# the backend recognises).
		if tool_entry.has("_backend_name"):
			entry["_backend_name"] = str(tool_entry["_backend_name"])
		validated.append(entry)

	# Remove any previous registration for this plugin (idempotent re-register).
	# Emit tools_unregistered for the purged names so downstream listeners
	# (mcp_manager.tool_registry, tool_search_index) clean up — otherwise
	# orphan entries leak when manifest names differ from backend names.
	var stale_names: Array = _unregister_internal(plugin_id)
	if not stale_names.is_empty():
		tools_unregistered.emit(plugin_id, stale_names)

	# Commit to registry.
	_tools_by_plugin[plugin_id] = validated
	var registered_names: Array = []
	for entry in validated:
		var n: String = entry["name"]
		_plugin_by_tool[n] = plugin_id
		registered_names.append(n)

	print("[PluginToolRegistry] Registered %d tool(s) for plugin '%s'" % [
		validated.size(), plugin_id
	])

	if audit_log != null:
		audit_log.log_event(plugin_id, "tool_register", {"tools": registered_names})

	tools_registered.emit(plugin_id, registered_names)
	return {"ok": true, "registered": registered_names}


## Remove all tools registered under plugin_id.
## Safe to call even if the plugin has no registered tools.
func unregister_plugin_tools(plugin_id: String) -> void:
	var removed_names := _unregister_internal(plugin_id)
	if removed_names.is_empty():
		return

	print("[PluginToolRegistry] Unregistered %d tool(s) for plugin '%s'" % [
		removed_names.size(), plugin_id
	])

	if audit_log != null:
		audit_log.log_event(plugin_id, "tool_unregister", {"tools": removed_names})

	tools_unregistered.emit(plugin_id, removed_names)


## Panel-executor entries currently registered for plugin_id. Panel tools are
## INSTALLATION-owned (they run host-side and never need the subprocess), so
## subprocess lifecycle events must preserve them — bug 019f6d2dc767: backend
## discovery and plugin stop used to clobber them.
func get_panel_tool_entries(plugin_id: String) -> Array:
	var out: Array = []
	for entry in _tools_by_plugin.get(plugin_id, []):
		if entry is Dictionary and str(entry.get("executor", "backend")) == "panel":
			out.append(entry.duplicate(true))
	return out


## Re-register plugin_id's tools as (current panel entries + extra_entries).
## Empty combined set = full unregister. register_plugin_tools is an atomic
## replace, so this is the one safe way to change a plugin's backend tool set
## without dropping its manifest-declared panel tools.
func _reregister_preserving_panel(plugin_id: String, extra_entries: Array) -> Dictionary:
	var combined: Array = get_panel_tool_entries(plugin_id)
	for e in extra_entries:
		combined.append(e)
	if combined.is_empty():
		unregister_plugin_tools(plugin_id)
		return {"ok": true, "registered": []}
	return register_plugin_tools(plugin_id, combined)


# ---------------------------------------------------------------------------
# Queries
# ---------------------------------------------------------------------------

## Return all tool definitions registered by plugin_id.
## Returns an empty Array if the plugin has no registered tools.
func get_plugin_tools(plugin_id: String) -> Array:
	return _tools_by_plugin.get(plugin_id, []).duplicate(true)


## This registry is the sole writer of a tool's plugin provenance.
func tool_definition(tool_name: String) -> MCPToolDefinition:
	var entry: Dictionary = find_tool(tool_name)
	if entry.is_empty():
		return null
	var definition: Dictionary = entry.get("mcp_definition", {})
	var tool: MCPToolDefinition = MCPToolDefinition.from_dict(definition, "minerva")
	tool.tool_set = entry.get("tool_set", "")
	tool.plugin_id = _plugin_by_tool.get(tool_name, "")
	return tool


## Discovery reads installed manifests; it never starts an unavailable plugin.
func discovery_plugins() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	if plugin_manager == null:
		return result
	var database: Object = plugin_manager.get_db()
	var definitions: Array = database.call("get_all")
	for definition: PluginDefinition in definitions:
		result.append({"id": definition.id, "name": definition.name,
			"running": definition.state == PluginDefinition.State.RUNNING,
			"declared_tool_count": definition.tools.size(),
			"registered_tool_count": get_plugin_tools(definition.id).size()})
	return result


func stopped_tool_index() -> ToolSearchIndex:
	var index := ToolSearchIndex.new()
	if plugin_manager == null:
		return index
	var database: Object = plugin_manager.get_db()
	var definitions: Array = database.call("get_all")
	for definition: PluginDefinition in definitions:
		if definition.state == PluginDefinition.State.RUNNING:
			continue
		for entry: Dictionary in definition.tools:
			var membership: String = str(entry.get("tool_set", ""))
			if membership.is_empty():
				membership = definition.id
			index.register_tool(str(entry.get("name", "")), str(entry.get("description", "")), {},
				membership, definition.id, definition.name)
	return index


## Return all plugin tools across all plugins as a flat Array[Dictionary].
func get_all_plugin_tools() -> Array:
	var result: Array = []
	for plugin_id in _tools_by_plugin:
		for entry in _tools_by_plugin[plugin_id]:
			result.append(entry.duplicate(true))
	return result


## Find a plugin tool definition by exact name.
## Returns {} if not found.
func find_tool(tool_name: String) -> Dictionary:
	var plugin_id: String = _plugin_by_tool.get(tool_name, "")
	if plugin_id.is_empty():
		return {}
	for entry in _tools_by_plugin.get(plugin_id, []):
		if entry.get("name") == tool_name:
			return entry.duplicate(true)
	return {}


## The registered name of plugin `plugin_id`'s tool that its backend calls
## `backend_name` (a discovered tool's name may carry a prefix the backend's
## does not), or "" when the plugin registers no such tool.
func tool_for(plugin_id: String, backend_name: String) -> String:
	for entry: Dictionary in _tools_by_plugin.get(plugin_id, []):
		if str(entry.get("_backend_name", entry.get("name", ""))) == backend_name:
			return str(entry.get("name", ""))
	return ""


## Return true if tool_name is a plugin-registered tool (not a built-in).
func is_plugin_tool(tool_name: String) -> bool:
	return _plugin_by_tool.has(tool_name)


## Return the plugin_id that owns tool_name, or "" if not a plugin tool.
func get_tool_owner(tool_name: String) -> String:
	return _plugin_by_tool.get(tool_name, "")


## Return the total number of plugin tools across all plugins.
func get_tool_count() -> int:
	var count := 0
	for plugin_id in _tools_by_plugin:
		count += _tools_by_plugin[plugin_id].size()
	return count


# ---------------------------------------------------------------------------
# Tool call dispatch
# ---------------------------------------------------------------------------

## Dispatch a tool call to the owning plugin.
##
## Flow:
##   1. Look up which plugin owns the tool.
##   2. Verify the plugin is currently RUNNING via PluginManager.
##   3. Check policy via PluginPolicy (deny-by-default for unknown capabilities;
##      for simple tool dispatch we check "tool_call" capability).
##   4. Forward the call to the plugin's MCPServerConnection.call_tool().
##   5. Log the call outcome in PluginAuditLog.
##
## Returns the result Dictionary from the plugin, or a structured error from
## PluginErrors if any pre-flight check fails.
##
## NOTE: This method is async (uses await internally). The caller inside
## MinervaMCPServer._execute_tool_impl() must use "return await".
func handle_tool_call(tool_name: String, args: Dictionary, context: ExecutionContext = null) -> Dictionary:
	var outcome = await handle_tool_call_outcome(tool_name, args, context)
	return outcome.application


func handle_tool_call_outcome(tool_name: String, args: Dictionary,
		context: ExecutionContext = null, write_binding: Dictionary = {}):
	if context == null:
		context = ExecutionContext.create("plugin_tool")
	context = context.for_provider(str(_plugin_by_tool.get(tool_name, "")))
	var holder := {}
	var gate: Dictionary = await context.run(
		_capture_outcome.bind(tool_name, args, context, holder, write_binding))
	if holder.has("outcome"):
		return holder.outcome
	return ToolCallOutcome.from_error(gate)


func _capture_outcome(tool_name: String, args: Dictionary, context: ExecutionContext,
		holder: Dictionary, write_binding: Dictionary = {}) -> Dictionary:
	holder["outcome"] = await _handle_tool_outcome_with_context(tool_name, args, context, write_binding)
	return {"ok": true}


## These owners could not publish a valid result; tool application refusals stay live.
func _terminal_failure(context: ExecutionContext, message: String, code: String = "") -> ToolCallOutcome:
	var outcome: ToolCallOutcome = ToolCallOutcome.failure(message, code)
	outcome.application = context.fail(outcome.application)
	return outcome


func _handle_tool_with_context(tool_name: String, args: Dictionary, context: ExecutionContext) -> Dictionary:
	var outcome = await _handle_tool_outcome_with_context(tool_name, args, context)
	return outcome.application


# `write_binding` (MinervaMCPServer.call_tool) goes to the backend tool guard
# with this call only.
func _handle_tool_outcome_with_context(tool_name: String, args: Dictionary,
		context: ExecutionContext, write_binding: Dictionary = {}):
	# --- Step 1: resolve owning plugin ---
	var plugin_id: String = _plugin_by_tool.get(tool_name, "")
	if plugin_id.is_empty():
		return ToolCallOutcome.from_error(PluginErrors.tool_not_found("", tool_name))
	var registered_entry: Dictionary = _find_registered_entry(plugin_id, tool_name)

	# --- Step 1.5: panel-executed tools (executor == "panel") ---
	# Panel tools run inside the plugin's live scene or HTML panel; the
	# plugin subprocess is irrelevant, so the RUNNING check below is skipped
	# (DCR 019f6c3d0e3d contract §2 — this also removes the backend-stopped
	# failure mode for these tools).
	if _get_tool_executor(plugin_id, tool_name) == "panel":
		if plugin_id == "graphics" and tool_name in ["minerva_graphics_generate", "minerva_graphics_generate_iterative"] \
				and plugin_manager != null and not plugin_manager.get_plugin_status(plugin_id).get("ready", false):
			var original := _prepare_panel_target(plugin_id, tool_name, args)
			if not original.get("ok", false):
				var error_result: Dictionary = original.error_result
				return ToolCallOutcome.from_error(error_result)
			var started := await SingletonObject.ensure_graphics_running()
			if context.is_stopped():
				return ToolCallOutcome.from_error(context.stopped_result())
			if not started.get("ok", false):
				return ToolCallOutcome.failure(str(started.get("error", "Graphics could not start.")), "graphics_start_failed")
			var current := _prepare_panel_target(plugin_id, tool_name, args)
			var target: Variant = original.get("panel", original.get("webview"))
			if not current.get("ok", false) or not is_instance_valid(target) \
					or not is_same(current.get("panel", current.get("webview")), target):
				return ToolCallOutcome.failure("The Graphics tab changed during startup.", "graphics_tab_changed")
			registered_entry = _find_registered_entry(plugin_id, tool_name)
		return await _handle_panel_tool_outcome(plugin_id, tool_name, args, context,
			registered_entry)

	# --- Step 2: verify plugin is running ---
	if plugin_manager == null:
		push_error("[PluginToolRegistry] plugin_manager is not set")
		return ToolCallOutcome.from_error(PluginErrors.plugin_not_running(plugin_id))

	var status := plugin_manager.get_plugin_status(plugin_id)
	if status.get("error"):
		return ToolCallOutcome.from_error(PluginErrors.plugin_not_running(plugin_id))

	if not status.get("running", false):
		return ToolCallOutcome.from_error(PluginErrors.plugin_not_running(plugin_id))

	# --- Step 3: policy check ---
	# Plugin tools are callable if the plugin is running. Host capability checks
	# happen in CapabilityBroker when the plugin tries to USE a host capability,
	# not here at the tool dispatch boundary.
	if audit_log != null:
		audit_log.log_event(plugin_id, "policy_allow", {
			"tool": tool_name,
			"reason": "plugin running, tool dispatch allowed",
		})

	# --- Step 4: get connection and forward ---
	var conn: MCPServerConnection = plugin_manager.get_connection(plugin_id)
	if conn == null:
		push_error("[PluginToolRegistry] No connection for running plugin '%s'" % plugin_id)
		return ToolCallOutcome.from_error(PluginErrors.plugin_not_running(plugin_id))

	if audit_log != null:
		audit_log.log_event(plugin_id, "tool_call_dispatched", {
			"tool": tool_name,
			"args_keys": args.keys(),
		})

	# Resolve the backend name: backend-discovered tools may have a different
	# name on the wire (the short name the backend registered, before auto-prefix
	# was applied). Look it up from the stored "_backend_name" field. If absent
	# (manifest-declared tools always use the exact name), use tool_name as-is.
	var dispatch_name := tool_name
	var backend_name: String = registered_entry.get("_backend_name", "")
	if not backend_name.is_empty():
		dispatch_name = backend_name
	var native_definition: Dictionary = registered_entry.get("mcp_definition", {})
	var input_schema: Variant = native_definition.get("inputSchema",
		registered_entry.get("input_schema", {}))
	args = _normalize_integer_arguments(input_schema, args)
	var input_check: Dictionary = await ToolSchemaRuntime.validate(input_schema, args)
	if plugin_manager.get_connection(plugin_id) != conn:
		return _terminal_failure(context, "Plugin connection changed during input validation")
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	if not input_check.get("ok", false):
		return ToolCallOutcome.from_error(ToolSchemaRuntime.input_failure(input_schema,
			input_check, "Plugin tool arguments do not match its native MCP schema"))
	var refused: String
	if write_binding.is_empty():
		refused = await plugin_manager.check_backend_tool(plugin_id, dispatch_name, args, "agent")
	else:
		refused = await plugin_manager.check_backend_tool(plugin_id, dispatch_name, args, "agent", write_binding)
	if plugin_manager.get_connection(plugin_id) != conn:
		return _terminal_failure(context, "Plugin connection changed while the host checked the call")
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	if not refused.is_empty():
		return ToolCallOutcome.failure(refused, "refused_by_host")

	context.begin_dispatch()
	var outcome = await conn.call_tool_outcome_with_context(dispatch_name, args, context)
	plugin_manager.backend_tool_called.emit(plugin_id, dispatch_name)
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	if plugin_manager.get_connection(plugin_id) != conn:
		return _terminal_failure(context, "Plugin connection changed during tool execution")
	var result: Dictionary = outcome.application
	if outcome.envelope != null and outcome.envelope.result_type == "complete" \
			and not outcome.envelope.original_result.get("isError", false) \
			and outcome.wire_authoritative \
			and native_definition.has("outputSchema"):
		if not outcome.envelope.original_result.has("structuredContent"):
			outcome.application = _terminal_failure(context,
				"Plugin result omitted structuredContent required by outputSchema",
				"invalid_result").application
			outcome.wire_authoritative = false
			return outcome
		var output_check: Dictionary = await ToolSchemaRuntime.validate(
			native_definition.outputSchema, outcome.envelope.original_result.structuredContent)
		if plugin_manager.get_connection(plugin_id) != conn:
			return _terminal_failure(context, "Plugin connection changed during output validation")
		if context.is_stopped():
			return ToolCallOutcome.from_error(context.stopped_result())
		if not output_check.get("ok", false):
			outcome.application = _terminal_failure(context,
				"Plugin result does not match its MCP outputSchema",
				str(output_check.get("error", {}).get("code", "invalid_result"))).application
			outcome.wire_authoritative = false
			return outcome

	if audit_log != null:
		var succeeded := not result.has("error")
		audit_log.log_event(plugin_id, "tool_call_result", {
			"tool": tool_name,
			"success": succeeded,
		})

	# --- Step 5: process brokered capability requests ---
	# If the plugin's response includes "capability_requests", dispatch each
	# through the CapabilityBroker. This lets plugins request host actions
	# (e.g. notes.create) as part of their tool response.
	if outcome.envelope == null or outcome.envelope.result_type != "complete" \
			or not result.get("success", not result.has("error")):
		return outcome
	# Result-embedded capability requests belong only to the initialized legacy
	# plugin lane. Modern peers use the separate negotiated control channel.
	if conn.protocol_profile.era != Profile.Era.INITIALIZED_LEGACY:
		return outcome
	var before_capabilities := result.duplicate(true)
	result = await _process_capability_requests(plugin_id, tool_name, result, context, conn)
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	if plugin_manager.get_connection(plugin_id) != conn:
		return ToolCallOutcome.failure("Plugin connection changed during capability processing")
	outcome.application = result
	if result != before_capabilities:
		outcome.wire_authoritative = false

	# --- Step 6: drain stderr to Minerva's error display ---
	# Plugin stderr is diagnostic output, not tool results. Route it to
	# Minerva's toast system only when its manifest opts into stderr logging.
	# BUT apply rate limiting to prevent log spam from flooding the UI.
	var stderr_output := _drain_plugin_stderr(plugin_id)
	if not stderr_output.is_empty():
		# Always log to audit
		if audit_log != null:
			audit_log.log_event(plugin_id, "stderr", {"output": stderr_output})
		# Only toast if stderr contains ERROR or WARNING (not routine INFO logs)
		var has_error := stderr_output.contains("ERROR") or stderr_output.contains("CRITICAL")
		var has_warning := stderr_output.contains("WARNING") or stderr_output.contains("WARN")
		if has_error or has_warning:
			# Check if we can show a toast for this plugin
			if _check_stderr_toast_rate_limit(plugin_id):
				var so = Engine.get_main_loop().root.get_node_or_null("SingletonObject") if Engine.get_main_loop() else null
				if so and so.has_method("create_toast_notification"):
					var toast_type: int = 2 if has_error else 1  # ERROR=2, WARNING=1
					so.create_toast_notification("[Plugin:%s] %s" % [plugin_id, stderr_output], toast_type)
			else:
				# Toast rate limit exceeded — logged to audit but not shown to user
				if audit_log != null:
					audit_log.log_event(plugin_id, "stderr_toast_dropped", {
						"reason": "rate_limit_exceeded",
						"output_preview": stderr_output.left(100)
					})

	return outcome


# ---------------------------------------------------------------------------
# Panel-executed tool dispatch (executor == "panel", DCR 019f6c3d0e3d)
# ---------------------------------------------------------------------------

## Path to AnnotationHostRegistry — loaded lazily (never preloaded) so this
## file's parse chain stays independent of the annotation substrate.
const _ANNOTATION_HOST_REGISTRY_PATH := "res://Scripts/Services/Annotations/AnnotationHostRegistry.gd"


## Return the executor for a registered tool: "panel" or "backend".
## Unknown tools resolve to "backend" (the caller has already validated
## ownership via _plugin_by_tool, so this is just a field read).
func _get_tool_executor(plugin_id: String, tool_name: String) -> String:
	var entry := _find_registered_entry(plugin_id, tool_name)
	if not entry.is_empty():
		return str(entry.get("executor", "backend"))
	return "backend"


func _find_registered_entry(plugin_id: String, tool_name: String) -> Dictionary:
	for entry: Dictionary in _tools_by_plugin.get(plugin_id, []):
		if entry.get("name") == tool_name:
			return entry
	return {}


## Resolve the PluginScenePanelBroker: explicit injection first (tests,
## future wiring), then the SingletonObject autoload's
## `plugin_scene_panel_broker` property (production — same duck-typed lookup
## PluginScenePanelHost._get_broker uses). Returns null when unavailable.
func _resolve_scene_panel_broker():
	if scene_panel_broker != null:
		return scene_panel_broker
	var loop := Engine.get_main_loop()
	if not (loop is SceneTree):
		return null
	var root: Node = (loop as SceneTree).root
	if root == null:
		return null
	var so: Node = root.get_node_or_null("SingletonObject")
	if so == null:
		return null
	if "plugin_scene_panel_broker" in so:
		return so.get("plugin_scene_panel_broker")
	return null


## Lazily load AnnotationHostRegistry's script for its static methods.
## Returns null if the script is missing (annotation substrate absent).
func _annotation_host_registry():
	if not ResourceLoader.exists(_ANNOTATION_HOST_REGISTRY_PATH):
		return null
	return load(_ANNOTATION_HOST_REGISTRY_PATH)


func _open_panel_editors() -> Array[Editor]:
	if open_editors.is_valid():
		var editors: Array[Editor] = open_editors.call()
		return editors
	var pane: EditorPane = SingletonObject.editor_pane
	if is_instance_valid(pane):
		return pane.get_open_editors()
	var empty: Array[Editor] = []
	return empty


func _eligible_panel_views(plugin_id: String, tool_name: String) -> Array[Dictionary]:
	var candidates: Array[Dictionary] = []
	var broker: Object = _resolve_scene_panel_broker()
	for editor: Editor in _open_panel_editors():
		if not is_instance_valid(editor) or editor.is_queued_for_deletion():
			continue
		if editor.type == Editor.Type.PLUGIN_SCENE:
			var panel := editor.plugin_scene_root
			if editor.plugin_id != plugin_id or not is_instance_valid(panel) \
					or not (panel.has_method("handle_tool_with_context") or panel.has_method("handle_tool")):
				continue
			if plugin_id == "graphics" and not editor.has_live_graphics_panel():
				continue
			var resolved := PanelServices.resolve(editor.plugin_panel_key, broker, [], true)
			if not resolved.ok or resolved.panel != panel or resolved.plugin_id != plugin_id:
				continue
		else:
			var webview: CefWebViewEditor = editor.webview_editor
			if not is_instance_valid(webview) or not webview.can_target_panel_tool(plugin_id, tool_name):
				continue
		candidates.append({"name": editor.tab_title, "view_id": DocumentIdentity.handle(editor, "view")})
	return candidates


func _prepare_panel_target(plugin_id: String, tool_name: String, args: Dictionary) -> Dictionary:
	var has_name := not str(args.get("editor_name", "")).is_empty()
	var has_id := not str(args.get("view_id", "")).is_empty() or not str(args.get("document_id", "")).is_empty()
	if not has_name and not has_id:
		var candidates := _eligible_panel_views(plugin_id, tool_name)
		if candidates.size() != 1:
			return {"ok": false, "error_result": PluginErrors.editor_name_required(plugin_id, tool_name, candidates)}
		var inferred := args.duplicate()
		inferred.erase("editor_name")
		inferred["view_id"] = candidates[0].view_id
		return _prepare_located_panel_call(plugin_id, tool_name, inferred)
	if not has_name or not has_id:
		return _prepare_located_panel_call(plugin_id, tool_name, args)

	var ids := args.duplicate()
	ids.erase("editor_name")
	var by_id := _prepare_located_panel_call(plugin_id, tool_name, ids)
	if not by_id.get("ok", false):
		return by_id
	if str(args["editor_name"]) == by_id.get("tab_title", ""):
		return by_id
	var named := args.duplicate()
	named.erase("view_id")
	named.erase("document_id")
	var by_name := _prepare_located_panel_call(plugin_id, tool_name, named)
	if not by_name.get("ok", false):
		return by_name
	var selected: Variant = by_id.get("webview", by_id.get("panel"))
	var named_panel: Variant = by_name.get("webview", by_name.get("panel"))
	if is_same(selected, named_panel):
		return by_id
	return {"ok": false, "error_result": {"success": false, "error_code": "panel_locator_mismatch",
		"error": "The editor name and handle identify different tabs."}}


## Dispatch a panel-executed tool to the live scene panel named by
## args.editor_name. All failures are PluginErrors-structured dictionaries;
## a successful panel return Dictionary passes through VERBATIM.
##
## Resolution order (contract §2.2):
##   1. Scene-panel broker registry (panel_name == editor tab name).
##   2. Duck-typed fallback: AnnotationHostRegistry.get_host(editor_name)
##      → host.get_panel() when the host exposes it.
##
## Ownership (contract §2.3): the resolved panel must belong to the calling
## tool's plugin. Established via broker.get_panel_owner, falling back to a
## duck-typed `plugin_id` property on the panel itself (fallback-resolved
## panels the broker doesn't know). Undeterminable ownership is a DENY —
## fail-safe, a tool must never execute against another plugin's panel.
func _prepare_panel_call(plugin_id: String, tool_name: String,
		arguments: Dictionary) -> Dictionary:
	var args := arguments
	var tab_title := ""
	var by_handle := not str(arguments.get("document_id", "")).is_empty() \
		or not str(arguments.get("view_id", "")).is_empty()
	if arguments.has("document_id") or arguments.has("view_id"):
		# The native schema and handler receive the canonical editor name only.
		args = arguments.duplicate(true)
		args.erase("document_id")
		args.erase("view_id")
	if by_handle:
		if not str(args.get("editor_name", "")).is_empty():
			return {"ok": false, "error_result": {
				"error": "use document_id/view_id or editor_name, not both"}}
		var located := DocumentIdentity.resolve(arguments, _open_panel_editors(), _resolve_scene_panel_broker(), plugin_id)
		if not located.ok:
			return {"ok": false, "error_result": located}
		args["editor_name"] = str(located.editor.plugin_panel_key)
		tab_title = str(located.editor.tab_title)
	var editor_name := str(args.get("editor_name", ""))
	if editor_name.is_empty():
		return {"ok": false, "error_result":
			PluginErrors.editor_name_required(plugin_id, tool_name)}
	var graphics_editors: Array[Editor] = []
	if plugin_id == "graphics" and SingletonObject.editor_pane != null:
		graphics_editors = SingletonObject.editor_pane.get_open_editors()
		var exact: Array[Editor] = []
		for editor: Editor in graphics_editors:
			if editor.is_graphics_panel() and editor.plugin_panel_key == editor_name:
				exact = [editor]
				break
			if editor.tab_title == editor_name:
				exact.append(editor)
		if exact.size() > 1:
			return {"ok": false, "error_result": {"success": false, "error_code": "ambiguous_document_view",
				"error": "Several editor tabs share this title. Use view_id from minerva_list_editors."}}
		if not exact.is_empty():
			if not exact[0].has_live_graphics_panel():
				return {"ok": false, "error_result": {"success": false, "error_code": "graphics_tab_unavailable",
					"error": "Open a live Graphics tab. Choose Retry if the saved tab is unavailable."}}
			editor_name = exact[0].plugin_panel_key
	var broker = _resolve_scene_panel_broker()
	var resolved := PanelServices.resolve(editor_name, broker, [], true)
	if not resolved.ok or resolved.panel == null:
		return {"ok": false, "error_result":
			PluginErrors.editor_not_found(plugin_id, editor_name, resolved.get("known", []),
				resolved.get("dead", []))}
	var panel: Object = resolved.panel
	var broker_bound: bool = resolved.broker_bound
	var owner_id: String = resolved.plugin_id
	if owner_id != plugin_id:
		return {"ok": false, "error_result":
			PluginErrors.panel_not_owned(plugin_id, editor_name, owner_id)}
	var prepared := {"ok": true, "args": args, "editor_name": editor_name, "tab_title": tab_title,
		"broker": broker, "broker_bound": broker_bound, "panel": panel}
	if plugin_id != "graphics":
		return prepared
	for editor: Editor in graphics_editors:
		if editor.has_live_graphics_panel() and editor.plugin_scene_root == panel:
			prepared["graphics_editor"] = editor
			prepared["editor_name"] = editor.plugin_panel_key
			return prepared
	return {"ok": false, "error_result": {"success": false, "error_code": "graphics_tab_unavailable",
		"error": "Open a live Graphics tab. Choose Retry if the saved tab is unavailable."}}


func _panel_call_is_current(plugin_id: String, tool_name: String,
		registered_entry: Dictionary, prepared: Dictionary) -> bool:
	if _plugin_by_tool.get(tool_name, "") != plugin_id \
			or not is_same(_find_registered_entry(plugin_id, tool_name), registered_entry):
		return false
	if prepared.has("webview"):
		return _html_panel_view_error(plugin_id, prepared).is_empty()
	var panel: Object = prepared.panel
	if panel == null or not is_instance_valid(panel) \
			or _resolve_scene_panel_broker() != prepared.broker:
		return false
	if plugin_id == "graphics":
		var editor: Editor = prepared.get("graphics_editor")
		if not is_instance_valid(editor) or not editor.has_live_graphics_panel() or editor.plugin_scene_root != panel:
			return false
	var broker = prepared.broker
	if prepared.broker_bound:
		if broker == null or not broker.has_method("get_panel_for_editor"):
			return false
		return broker.get_panel_for_editor(prepared.editor_name) == panel \
			and (not broker.has_method("get_panel_owner") \
			or str(broker.get_panel_owner(prepared.editor_name)) == plugin_id)
	var registry = _annotation_host_registry()
	if registry == null:
		return false
	var host = registry.get_host(prepared.editor_name)
	if host == null or not host.has_method("get_panel") or host.get_panel() != panel:
		return false
	return "plugin_id" in panel and str(panel.get("plugin_id")) == plugin_id


## Restore integer wire values lost when Godot parses JSON numbers as floats.
static func _normalize_integer_arguments(schema: Variant, value: Variant) -> Variant:
	if not schema is Dictionary:
		return value
	var definition: Dictionary = schema
	var declared_type: Variant = definition.get("type", "")
	var integer_type: bool = false
	if declared_type is String:
		var type_name: String = declared_type
		integer_type = type_name == "integer"
	elif declared_type is Array:
		var types: Array = declared_type
		integer_type = types.has("integer")
	if integer_type and value is float:
		var number: float = value
		if is_finite(number) and floor(number) == number \
				and number >= -9223372036854775808.0 and number < 9223372036854775808.0:
			return int(number)
	if value is Dictionary:
		var source: Dictionary = value
		var normalized: Dictionary = source.duplicate()
		var properties: Dictionary = definition.get("properties", {})
		for key: String in properties:
			if normalized.has(key):
				normalized[key] = _normalize_integer_arguments(properties[key], normalized[key])
		return normalized
	if value is Array:
		var source: Array = value
		var normalized: Array = source.duplicate()
		for i: int in range(normalized.size()):
			normalized[i] = _normalize_integer_arguments(definition.get("items", {}), normalized[i])
		return normalized
	return value


func _prepare_html_panel_call(plugin_id: String, args: Dictionary) -> Dictionary:
	var editors := _open_panel_editors()
	var broker: Object = _resolve_scene_panel_broker()
	var located := DocumentIdentity.resolve_html_panel(args, editors, broker)
	if not located.has("editor"):
		return located
	var editor: Editor = located.editor
	var webview: CefWebViewEditor = editor.webview_editor
	if webview.plugin_id != plugin_id:
		return {"error_result": PluginErrors.panel_not_owned(plugin_id, editor.tab_title, webview.plugin_id)}
	var generation := webview.panel_tool_generation(plugin_id)
	if generation < 0:
		return {"error_result": {"success": false, "error_code": "panel_tool_unavailable",
			"error_message": "Wait for the plugin's HTML panel to load. After a plugin reload, close and reopen it."}}
	var dispatch_args := args.duplicate(true)
	dispatch_args.erase("document_id")
	dispatch_args.erase("view_id")
	dispatch_args["editor_name"] = editor.tab_title
	return {"ok": true, "args": dispatch_args, "webview": webview, "generation": generation,
		"tab_title": editor.tab_title}


func _html_panel_view_error(plugin_id: String, prepared: Dictionary) -> Dictionary:
	if not prepared.has("webview"):
		return {}
	# The tab can be freed while schema validation is suspended. Check the
	# raw reference before assigning it to the typed variable.
	var candidate: Variant = prepared.webview
	if not is_instance_valid(candidate):
		return CefWebViewEditor.retired_panel_tool(true)
	var view: CefWebViewEditor = candidate
	var generation: int = prepared.generation
	return view.panel_tool_view_error(plugin_id, generation)


func _panel_call_change(plugin_id: String, tool_name: String, registered_entry: Dictionary,
		prepared: Dictionary, context: ExecutionContext, stage: String) -> ToolCallOutcome:
	if _panel_call_is_current(plugin_id, tool_name, registered_entry, prepared):
		return null
	var view_error := _html_panel_view_error(plugin_id, prepared)
	if not view_error.is_empty():
		return ToolCallOutcome.from_error(view_error)
	return _terminal_failure(context, "Panel tool registration changed during " + stage)


func _prepare_located_panel_call(plugin_id: String, tool_name: String, args: Dictionary) -> Dictionary:
	var prepared := _prepare_html_panel_call(plugin_id, args)
	if prepared.is_empty():
		return _prepare_panel_call(plugin_id, tool_name, args)
	elif not str(args.get("editor_name", "")).is_empty():
		# The scene resolver also accepts aliases such as a manifest name
		# or file path. Keep an existing owned match ahead of an HTML title.
		var scene := _prepare_panel_call(plugin_id, tool_name, args)
		if scene.get("ok", false):
			return scene
	return prepared


func _handle_panel_tool_outcome(plugin_id: String, tool_name: String, args: Dictionary,
		context: ExecutionContext, registered_entry: Dictionary):
	var prepared := _prepare_panel_target(plugin_id, tool_name, args)
	if not prepared.get("ok", false):
		return ToolCallOutcome.from_error(prepared.error_result)
	var native_definition: Dictionary = registered_entry.get("mcp_definition", {})
	var input_schema: Variant = native_definition.get("inputSchema",
		registered_entry.get("input_schema", {}))
	prepared.args = _normalize_integer_arguments(input_schema, prepared.args)
	var input_check: Dictionary = await ToolSchemaRuntime.validate(
		input_schema, prepared.args)
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	var change := _panel_call_change(plugin_id, tool_name, registered_entry, prepared, context, "input validation")
	if change != null:
		return change
	if not input_check.get("ok", false):
		return ToolCallOutcome.from_error(ToolSchemaRuntime.input_failure(input_schema,
			input_check, "Plugin tool arguments do not match its native MCP schema"))
	var iterative: bool = plugin_id == "graphics" and tool_name == "minerva_graphics_generate_iterative"
	var dispatch_args: Dictionary = prepared.args
	if iterative:
		dispatch_args = dispatch_args.duplicate()
	var application: Dictionary
	if prepared.has("webview"):
		var webview: CefWebViewEditor = prepared.webview
		var generation: int = prepared.generation
		_audit_panel_dispatch(plugin_id, tool_name, dispatch_args)
		application = await webview.request_panel_tool(plugin_id, tool_name, dispatch_args, generation, context)
		var worked: bool = application.get("success", not application.has("error") and not application.has("error_code")) == true
		_audit_panel_result(plugin_id, tool_name, worked, str(application.get("error_code", "")))
		# Closing or replacing a page is the cause of this completed request.
		# Preserve that result after the view has been invalidated.
		if application.get("error_code") in ["panel_tool_closed", "panel_tool_reloaded"]:
			return ToolCallOutcome.from_error(application)
	else:
		var dispatch := _dispatch_prepared_panel_tool.bind(plugin_id,
			tool_name, dispatch_args, prepared.panel, prepared.editor_name, context)
		if iterative:
			var still_current := _panel_call_is_current.bind(plugin_id, tool_name, registered_entry, prepared)
			application = await _dispatch_graphics_iteration(dispatch_args, context, dispatch, still_current)
		else:
			application = await dispatch.call()
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	change = _panel_call_change(plugin_id, tool_name, registered_entry, prepared, context, "execution")
	if change != null:
		return change
	var outcome = ToolCallOutcome.new()
	outcome.application = application
	outcome.wire_authoritative = false
	var succeeded: bool = application.get("success", application.get("allowed",
		not (application.has("error") or application.has("error_code") \
		or not str(application.get("error_message", "")).is_empty()))) == true
	if not succeeded or not native_definition.has("outputSchema"):
		return outcome
	var adapted: Dictionary = NativeWireAdapter.adapt(application)
	if not adapted.get("ok", false):
		return _terminal_failure(context, str(adapted.get("error",
			"Panel tool result is not MCP wire-safe")), "invalid_result")
	var output_check: Dictionary = await ToolSchemaRuntime.validate(
		native_definition.outputSchema, adapted.value)
	if context.is_stopped():
		return ToolCallOutcome.from_error(context.stopped_result())
	change = _panel_call_change(plugin_id, tool_name, registered_entry, prepared, context, "output validation")
	if change != null:
		return change
	if not output_check.get("ok", false):
		return _terminal_failure(context,
			"Plugin result does not match its MCP outputSchema",
			str(output_check.get("error", {}).get("code", "invalid_result")))
	outcome.validated_structured_content = adapted.value
	return outcome


## Keep the limit and the next-chat attachment local to the Graphics tool.
func _dispatch_graphics_iteration(args: Dictionary, context: ExecutionContext,
		dispatch: Callable, still_current: Callable) -> Dictionary:
	var manager: MCPManager = SingletonObject.mcp_manager
	if manager == null or manager.minerva_server == null:
		return {"success": false, "error": "Graphics iteration tracking is unavailable."}
	var server: MinervaMCPServer = manager.minerva_server
	var limit: int = SingletonObject.max_image_iterations
	var admission := {"iteration": 0, "epoch": 0}
	# The panel validates the action and inputs before asking to start a paid job.
	args["_graphics_iteration_admission"] = func() -> Dictionary:
		if context.is_stopped():
			return context.stopped_result()
		var attempt := server.consume_session_iterative_attempt(5 * 60 * 1000)
		if attempt > limit:
			server.reset_session_iterative_attempts()
			return {"success": false, "iteration": attempt, "max_iterations": limit,
				"error": "Maximum iterations (%d) reached for this session. Creating new editors will NOT bypass this limit. You must accept the current result or ask the user to increase the limit in settings." % limit}
		admission.iteration = attempt
		admission.epoch = server.session_iterative_epoch
		return {}

	var chats := SingletonObject.Chats
	var history: ServiceHistory = null
	if context.origin == "internal" and not context.caller_chat_id.is_empty() and is_instance_valid(chats):
		history = chats.find_chat_by_id(context.caller_chat_id)
	var turn_token := history.request_turn_token if history != null else -1
	var result: Dictionary = await dispatch.call()
	var image_value: Variant = result.get("_graphics_picture")
	var picture: Image = image_value if image_value is Image else null
	result.erase("_graphics_picture")
	var iteration: int = admission.iteration
	if iteration == 0:
		return result
	if result.get("error_code") in ["busy", "plugin_not_running"]:
		var epoch: int = admission.epoch
		server.return_unused_iterative_attempt(epoch)
		return result
	result["iteration"] = iteration
	result["max_iterations"] = limit
	result["image_visible"] = false
	if not result.get("success", false) or context.is_stopped() or not still_current.call():
		return result
	result["message"] = "Image generation complete (iteration %d/%d). The picture is in the Graphics tab." % [iteration, limit]
	if picture == null or picture.is_empty() or history == null or history.provider == null \
			or not is_instance_valid(chats) or chats.find_chat_by_id(context.caller_chat_id) != history \
			or SingletonObject.is_cancelled(context.caller_chat_id):
		return result
	var turn := chats._turn_report(history, turn_token)
	if turn == null or turn.tool_loop_tracker != context.loop_tracker:
		return result
	var note := Note.create_image_note("Graphics iteration", picture, "", "", false)
	var wrapped_notes := NotesContainer.wrap_notes(history.provider, [note])
	NotesContainer._free_stand_in(note)
	var wrapped: Variant = wrapped_notes.front() if not wrapped_notes.is_empty() else null
	var wrapped_fields: Dictionary = wrapped if wrapped is Dictionary else {}
	if wrapped is Image or not wrapped_fields.is_empty():
		turn.graphics_pictures.append(wrapped)
		result["image_visible"] = true
		var guidance := "This is the final iteration." if iteration == limit else "Refine the prompt if needed."
		result["message"] += " Evaluate the attached picture against: %s. %s" % [args.get("criteria", ""), guidance]
	return result


func _audit_panel_dispatch(plugin_id: String, tool_name: String, args: Dictionary) -> void:
	if audit_log != null:
		audit_log.log_event(plugin_id, "policy_allow", {
			"tool": tool_name,
			"reason": "plugin installed, panel tool dispatch allowed",
			"executor": "panel",
		})
		audit_log.log_event(plugin_id, "tool_call_dispatched", {
			"tool": tool_name,
			"args_keys": args.keys(),
			"executor": "panel",
		})


func _audit_panel_result(plugin_id: String, tool_name: String, success: bool, error_code: String = "") -> void:
	if audit_log == null:
		return
	var detail := {"tool": tool_name, "success": success, "executor": "panel"}
	if not error_code.is_empty():
		detail["error_code"] = error_code
	audit_log.log_event(plugin_id, "tool_call_result", detail)


func _dispatch_prepared_panel_tool(plugin_id: String, tool_name: String, args: Dictionary,
		panel: Object, editor_name: String, context: ExecutionContext) -> Dictionary:
	_audit_panel_dispatch(plugin_id, tool_name, args)
	# --- Execute (duck-typed, async-capable) ---
	if not panel.has_method("handle_tool_with_context") and not panel.has_method("handle_tool"):
		_audit_panel_result(plugin_id, tool_name, false, PluginErrors.CODE_PANEL_NO_HANDLER)
		return PluginErrors.panel_no_handler(plugin_id, editor_name)

	var result: Variant
	if panel.has_method("handle_tool_with_context"):
		result = await panel.call("handle_tool_with_context", tool_name, args, context)
	else:
		result = await panel.handle_tool(tool_name, args)

	if not (result is Dictionary) or (result as Dictionary).is_empty():
		_audit_panel_result(plugin_id, tool_name, false, PluginErrors.CODE_TOOL_UNHANDLED)
		return PluginErrors.tool_unhandled(plugin_id, tool_name, editor_name)

	var result_dict: Dictionary = result
	_audit_panel_result(plugin_id, tool_name, not result_dict.has("error"))

	# Contract §2.4: the plugin's Dictionary is the tool result verbatim —
	# plugins own their envelopes. No capability-request post-processing and
	# no stderr drain: both are subprocess concerns.
	return result_dict


# ---------------------------------------------------------------------------
# Brokered capability request processing
# ---------------------------------------------------------------------------

## Process capability_requests embedded in a plugin tool result.
## The plugin returns JSON like:
##   {"content": [{"type":"text","text":"..."}], "capability_requests": [
##     {"capability": "notes.create", "args": {"title": "...", "content": "..."}}
##   ]}
## Minerva dispatches each through CapabilityBroker (policy-checked) and appends
## the outcomes to the result.
func _process_capability_requests(plugin_id: String, tool_name: String, result: Dictionary,
		context: ExecutionContext = null, expected_connection = null) -> Dictionary:
	if capability_broker == null:
		return result

	# The tool result from MCP has content nested — extract capability_requests
	# from the inner text payload if present.
	var cap_requests: Array = []

	# The result adapter has already validated and unwrapped JSON text. Never
	# parse the protocol content again at this privileged capability boundary.
	if result.get("capability_requests") is Array:
		cap_requests = result["capability_requests"]

	if cap_requests.is_empty():
		return result

	# Dispatch each capability request through the broker
	var broker_results: Array = []
	for req in cap_requests:
		if context != null and context.is_stopped():
			return context.stopped_result()
		if expected_connection != null \
				and (plugin_manager == null \
				or plugin_manager.get_connection(plugin_id) != expected_connection):
			return ToolCallOutcome.failure("Plugin connection changed during capability processing").application
		if not req is Dictionary:
			continue
		var capability: String = str(req.get("capability", ""))
		var args_value: Variant = req.get("args", {})
		if not args_value is Dictionary:
			continue
		var cap_args: Dictionary = args_value

		if audit_log != null:
			audit_log.log_event(plugin_id, "capability_request", {
				"tool": tool_name,
				"capability": capability,
			})

		var broker_result: Dictionary = await capability_broker.dispatch(plugin_id, capability, cap_args, context)
		if expected_connection != null and plugin_manager.get_connection(plugin_id) != expected_connection:
			return ToolCallOutcome.failure("Plugin connection changed during capability processing").application
		broker_results.append({
			"capability": capability,
			"result": broker_result,
		})

		if audit_log != null:
			audit_log.log_event(plugin_id,
				"policy_allow" if broker_result.get("success", false) else "policy_deny",
				{"capability": capability, "tool": tool_name})

	# Append broker results to the tool response
	if not broker_results.is_empty():
		result["capability_results"] = broker_results

	return result


# ---------------------------------------------------------------------------
# Stderr draining
# ---------------------------------------------------------------------------

## Read all available stderr lines from a plugin's subprocess.
func _drain_plugin_stderr(plugin_id: String) -> String:
	var conn: MCPServerConnection = plugin_manager.get_connection(plugin_id)
	if conn == null:
		return ""
	if not is_instance_valid(conn._subprocess):
		return ""
	var lines: String = ""
	while conn._subprocess.has_stderr():
		var line: String = conn._subprocess.read_stderr_line()
		if conn.log_stderr and not line.is_empty():
			if not lines.is_empty():
				lines += "\n"
			lines += line
	return lines


## Check if a stderr toast can be displayed for this plugin.
## Returns true if the toast is within the rate limit, false if exceeding.
## Uses a sliding window: max 5 toasts per 30 seconds per plugin.
func _check_stderr_toast_rate_limit(plugin_id: String) -> bool:
	var current_time := Time.get_ticks_msec() / 1000.0

	# Initialize plugin entry if not present
	if not _stderr_toast_counts.has(plugin_id):
		_stderr_toast_counts[plugin_id] = {
			"window_start": current_time,
			"count": 0,
		}

	var entry: Dictionary = _stderr_toast_counts[plugin_id]
	var window_start: float = entry["window_start"]
	var count: int = entry["count"]

	# Check if window has expired
	if current_time - window_start > _stderr_toast_limit["window_seconds"]:
		# Window reset: new window starts now
		entry["window_start"] = current_time
		entry["count"] = 1
		return true

	# Check if we've exceeded the limit
	if count >= _stderr_toast_limit["max_toasts"]:
		return false

	# Increment counter and allow
	entry["count"] = count + 1
	return true


# ---------------------------------------------------------------------------
# Lifecycle helpers (wire these to PluginManager signals)
# ---------------------------------------------------------------------------

## Synchronize manifest tools with plugin lifecycle state. Panel tools are
## installation-owned and remain available while inactive; backend tools are
## advertised only while a subprocess is running.
func sync_manifest_tools(plugin_id: String, backend_available: bool) -> Dictionary:
	if plugin_manager == null:
		return {"error": "plugin_manager unavailable"}
	var def: PluginDefinition = plugin_manager.get_db().get_by_id(plugin_id)
	if def == null:
		return {"error": "plugin definition unavailable"}
	if backend_available:
		return _register_running_manifest_tools(plugin_id, def)
	var panel_tools: Array = []
	for tool: Dictionary in def.tools:
		if str(tool.get("executor", "backend")) == "panel":
			panel_tools.append(tool)
	if panel_tools.is_empty():
		unregister_plugin_tools(plugin_id)
		return {"ok": true, "registered": []}
	return register_plugin_tools(plugin_id, panel_tools)


## Call this when a plugin stops or crashes to remove backend tools while
## retaining its installation-owned panel surface.
func on_plugin_stopped(plugin_id: String) -> void:
	var res := sync_manifest_tools(plugin_id, false)
	if res.get("error"):
		push_error("[PluginToolRegistry] on_plugin_stopped re-register failed for '%s': %s" % [
			plugin_id, res.get("error")])


## Call this when a plugin starts successfully to re-register its tools from
## the PluginDefinition (if they are not already registered).
## Typically wired to PluginManager.plugin_started signal.
func on_plugin_started(plugin_id: String) -> void:
	if plugin_manager == null:
		return

	var def: PluginDefinition = plugin_manager.get_db().get_by_id(plugin_id)
	if def == null:
		return
	var result := _register_running_manifest_tools(plugin_id, def)
	if result.get("error"):
		push_error("[PluginToolRegistry] Failed to register tools for '%s' on start: %s" % [
			plugin_id, result.get("error")])


func _register_running_manifest_tools(plugin_id: String,
		def: PluginDefinition) -> Dictionary:
	# Backend-discovered entries are retained until the new connection's
	# tools/list replaces them. Old manifest entries are rebuilt from the
	# current definition so reloads cannot leave removed or stale schemas.
	var combined: Array = def.tools.duplicate(true)
	var manifest_names := {}
	for tool: Dictionary in def.tools:
		manifest_names[str(tool.get("name", ""))] = true
	for entry: Dictionary in _tools_by_plugin.get(plugin_id, []):
		if entry.has("_backend_name") \
				and not manifest_names.has(str(entry.get("name", ""))):
			combined.append(entry)
	if combined.is_empty():
		unregister_plugin_tools(plugin_id)
		return {"ok": true, "registered": []}
	return register_plugin_tools(plugin_id, combined)


# ---------------------------------------------------------------------------
# Backend-discovered tool registration (dynamic discovery via tools/list)
# ---------------------------------------------------------------------------
#
# PREFIX POLICY: Option B — Auto-prefix
#
# Plugin backends (e.g. Go binaries) advertise clean, short tool names such as
# "mcad_validate" or "cad.evaluate". At registration time Minerva transforms
# each name to "minerva_<plugin_id>_<sanitized_name>", where sanitization
# replaces every '.' with '_'. This keeps plugin code clean and adds the
# required namespace at the Minerva boundary.
#
# Special cases:
#   - If a name ALREADY starts with "minerva_<plugin_id>_" it is used as-is
#     (no double-prefix). This lets conformant backends opt in without
#     breakage.
#   - The Docket plugin's own tools ("docket_get", …) become "minerva_" + name
#     ("minerva_docket_get"), preserving the names used by policies,
#     skills' tool_deps and prompts. Built-in name collisions are rejected
#     to prevent plugin tools from shadowing host tools.
#   - Names that start with "minerva_" but belong to a DIFFERENT plugin's
#     prefix are rejected as they could shadow another plugin's tools.
#
# Rationale: plugin authors should not need to know Minerva's internal naming
# conventions; Minerva adds the namespace. The manifest's tools[] array is
# preserved as install-time expected-tool metadata and is not affected by this
# runtime discovery path.

## Sanitize a raw backend tool name for use as a Minerva-namespaced tool name.
## Replaces '.' with '_'. Other characters are left as-is (Go tool names are
## typically alphanumeric + underscores already).
static func _sanitize_tool_name(raw_name: String) -> String:
	return raw_name.replace(".", "_")


## Apply the auto-prefix policy to a raw backend tool name.
## Returns the conformant "minerva_<plugin_id>_<name>" string.
## Does NOT double-prefix if the name already conforms.
static func _apply_prefix(plugin_id: String, raw_name: String) -> String:
	if plugin_id == DOCKET_PLUGIN_ID and raw_name.begins_with("docket_"):
		return "minerva_" + _sanitize_tool_name(raw_name)
	var expected_prefix := "minerva_%s_" % plugin_id
	if raw_name.begins_with(expected_prefix):
		return raw_name  # Already conformant — use as-is.
	var sanitized := _sanitize_tool_name(raw_name)
	return expected_prefix + sanitized


## Discover and register tools reported by the plugin backend via tools/list.
##
## This is the dynamic discovery path: called by PluginManager after a plugin
## has fully started (MCP handshake complete). It calls conn.refresh_tools(),
## transforms each returned tool name with the auto-prefix policy (Option B),
## and registers the resulting tool definitions.
##
## Any manifest-declared tools already registered under this plugin_id are
## REPLACED by the backend-discovered set (the backend is authoritative at
## runtime; manifest tools are install-time review metadata only).
##
## Returns {"ok": true, "registered": [...]} on success.
## Returns {"error": "..."} if discovery or registration fails.
## Returns {"ok": true, "registered": [], "skipped": "no_connection"} if the
## connection is unavailable (non-fatal for headless/test scenarios).
func register_backend_tools(plugin_id: String, conn: MCPServerConnection) -> Dictionary:
	if plugin_id.is_empty():
		return {"error": "plugin_id must not be empty"}

	if conn == null:
		push_warning("[PluginToolRegistry] register_backend_tools: no connection for '%s'" % plugin_id)
		return {"ok": true, "registered": [], "skipped": "no_connection"}

	# Refresh the tools list from the backend.
	var refresh_err: int = await conn.refresh_tools()
	if plugin_manager != null and plugin_manager.get_connection(plugin_id) != conn:
		return {"error": "Plugin connection changed during tool discovery"}
	if refresh_err != OK:
		push_warning("[PluginToolRegistry] tools/list refresh failed for plugin '%s' (err=%d)" % [
			plugin_id, refresh_err
		])
		return {"error": "tools/list refresh failed with error %d" % refresh_err}
	return publish_backend_tools(plugin_id, conn)


## Publish the connection's already-validated, atomically committed catalog.
## Subscription refreshes use this path so they never issue a second tools/list.
func publish_backend_tools(plugin_id: String, conn: MCPServerConnection) -> Dictionary:
	if plugin_id.is_empty() or conn == null:
		return {"error": "invalid plugin catalog owner"}
	if plugin_manager != null and plugin_manager.get_connection(plugin_id) != conn:
		return {"error": "Plugin connection changed during tool publication"}

	var raw_tools: Array = conn.tools  # Array of MCPToolDefinition objects
	if raw_tools.is_empty():
		print("[PluginToolRegistry] No tools reported by backend for plugin '%s'" % plugin_id)
		# Backend reported nothing — drop prior BACKEND entries only; manifest
		# panel tools are installation-owned and survive backend churn
		# (bug 019f6d2dc767: this used to clobber them).
		return _reregister_preserving_panel(plugin_id, [])

	# Membership belongs to the current manifest, never to peer wire metadata.
	var declared_sets := {}
	if plugin_manager != null:
		var database: PluginDB = plugin_manager.get_db()
		var definition: PluginDefinition = database.get_by_id(plugin_id)
		if definition != null:
			for declared: Dictionary in definition.tools:
				declared_sets[str(declared.get("name", ""))] = declared.get("tool_set", "")

	# Transform each backend tool into a conformant entry dict.
	var entries: Array[Dictionary] = []
	for tool_def in raw_tools:
		if tool_def == null:
			continue
		var raw_name: String = str(tool_def.name) if tool_def.name != null else ""
		if raw_name.is_empty():
			continue

		var namespaced_name := _apply_prefix(plugin_id, raw_name)

		# Reject if the name starts with "minerva_" but conflicts with another
		# plugin's prefix (e.g. "minerva_otherplugin_foo").
		var expected_prefix := "minerva_%s_" % plugin_id
		if namespaced_name.begins_with("minerva_") and not namespaced_name.begins_with(expected_prefix):
			push_warning("[PluginToolRegistry] Backend tool '%s' for plugin '%s' would produce '%s' which conflicts with another plugin's prefix — skipping" % [
				raw_name, plugin_id, namespaced_name
			])
			continue

		var entry := {
			"name": namespaced_name,
			"tool_set": declared_sets.get(namespaced_name, ""),
			"description": str(tool_def.description) if tool_def.description != null else "",
			"input_schema": tool_def.input_schema if tool_def.input_schema != null else {"type": "object", "properties": {}},
			"source": "plugin:%s" % plugin_id,
			# Backend-discovered tools are by definition served by the plugin
			# subprocess — they are always executor "backend".
			"executor": "backend",
			# The name the backend listed: dispatch sends this one, not the
			# registered name.
			"_backend_name": raw_name,
			"_mcp_definition": _namespaced_definition(tool_def, namespaced_name),
		}
		entries.append(entry)

	if entries.is_empty():
		print("[PluginToolRegistry] All backend tools filtered for plugin '%s'" % plugin_id)
		return _reregister_preserving_panel(plugin_id, [])

	# Merge with the plugin's manifest panel tools (installation-owned) and
	# register atomically. register_plugin_tools enforces the prefix rule
	# again — since we applied the prefix above, all entries should pass.
	var result := _reregister_preserving_panel(plugin_id, entries)
	if result.has("error"):
		push_error("[PluginToolRegistry] register_backend_tools failed for '%s': %s" % [
			plugin_id, result.get("error")
		])
	return result


static func _namespaced_definition(tool_def, namespaced_name: String) -> Dictionary:
	var definition: Dictionary = tool_def.to_mcp_format() if tool_def.has_method("to_mcp_format") else {
		"name": str(tool_def.name), "description": str(tool_def.description),
		"inputSchema": tool_def.input_schema.duplicate(true)}
	definition["name"] = namespaced_name
	return definition


# ---------------------------------------------------------------------------
# Private helpers
# ---------------------------------------------------------------------------

## Internal unregister that returns the list of removed tool names without
## emitting signals or logging (callers handle those).
func _unregister_internal(plugin_id: String) -> Array:
	var tools: Array = _tools_by_plugin.get(plugin_id, [])
	if tools.is_empty():
		_tools_by_plugin.erase(plugin_id)
		return []

	var removed: Array = []
	for entry in tools:
		var n: String = entry.get("name", "")
		if not n.is_empty():
			_plugin_by_tool.erase(n)
			removed.append(n)

	_tools_by_plugin.erase(plugin_id)
	return removed


# ---------------------------------------------------------------------------
# MinervaMCPServer integration plan (DO NOT modify MinervaMCPServer.gd yet)
# ---------------------------------------------------------------------------
#
# This registry is designed to slot into MinervaMCPServer with minimal changes
# during the vertical slice. Here is the exact integration plan:
#
# 1. INSTANTIATION (MinervaMCPServer._init)
#    Add one line after `mcp_manager` is confirmed non-null:
#
#      var plugin_tool_registry := PluginToolRegistry.new(
#          plugin_manager_singleton,   # however PluginManager is accessed
#          plugin_policy_singleton,
#          plugin_audit_log_singleton
#      )
#      plugin_tool_registry.set_builtin_tool_names(mcp_manager.tool_registry.keys())
#
# 2. TOOL REGISTRATION INTO mcp_manager.tool_registry
#    When a plugin starts, its tools must appear in mcp_manager.tool_registry so
#    that minerva_tool_search can discover them and get_tools_for_chat returns them.
#    Wire the tools_registered signal:
#
#      plugin_tool_registry.tools_registered.connect(
#          func(plugin_id, tool_names):
#              for entry in plugin_tool_registry.get_plugin_tools(plugin_id):
#                  var tool_def := MCPToolDefinition.new()
#                  tool_def.name = entry["name"]
#                  tool_def.description = entry["description"]
#                  tool_def.input_schema = entry["input_schema"]
#                  tool_def.server_name = "plugin:%s" % plugin_id
#                  tool_def.tool_set = "plugin"
#                  mcp_manager.tool_registry[entry["name"]] = tool_def
#                  tool_search_index.register_tool(
#                      entry["name"], entry["description"],
#                      tool_def.to_anthropic_format(), "plugin"
#                  )
#      )
#
#    Wire tools_unregistered to purge from mcp_manager.tool_registry:
#
#      plugin_tool_registry.tools_unregistered.connect(
#          func(plugin_id, tool_names):
#              for name in tool_names:
#                  mcp_manager.tool_registry.erase(name)
#                  # tool_search_index has no remove API yet; add one when needed
#      )
#
# 3. DISPATCH IN _execute_tool_impl()
#    Add ONE clause at the very END of the match block, just before the
#    "Unknown minerva tool" fallthrough:
#
#      # Plugin tool dispatch (must be last — after all built-in cases)
#      if plugin_tool_registry.is_plugin_tool(tool_name):
#          return await plugin_tool_registry.handle_tool_call(tool_name, arguments)
#
# 4. LIFECYCLE WIRING (PluginManager signals)
#    Wire PluginManager signals to keep the registry in sync:
#
#      plugin_manager.plugin_started.connect(plugin_tool_registry.on_plugin_started)
#      plugin_manager.plugin_stopped.connect(plugin_tool_registry.on_plugin_stopped)
#      plugin_manager.plugin_crashed.connect(plugin_tool_registry.on_plugin_stopped)
#
# 5. INITIAL POPULATION (for plugins already in DB at boot)
#    After wiring signals, iterate all installed plugins and register their tools:
#
#      for def in plugin_manager.get_db().get_all():
#          plugin_tool_registry.register_plugin_tools(def.id, def.tools)
#
# Design rationale:
#   - "tool_call" capability acts as a single on/off grant per plugin.
#     Fine-grained per-tool grants are deferred to a future capability iteration.
#   - Tools from stopped/crashed plugins are immediately purged so they don't
#     appear in minerva_tool_search results or produce confusing errors.
#   - Re-registration on plugin restart is idempotent (unregister then re-register).
#   - Built-in tool name conflict detection prevents plugins from shadowing
#     core Minerva functionality.

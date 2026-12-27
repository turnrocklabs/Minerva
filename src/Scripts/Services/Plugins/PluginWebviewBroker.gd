class_name PluginWebviewBroker
extends RefCounted
## IPC broker that mediates all communication between plugin webview panels and
## plugin backends / host capabilities.
##
## Security model:
##   - Webview panels NEVER talk directly to plugin backends or localhost MCP.
##   - Every IPC message is validated against the plugin's manifest before dispatch.
##   - Undeclared message types are rejected outright.
##   - Host capability calls are gated by PluginPolicy (deny-by-default).
##   - All decisions — allow or deny — are written to PluginAuditLog.
##
## Message flow:
##   1. The CEF webview sends an IPC message through its native signal.
##   2. Caller invokes handle_ipc_message(panel_name, message_type, payload).
##   3. Broker resolves panel -> plugin_id via _panel_registry.
##   4. Broker validates panel ownership, message declaration, and payload.
##   5. Broker dispatches:
##        - "capability:<name>" prefix  -> CapabilityBroker.dispatch()
##        - Everything else             -> plugin backend MCPServerConnection
##   6. Broker returns {"success": bool, ...} to the caller, which should relay
##      the result back to the webview (e.g. via evaluate_javascript / IPC reply).
##
## Integration point (WebViewEditor / plugin panel host):
##   See "INTEGRATION NOTES" block at the bottom of this file.


# ---------------------------------------------------------------------------
# Audit event constants (additions to PluginAuditLog's own constants)
# ---------------------------------------------------------------------------

const EVENT_IPC_ALLOWED   := "ipc_allowed"
const EVENT_IPC_DENIED    := "ipc_denied"
const EVENT_IPC_DISPATCHED := "ipc_dispatched"
const FOLDER_PICKER_MESSAGE := "minerva.pickFolder"
const DICTATION_MESSAGE := "minerva.dictation"
const PANEL_TOOL_REPLY := "minerva.panelTool.reply"

const PairedDocument := preload("res://Scripts/UI/Controls/WebViewEditor/PairedWebDocument.gd")


# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

## Maximum byte size of a serialised payload Dictionary (JSON form).
const MAX_PAYLOAD_BYTES := PluginPayloadLimits.CONTROL_BYTES

## Host reply metadata kept outside the payload returned by the backend.
class PageReply extends RefCounted:
	var payload: Dictionary
	var limit := PluginPayloadLimits.CONTROL_BYTES


# ---------------------------------------------------------------------------
# Dependencies (set before using — constructor accepts them)
# ---------------------------------------------------------------------------

## PluginManager: used to resolve plugin definitions and get MCP connections.
var plugin_manager: PluginManager = null

## PluginPolicy: used to check capability grants before host-capability dispatch.
var plugin_policy: PluginPolicy = null

## CapabilityBroker: used to execute host-capability calls.
var capability_broker: CapabilityBroker = null

## PluginAuditLog: used to record every IPC decision.
var audit_log: PluginAuditLog = null
var dictation: PluginWebviewDictation


# ---------------------------------------------------------------------------
# Internal state
# ---------------------------------------------------------------------------

## panel_name -> plugin_id   (populated by register_plugin_panel)
var _panel_registry: Dictionary = {}
class PendingFolderDialog extends RefCounted:
	var id: int
	var plugin_id: String
	var panel_name: String
	var context: MCPExecutionContext
	var completion: MCPExecutionContext.Completion = MCPExecutionContext.Completion.new()
	var on_cancel: Callable
	var deadline_timer: SceneTreeTimer = null
	var on_deadline: Callable

var _folder_dialog: PendingFolderDialog = null
var _folder_dialog_sequence: int = 0

class PendingPanelHistory extends RefCounted:
	var plugin_id: String
	var panel_name: String
	var context: MCPExecutionContext

var _panel_history_requests: Dictionary = {}


# ---------------------------------------------------------------------------
# Constructor
# ---------------------------------------------------------------------------

func _init(
		p_plugin_manager: PluginManager = null,
		p_plugin_policy: PluginPolicy = null,
		p_capability_broker: CapabilityBroker = null,
		p_audit_log: PluginAuditLog = null
) -> void:
	plugin_manager    = p_plugin_manager
	plugin_policy     = p_plugin_policy
	capability_broker = p_capability_broker
	audit_log         = p_audit_log
	if plugin_manager != null:
		plugin_manager.plugin_definition_changed.connect(_cancel_panel_requests)


# ---------------------------------------------------------------------------
# Panel registry
# ---------------------------------------------------------------------------

## Register a panel as belonging to a specific plugin.
## Call this when a plugin panel is created / opened.
func register_plugin_panel(plugin_id: String, panel_name: String) -> void:
	if plugin_id.is_empty() or panel_name.is_empty():
		push_warning("[PluginWebviewBroker] register_plugin_panel: empty plugin_id or panel_name — ignored")
		return

	if _panel_registry.has(panel_name):
		var existing: String = _panel_registry[panel_name]
		if existing != plugin_id:
			_cancel_panel_requests(existing, panel_name)
			push_warning(
				"[PluginWebviewBroker] Panel '%s' was owned by '%s', re-assigning to '%s'" % [
					panel_name, existing, plugin_id
				]
			)

	_panel_registry[panel_name] = plugin_id
	print("[PluginWebviewBroker] Registered panel '%s' -> plugin '%s'" % [panel_name, plugin_id])


## Unregister all panels belonging to a plugin.
## Call this when a plugin is stopped or uninstalled.
func unregister_plugin_panels(plugin_id: String) -> void:
	_cancel_panel_requests(plugin_id)
	var to_remove: Array[String] = []
	for panel_name in _panel_registry.keys():
		if _panel_registry[panel_name] == plugin_id:
			to_remove.append(panel_name)
	for panel_name in to_remove:
		_panel_registry.erase(panel_name)
	if not to_remove.is_empty():
		print("[PluginWebviewBroker] Unregistered %d panel(s) for plugin '%s'" % [
			to_remove.size(), plugin_id
		])


## Returns true if panel_name is registered with any plugin.
func is_plugin_panel(panel_name: String) -> bool:
	return _panel_registry.has(panel_name)


## Returns the plugin_id that owns a panel, or "" if not registered.
func get_panel_owner(panel_name: String) -> String:
	return _panel_registry.get(panel_name, "")


## Host ribbon requests are authorized by this panel's explicit manifest opt-in,
## independently of the page's ui.ipc_messages allowlist and name-only registry.
## The host supplies both IDs; different plugins may declare the same panel name.
func supports_panel_undo(plugin_id: String, panel_name: String) -> bool:
	return _html_panel_enabled(plugin_id, panel_name, "undo")


func supports_panel_dictation(plugin_id: String, panel_name: String) -> bool:
	return _html_panel_enabled(plugin_id, panel_name, "dictation")


func _html_panel_enabled(plugin_id: String, panel_name: String, option: String) -> bool:
	return _html_panel(plugin_id, panel_name).get(option, false) == true


func html_panel_definition(plugin_id: String, panel_name: String) -> PluginDefinition:
	# The editor attests its actual owner. The name-only registry is for
	# backend IPC routing and cannot disambiguate two installed plugins.
	var definition := _plugin_definition(plugin_id)
	return definition if not _manifest_html_panel(definition, panel_name).is_empty() else null


func _html_panel(plugin_id: String, panel_name: String) -> Dictionary:
	return _manifest_html_panel(_plugin_definition(plugin_id), panel_name)


func _plugin_definition(plugin_id: String) -> PluginDefinition:
	if plugin_manager == null or plugin_id.is_empty():
		return null
	var db: PluginDB = plugin_manager.get_db()
	return db.get_by_id(plugin_id) if db != null else null


static func read_manifest_html_panel(definition: PluginDefinition, panel_name: String) -> String:
	var panel := _manifest_html_panel(definition, panel_name)
	if panel.is_empty():
		return ""
	return _read_html_file(definition, str(panel.get("entry", "")))


static func read_standalone_html_panel(definition: PluginDefinition, panel_name: String) -> Dictionary:
	var html := read_manifest_html_panel(definition, panel_name)
	if not html.is_empty():
		return {"html": html, "declared": true}
	# Keep opening legacy panels through their conventional fallback.
	for relative: String in ["ui/%s.html" % panel_name, "ui/panel.html"]:
		html = _read_html_file(definition, relative)
		if not html.is_empty():
			break
	return {"html": html, "declared": false}


static func _read_html_file(definition: PluginDefinition, relative: String) -> String:
	var path := PluginArtifactPath.resolve_relative(definition.data_directory, relative)
	return FileAccess.get_file_as_string(path) if not path.is_empty() and FileAccess.file_exists(path) else ""


static func _manifest_html_panel(definition: PluginDefinition, panel_name: String) -> Dictionary:
	if definition == null:
		return {}
	for panel: Dictionary in definition.ui_panels:
		if panel.get("name", "") == panel_name and panel.get("kind", "html") == "html":
			return panel
	return {}


## Panel-only native dialog route. Returning a path never changes file grants.
func pick_folder(plugin_id: String, panel_name: String, options: Dictionary,
		context: MCPExecutionContext, parent_window_id: int) -> Dictionary:
	if not _html_panel_enabled(plugin_id, panel_name, "file_dialogs"):
		_audit(plugin_id, EVENT_IPC_DENIED, {"panel_name": panel_name,
			"message_type": FOLDER_PICKER_MESSAGE, "reason": "panel_not_opted_in"})
		return PluginErrors.permission_denied(plugin_id, "HTML panel has not opted into file_dialogs")
	_audit(plugin_id, EVENT_IPC_ALLOWED, {"panel_name": panel_name, "message_type": FOLDER_PICKER_MESSAGE})
	# This route owns cancellation: a retired native picker completes as cancelled,
	# rather than context.run() racing it with a generic stopped-call error.
	var result: Dictionary = await _show_folder_dialog(
		plugin_id, panel_name, options, context, parent_window_id)
	_audit(plugin_id, EVENT_IPC_DISPATCHED, {"panel_name": panel_name,
		"message_type": FOLDER_PICKER_MESSAGE, "success": result.get("success", false)})
	return PluginPayloadLimits.bound_reply(result, plugin_id)


func _show_folder_dialog(plugin_id: String, panel_name: String, options: Dictionary,
		context: MCPExecutionContext, parent_window_id: int) -> Dictionary:
	for key: String in options:
		if key not in ["title", "start_dir"] or not options[key] is String:
			return PluginErrors.schema_validation_failed(plugin_id, "pickFolder accepts only title and start_dir strings")
	var title: String = options.get("title", "Choose folder")
	var start_dir: String = options.get("start_dir", "")
	if title.contains("\u0000") or start_dir.contains("\u0000") \
			or (not start_dir.is_empty() and (not start_dir.is_absolute_path() \
			or start_dir.begins_with("res://") or start_dir.begins_with("user://"))):
		return PluginErrors.schema_validation_failed(plugin_id, "start_dir must be an absolute filesystem path")
	if OS.get_name() == "macOS" and (start_dir == "/home" or start_dir.begins_with("/home/")):
		return PluginErrors.schema_validation_failed(plugin_id, "/home paths are unavailable on this host")
	if not DisplayServer.has_feature(DisplayServer.FEATURE_NATIVE_DIALOG_FILE):
		return {"success": false, "error_code": "dialog_unavailable",
			"error_message": "Native folder dialogs are unavailable in this UI session"}
	if context.is_stopped():
		return PluginErrors.success({"cancelled": true})
	# Newest wins even when the previous native dialog never called back.
	# Complete its panel as cancelled; late callbacks cannot match the new id.
	var previous: PendingFolderDialog = _folder_dialog
	if previous != null:
		_cancel_folder_dialog(previous.id)
	var main_loop: MainLoop = Engine.get_main_loop()
	if not main_loop is SceneTree:
		return {"success": false, "error_code": "dialog_unavailable",
			"error_message": "Native folder dialogs need an active UI session"}
	# file_dialog_show expects a registered Godot WindowID, not an OS handle.
	# Reject detached/retired windows before allocating a pending request.
	if not DisplayServer.get_window_list().has(parent_window_id):
		return {"success": false, "error_code": "dialog_unavailable",
			"error_message": "Cannot open native folder dialog: its parent window is unavailable. Reopen the panel and try again."}
	var tree: SceneTree = main_loop
	_folder_dialog_sequence += 1
	var pending: PendingFolderDialog = PendingFolderDialog.new()
	pending.id = _folder_dialog_sequence
	pending.plugin_id = plugin_id
	pending.panel_name = panel_name
	pending.context = context
	pending.on_cancel = _cancel_folder_dialog.bind(pending.id)
	_folder_dialog = pending
	context.lifetime.cancelled.connect(pending.on_cancel)
	# No normal picker timeout: a later request always cancels and replaces this
	# slot, including an alive owner whose native dialog never calls back.
	# Preserve an explicit caller deadline.
	if context.lifetime.deadline_ms > 0:
		pending.deadline_timer = tree.create_timer(context.remaining_seconds(0.0))
		pending.on_deadline = _expire_folder_dialog.bind(pending.id)
		pending.deadline_timer.timeout.connect(pending.on_deadline)
	var selected: Callable = _folder_selected.bind(pending.id)
	var error: Error = DisplayServer.file_dialog_show(title, start_dir, "", false,
		DisplayServer.FILE_DIALOG_MODE_OPEN_DIR, PackedStringArray(), selected, parent_window_id)
	print("[PluginWebviewBroker] Native folder dialog window_id=%d return=%d" % [parent_window_id, error])
	if error != OK:
		_finish_folder_dialog(pending.id, {"success": false, "error_code": "dialog_unavailable",
			"error_message": "Cannot open native folder dialog: %s" % error_string(error)})
	if not pending.completion.done:
		await pending.completion.finished
	return pending.completion.result


func _folder_selected(accepted: bool, paths: PackedStringArray, _filter: int,
		request_id: int) -> void:
	var pending: PendingFolderDialog = _folder_dialog
	if pending == null or pending.id != request_id:
		return # A retired dialog must not clear or reply to a newer request.
	var result: Dictionary
	if pending.context.is_stopped():
		result = PluginErrors.success({"cancelled": true})
	elif not _html_panel_enabled(pending.plugin_id, pending.panel_name, "file_dialogs"):
		result = PluginErrors.permission_denied(pending.plugin_id, "Panel dialog opt-in changed")
	elif not accepted:
		result = PluginErrors.success({"cancelled": true})
	elif paths.size() != 1 or not paths[0].is_absolute_path():
		result = PluginErrors.schema_validation_failed(pending.plugin_id, "Native folder dialog returned no absolute path")
	else:
		result = PluginErrors.success({"path": paths[0]})
	_finish_folder_dialog(request_id, result)


func _cancel_folder_dialog(request_id: int) -> void:
	_finish_folder_dialog(request_id, PluginErrors.success({"cancelled": true}))


func _expire_folder_dialog(request_id: int) -> void:
	var pending: PendingFolderDialog = _folder_dialog
	if pending != null and pending.id == request_id:
		pending.context.lifetime.stop("deadline_exceeded")


func _finish_folder_dialog(request_id: int, result: Dictionary) -> void:
	var pending: PendingFolderDialog = _folder_dialog
	if pending == null or pending.id != request_id:
		return
	# Clear ownership before waking awaiters; completion can start another picker.
	_folder_dialog = null
	if pending.context.lifetime.cancelled.is_connected(pending.on_cancel):
		pending.context.lifetime.cancelled.disconnect(pending.on_cancel)
	if pending.deadline_timer != null \
			and pending.deadline_timer.timeout.is_connected(pending.on_deadline):
		pending.deadline_timer.timeout.disconnect(pending.on_deadline)
	pending.on_cancel = Callable()
	pending.on_deadline = Callable()
	pending.completion.finish(result)


func request_panel_history(plugin_id: String, panel_name: String, redo: bool,
		context: MCPExecutionContext) -> Dictionary:
	if not supports_panel_undo(plugin_id, panel_name):
		return PluginErrors.permission_denied(plugin_id, "Panel has not opted into backend history")
	var channel := "panel.redo" if redo else "panel.undo"
	_audit(plugin_id, EVENT_IPC_ALLOWED, {"panel_name": panel_name, "message_type": channel})
	var pending: PendingPanelHistory = PendingPanelHistory.new()
	pending.plugin_id = plugin_id
	pending.panel_name = panel_name
	pending.context = context
	_panel_history_requests[context.call_id] = pending
	var result: Dictionary = await context.run(_dispatch_to_plugin_backend.bind(
		plugin_id, channel, {"panel_name": panel_name}, context))
	_panel_history_requests.erase(context.call_id)
	if not supports_panel_undo(plugin_id, panel_name):
		return PluginErrors.permission_denied(plugin_id, "Panel ownership or history opt-in changed")
	_audit(plugin_id, EVENT_IPC_DISPATCHED, {"panel_name": panel_name,
		"message_type": channel, "success": result.get("success", false)})
	return result


func _cancel_panel_requests(plugin_id: String, panel_name: String = "") -> void:
	if dictation != null:
		dictation.revoke_panel(plugin_id, panel_name)
	if _folder_dialog != null and _folder_dialog.plugin_id == plugin_id \
			and (panel_name.is_empty() or _folder_dialog.panel_name == panel_name):
		_cancel_folder_dialog(_folder_dialog.id)
	# Cancellation resumes awaiters, so iterate a snapshot of request owners.
	var requests: Array = _panel_history_requests.values()
	for pending: PendingPanelHistory in requests:
		if pending.plugin_id == plugin_id \
				and (panel_name.is_empty() or pending.panel_name == panel_name):
			pending.context.cancel()


func request_panel_dictation(plugin_id: String, panel_name: String, payload: Dictionary,
		owner: MCPExecutionContext, gesture: bool) -> Dictionary:
	if dictation == null or not supports_panel_dictation(plugin_id, panel_name):
		_audit(plugin_id, EVENT_IPC_DENIED, {"panel_name": panel_name,
			"message_type": DICTATION_MESSAGE, "reason": "panel_not_opted_in"})
		return PluginErrors.permission_denied(plugin_id, "HTML panel has not opted into dictation")
	var action_value: Variant = payload.get("action")
	var request_value: Variant = payload.get("request_id", "")
	if not action_value is String or not request_value is String:
		return PluginErrors.schema_validation_failed(plugin_id, "Invalid dictation request")
	var action: String = action_value
	var request_id: String = request_value
	if action not in ["start", "finish", "cancel", "status"] or request_id.length() > 20:
		return PluginErrors.schema_validation_failed(plugin_id, "Invalid dictation request")
	if payload.size() != (1 if action == "start" else 2) \
			or (action != "start" and request_id.is_empty()):
		return PluginErrors.schema_validation_failed(plugin_id, "Invalid dictation request fields")
	var reply: Dictionary = await dictation.request(plugin_id, panel_name, action, request_id, owner, gesture)
	_audit(plugin_id, EVENT_IPC_DISPATCHED, {"panel_name": panel_name, "message_type": DICTATION_MESSAGE,
		"action": action, "success": reply.get("success", false)})
	return PluginPayloadLimits.bound_reply(reply, plugin_id)


# ---------------------------------------------------------------------------
# Primary IPC entry point
# ---------------------------------------------------------------------------

## Handle a single IPC message arriving from a plugin's webview panel.
##
## Parameters:
##   panel_name   — the registered name of the panel that sent the message
##   message_type — the declared message type, e.g. "myplugin.do_thing"
##                  OR "capability:<name>" to invoke a host capability directly
##   payload      — a Dictionary of message-specific arguments
##
## Returns a standardised Dictionary:
##   Success:  {"success": true, "result": {...}}
##   Failure:  {"success": false, "error_code": "...", "error_message": "...", ...}
func handle_ipc_message(
		panel_name: String,
		message_type: String,
		payload: Dictionary,
		context: MCPExecutionContext = null,
		expected_plugin_id: String = ""
) -> Dictionary:
	return await _handle_ipc_message(panel_name, message_type, payload, context, expected_plugin_id)


## Bulk page requests are limited to a paired view's declared backend messages.
static func is_page_backend_message(message_type: String) -> bool:
	return not message_type.begins_with("capability:") and not message_type.begins_with("mcp.proxy:") \
		and not message_type.begins_with("minerva.") and not message_type.begins_with("bridge.")


func handle_page_ipc_message(panel_name: String, message_type: String, payload: Dictionary,
		context: MCPExecutionContext, expected_plugin_id: String, document: PairedDocument = null,
		bulk_requested: bool = false) -> PageReply:
	var reply := PageReply.new()
	var request_limit := PluginPayloadLimits.BULK_BYTES if bulk_requested and document != null \
		and document.source() != null and is_page_backend_message(message_type) else MAX_PAYLOAD_BYTES
	reply.payload = await _handle_ipc_message(panel_name, message_type, payload, context,
		expected_plugin_id, reply, document, request_limit)
	return reply


func _handle_ipc_message(
		panel_name: String,
		message_type: String,
		payload: Dictionary,
		context: MCPExecutionContext,
		expected_plugin_id: String,
		page_reply: PageReply = null,
		document: PairedDocument = null,
		request_limit: int = MAX_PAYLOAD_BYTES
) -> Dictionary:

	# --- 1. Basic input validation -------------------------------------------
	if panel_name.is_empty():
		return PluginErrors.schema_validation_failed("",
			"handle_ipc_message: panel_name must not be empty")

	if message_type.is_empty():
		return PluginErrors.schema_validation_failed("",
			"handle_ipc_message: message_type must not be empty")

	var route_error := PluginPayloadLimits.check({"message_type": message_type}, "", PluginPayloadLimits.ROUTING_BYTES)
	if not route_error.is_empty():
		return route_error

	# --- 2. Resolve panel -> plugin -------------------------------------------
	var plugin_id: String = get_panel_owner(panel_name)
	if plugin_id.is_empty():
		# Panel is not registered — could be a spoofed request or a race.
		_audit(plugin_id, EVENT_IPC_DENIED, {
			"panel_name": panel_name,
			"message_type": message_type,
			"reason": "panel_not_registered",
		})
		return PluginErrors.permission_denied("",
			"Panel '%s' is not registered with any plugin" % panel_name)
	if not expected_plugin_id.is_empty() and plugin_id != expected_plugin_id:
		return PluginErrors.permission_denied(expected_plugin_id,
			"Panel ownership changed since this document was created")

	# --- 3. Validate panel ownership (double-check consistency) ---------------
	if not _validate_panel_ownership(plugin_id, panel_name):
		_audit(plugin_id, EVENT_IPC_DENIED, {
			"panel_name": panel_name,
			"message_type": message_type,
			"reason": "panel_ownership_mismatch",
		})
		return PluginErrors.permission_denied(plugin_id,
			"Panel '%s' is not declared in the manifest of plugin '%s'" % [panel_name, plugin_id])

	# --- 4. Validate message is declared in manifest --------------------------
	if not _validate_message_declared(plugin_id, message_type):
		_audit(plugin_id, EVENT_IPC_DENIED, {
			"panel_name": panel_name,
			"message_type": message_type,
			"reason": "message_not_declared",
		})
		return PluginErrors.permission_denied(plugin_id,
			"Message type '%s' is not declared in the manifest of plugin '%s'" % [
				message_type, plugin_id
			])

	# --- 5. Validate payload size ---------------------------------------------
	var payload_size := PluginPayloadLimits.size_bytes(payload)
	if payload_size > request_limit:
		_audit(plugin_id, EVENT_IPC_DENIED, {
			"panel_name": panel_name,
			"message_type": message_type,
			"reason": "payload_too_large",
			"size": payload_size,
		})
		return PluginErrors.payload_too_large(plugin_id, request_limit, payload_size)

	# --- 6. Dispatch -----------------------------------------------------------
	_audit(plugin_id, EVENT_IPC_ALLOWED, {
		"panel_name": panel_name,
		"message_type": message_type,
	})

	var result: Dictionary
	var backend_reply := true
	var attach_document := false
	var is_proxy := message_type.begins_with("mcp.proxy:")
	var tool_name := message_type.trim_prefix("mcp.proxy:")
	var executor := _exact_owned_tool_executor(plugin_id, tool_name) if is_proxy else ""
	if not executor.is_empty():
		backend_reply = executor == "backend"
		result = await _dispatch_owned_tool(plugin_id, tool_name, payload, context)
	elif message_type.begins_with("capability:") or is_proxy:
		backend_reply = false
		result = await _dispatch_to_capability_broker(plugin_id, message_type, payload, context)
	else:
		attach_document = page_reply != null and message_type in _html_panel(plugin_id, panel_name).get(
			"paired_document_messages", [])
		var arguments := payload
		if attach_document:
			if document == null or document.source() == null:
				return PluginErrors.permission_denied(plugin_id, "This view has no live paired document.")
			if payload.has("document"):
				return PluginErrors.schema_validation_failed(plugin_id,
					"The host supplies document for this paired page message.")
			arguments = payload.duplicate()
			arguments["document"] = document.snapshot()
		result = await _dispatch_to_plugin_backend(plugin_id, message_type, arguments, context)
	if get_panel_owner(panel_name) != plugin_id:
		return PluginErrors.permission_denied(plugin_id,
			"Panel ownership changed during IPC dispatch")
	if context != null and context.is_stopped():
		return context.stopped_result()

	if attach_document:
		_apply_document_edit(result, document, plugin_id)
	var reply_limit := PluginPayloadLimits.CONTROL_BYTES
	if backend_reply and page_reply != null and document != null:
		reply_limit = PluginPayloadLimits.BULK_BYTES
		page_reply.limit = reply_limit
	result = PluginPayloadLimits.bound_reply(result, plugin_id, reply_limit)
	_audit(plugin_id, EVENT_IPC_DISPATCHED, {
		"panel_name": panel_name,
		"message_type": message_type,
		"success": result.get("success", false),
	})

	return result


func _apply_document_edit(reply: Dictionary, document: PairedDocument, plugin_id: String) -> void:
	var result_value: Variant = reply.get("result")
	var application: Dictionary = result_value if result_value is Dictionary else {}
	if reply.get("success") != true:
		reply.erase("document_edit")
		application.erase("document_edit")
		return
	if not application.has("document_edit"):
		return

	var edit: Variant = application["document_edit"]
	var outcome: Dictionary
	if document.source() == null:
		outcome = PluginErrors.permission_denied(plugin_id, "This view has no live paired document.")
	elif not edit is Dictionary:
		outcome = PluginErrors.schema_validation_failed(plugin_id, "A document edit needs text and base_version.")
	else:
		var replacement: Dictionary = edit
		outcome = document.edit({"text": replacement.get("text"),
			"version": replacement.get("base_version")}, plugin_id)

	if outcome.get("success") == true:
		var applied: Dictionary = outcome["result"]
		application["document_edit"] = {"applied": true, "version": applied["version"]}
	else:
		outcome.erase("success")
		outcome["applied"] = false
		application["document_edit"] = outcome


# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------

## Returns true when message_type is listed in the plugin's manifest ui.ipc_messages.
## Always returns false when plugin_manager is null or the plugin is not found.
func _validate_message_declared(plugin_id: String, message_type: String) -> bool:
	if plugin_manager == null:
		push_warning("[PluginWebviewBroker] _validate_message_declared: no plugin_manager set")
		return false

	var db: PluginDB = plugin_manager.get_db()
	if db == null:
		return false

	var def: PluginDefinition = db.get_by_id(plugin_id)
	if def == null:
		return false

	# MCP proxies are separately grant-checked by CapabilityBroker. An exact
	# tool owned by this live plugin may call back into its own backend without
	# a host capability grant; ownership comes from the host registry, not JS.
	return message_type.begins_with("mcp.proxy:") \
		or message_type in def.ui_ipc_messages


func _exact_owned_tool_executor(plugin_id: String, tool_name: String) -> String:
	var singleton = Engine.get_main_loop().root.get_node_or_null("SingletonObject")
	var registry: PluginToolRegistry = singleton.get("plugin_tool_registry") if singleton != null else null
	if registry == null or registry.get_tool_owner(tool_name) != plugin_id:
		return ""
	return str(registry.find_tool(tool_name).get("executor", "backend"))


func _dispatch_owned_tool(plugin_id: String, tool_name: String, payload: Dictionary,
		context = null) -> Dictionary:
	var singleton = Engine.get_main_loop().root.get_node_or_null("SingletonObject")
	if singleton == null or singleton.get_mcp_manager().minerva_server == null:
		return PluginErrors.plugin_not_running(plugin_id)
	var owned_context = context.for_plugin(plugin_id) if context != null else null
	var result: Dictionary = await singleton.get_mcp_manager().minerva_server.call_tool(
		tool_name, payload, owned_context)
	if not _application_succeeded(result):
		if not result.has("success"):
			result["success"] = false
		return result
	var application: Dictionary = result.duplicate(true)
	application.erase("success")
	return PluginErrors.success(application)


func _application_succeeded(result: Dictionary) -> bool:
	return result.get("success", result.get("allowed",
		not (result.has("error") or result.has("error_code")
		or not str(result.get("error_message", "")).is_empty()))) == true


## Returns true when panel_name is listed in the plugin's manifest ui.panels.
## Also accepts the "capability:<name>" pseudo-messages that never need panel
## declaration (they are gated by PluginPolicy instead).
func _validate_panel_ownership(plugin_id: String, panel_name: String) -> bool:
	if plugin_manager == null:
		push_warning("[PluginWebviewBroker] _validate_panel_ownership: no plugin_manager set")
		return false

	var db: PluginDB = plugin_manager.get_db()
	if db == null:
		return false

	var def: PluginDefinition = db.get_by_id(plugin_id)
	if def == null:
		return false

	return panel_name in def.ui_panel_names


# ---------------------------------------------------------------------------
# Dispatch helpers
# ---------------------------------------------------------------------------

## Dispatch a "capability:<name>" message to CapabilityBroker.
## The capability name is extracted from the message_type after the colon.
##
## Example: message_type = "capability:notes.create"
##          dispatches CapabilityBroker.dispatch(plugin_id, "notes.create", payload)
func _dispatch_to_capability_broker(
		plugin_id: String,
		message_type: String,
		payload: Dictionary,
		context = null
) -> Dictionary:
	var capability: String = message_type.substr("capability:".length()) \
		if message_type.begins_with("capability:") else message_type
	if capability.is_empty():
		return PluginErrors.schema_validation_failed(plugin_id,
			"capability message_type has empty capability name (expected 'capability:<name>')")

	if capability_broker == null:
		push_warning("[PluginWebviewBroker] _dispatch_to_capability_broker: no capability_broker set")
		return PluginErrors.schema_validation_failed(plugin_id,
			"Host capability broker is not available")

	return await capability_broker.dispatch(plugin_id, capability, payload, context)


## Dispatch a plugin-specific IPC message to the plugin's MCP backend.
##
## The message is sent as a "tools/call" MCP request where:
##   tool name  = the message_type string (validated against manifest)
##   arguments  = the payload dictionary
##
## Returns the tool call result, or an error if the plugin is not running or
## the connection call fails.
func _dispatch_to_plugin_backend(
		plugin_id: String,
		message_type: String,
		payload: Dictionary,
		context = null
) -> Dictionary:
	if plugin_manager == null:
		push_warning("[PluginWebviewBroker] _dispatch_to_plugin_backend: no plugin_manager set")
		return PluginErrors.plugin_not_running(plugin_id)

	var def: PluginDefinition = plugin_manager.get_db().get_by_id(plugin_id)
	if def == null:
		return PluginErrors.plugin_not_running(plugin_id)

	if def.state != PluginDefinition.State.RUNNING:
		return PluginErrors.plugin_not_running(plugin_id)

	var conn: MCPServerConnection = plugin_manager.get_connection(plugin_id)
	if conn == null:
		return PluginErrors.plugin_not_running(plugin_id)
	var refused: String = await plugin_manager.check_backend_tool(plugin_id, message_type, payload, "panel")
	if plugin_manager.get_connection(plugin_id) != conn:
		return PluginErrors.plugin_not_running(plugin_id)
	if not refused.is_empty():
		return PluginErrors.refused_by_host(plugin_id, refused)

	# Keep the caller's execution context attached through the backend await.
	var plugin_context = context.for_plugin(plugin_id) if context != null else null
	var call_result
	if context != null:
		call_result = await conn.call_tool_with_context(message_type, payload, plugin_context)
	else:
		call_result = await conn.call_tool(message_type, payload)
	plugin_manager.backend_tool_called.emit(plugin_id, message_type)
	if plugin_manager.get_connection(plugin_id) != conn:
		return PluginErrors.plugin_not_running(plugin_id)
	if plugin_context != null and plugin_context.is_stopped():
		return plugin_context.stopped_result()

	if call_result == null:
		return PluginErrors.schema_validation_failed(plugin_id,
			"Plugin backend returned null for message '%s'" % message_type)

	if call_result is Dictionary:
		if not _application_succeeded(call_result):
			if not call_result.has("success"):
				call_result["success"] = false
			return call_result
		# Normalise to the success/result contract expected by bridge callers.
		if call_result.has("success"):
			var application: Dictionary = call_result.duplicate(true)
			application.erase("success")
			return PluginErrors.success(application)
		return PluginErrors.success(call_result)

	# Unexpected return type — wrap it so callers always get a Dictionary.
	return PluginErrors.success({"raw": call_result})


# ---------------------------------------------------------------------------
# Audit helper
# ---------------------------------------------------------------------------

func _audit(plugin_id: String, event_type: String, detail: Dictionary) -> void:
	if audit_log != null:
		audit_log.log_event(plugin_id, event_type, detail)

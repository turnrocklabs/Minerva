extends RefCounted
const JsonSerialization = preload("res://Scripts/Services/MCP/MCPJsonSerialization.gd")
## HTTP profiles belong to an endpoint generation. Only a correlated legacy
## session refusal before dispatch permits replay. Missing replies never do.
const Request = preload("res://Scripts/Services/MCP/MCPHttpRequest.gd")
const Headers = preload("res://Scripts/Services/MCP/MCPHttpHeaders.gd")
const Negotiation = preload("res://Scripts/Services/MCP/MCPStdioNegotiation.gd")
const Profile = preload("res://Scripts/Services/MCP/MCPProfile.gd")
const Protocol = preload("res://Scripts/Services/MCP/MCPProtocol.gd")
const Wire = preload("res://Scripts/Services/MCP/MCPWireValue.gd")
const Adapter = preload("res://Scripts/Services/MCP/MCPWireAdapter.gd")
signal request_notification(message: Dictionary, request_id: Variant)
signal catalog_watch_message(message: Dictionary, generation: int)
signal catalog_watch_closed(result: Dictionary, generation: int)
var profile = Profile.new()
var endpoint := ""
var session := ""
var generation := 0
var threaded_docket := false
var _counter := 0
var _active: Dictionary = {}
var _watch_request = null
var _working_directory := ""
var _session_recovery: MCPExecutionContext.Completion

func disconnect_transport() -> void:
	generation += 1
	profile = Profile.new()
	session = ""
	var previous_recovery := _session_recovery
	_session_recovery = null
	var previous := _active.values()
	_active.clear()
	for request in previous:
		request.cancel("HTTP connection disconnected")
	var previous_watch = _watch_request
	_watch_request = null
	if previous_watch != null:
		previous_watch.cancel("HTTP connection disconnected")
	if previous_recovery != null:
		previous_recovery.finish({"error": "HTTP connection superseded"})

func configure_custom(url: String) -> void:
	disconnect_transport()
	endpoint = url
	profile = Profile.custom(generation)
	profile.protocol_version = "2025-06-18"

func cancel_active(history_id: String = "") -> void:
	for request: Request in _active.values():
		var owner := request.caller_chat_id
		if not history_id.is_empty() and not owner.is_empty() and owner != history_id:
			continue
		_active.erase(request.get_instance_id())
		request.cancel()


func start_tools_watch(request_id: Variant) -> bool:
	var tools_capability: Variant = profile.capabilities.get("tools")
	if profile.era != Profile.Era.MODERN_2026_07_28 \
			or not tools_capability is Dictionary \
			or tools_capability.get("listChanged") != true:
		return false
	if _watch_request != null:
		_watch_request.cancel("HTTP catalog watch replaced")
	var message := Negotiation.modern_request("subscriptions/listen", request_id,
		{"notifications": {"toolsListChanged": true}})
	var built := Headers.build(message, {}, profile.protocol_version, "")
	if built.has("error"):
		return false
	var serialized := JsonSerialization.encode(message)
	if not serialized.get("ok", false):
		return false
	var request = Request.new()
	_watch_request = request
	var owner := generation
	request.request_notification.connect(func(catalog_message: Dictionary,
			_request_id: Variant) -> void:
		if owner == generation and _watch_request == request:
			catalog_watch_message.emit(catalog_message, owner))
	_run_tools_watch(request, owner, message, built.headers,
		str(serialized.raw).to_utf8_buffer())
	return true


func stop_tools_watch(reason: String = "HTTP catalog watch stopped") -> void:
	var previous = _watch_request
	_watch_request = null
	if previous != null:
		previous.cancel(reason)


func _run_tools_watch(request, owner: int, message: Dictionary,
		headers: PackedStringArray, body: PackedByteArray) -> void:
	var result: Dictionary = await request.execute(endpoint, headers, message, body,
		10.0, null, true)
	if owner != generation or _watch_request != request:
		return
	_watch_request = null
	catalog_watch_closed.emit(result, owner)

func _id() -> String:
	_counter += 1
	return "http-%d-%d" % [generation, _counter]

func connect_endpoint(url: String, working_directory: String = "") -> Dictionary:
	disconnect_transport()
	endpoint = url
	_working_directory = working_directory
	var owner := generation
	var startup_end := Time.get_ticks_msec() + 12000
	var probe: Dictionary = await _send(Negotiation.discovery_request(_id()), Protocol.MODERN_VERSION, {}, 5.0)
	if owner != generation:
		return {"error": "HTTP connection superseded"}
	var classified := Negotiation.classify_discovery(probe)
	if classified.modern:
		profile = Profile.modern({}, owner)
		if classified.has("error"):
			var failure := probe.duplicate()
			failure["error"] = classified.error
			return failure
		profile = Profile.modern(classified.result.capabilities, owner)
		return {"result": classified.result}
	# Only the harmless probe may fall back. Invalid/unsafe wire data must not
	# be disguised as legacy, nor may authentication or service failures retry.
	if probe.has("validation") or probe.get("status", 0) in [401, 403, 429] \
			or int(probe.get("status", 0)) >= 500:
		return probe
	var probe_status: int = int(probe.get("status", 0))
	var probe_rpc_code: int = int(probe.get("rpc_error", {}).get("code", 0))
	# A legacy session server can parse the harmless discovery POST but reject
	# the unknown method as either Invalid Request or Method Not Found. The
	# structured status/code pair is fallback evidence; peer message text is not.
	var legacy_rejection: bool = probe_status in [0, 400, 404, 405] \
		or (probe_status in [200, 400, 404, 405] and probe_rpc_code in [-32600, -32601])
	if not legacy_rejection:
		return probe
	var handshake := await _initialize_legacy(owner, startup_end)
	if owner != generation:
		return {"error": "HTTP connection superseded"}
	if handshake.has("initialize_failure"):
		handshake["discovery_fallback"] = {
			"http_status": probe_status,
			"rpc_code": probe_rpc_code,
		}
	if handshake.has("error"):
		return handshake
	var initialized: Dictionary = handshake.result
	profile = Profile.legacy(initialized.protocolVersion, initialized.capabilities, owner)
	session = handshake.session
	return {"result": initialized}


func _initialize_legacy(owner: int, startup_end: int) -> Dictionary:
	var initialized := await _send(Negotiation.legacy_initialize_request(_id(), _working_directory),
		"2025-06-18", {}, _time_left(startup_end), null, "")
	if owner != generation:
		return {"error": "HTTP connection superseded"}
	var validated := Negotiation.validate_legacy_initialize(initialized)
	if validated.has("error"):
		validated["initialize_failure"] = _failure_category(initialized)
		return validated
	var candidate_session := ""
	for header: String in initialized.get("headers", PackedStringArray()):
		if header.to_lower().begins_with("mcp-session-id:"):
			candidate_session = header.substr(15).strip_edges()
	var protocol_version: String = validated.result.protocolVersion
	var acknowledged := await _send({"jsonrpc": "2.0", "method": "notifications/initialized"},
		protocol_version, {}, _time_left(startup_end), null, candidate_session)
	if owner != generation:
		return {"error": "HTTP connection superseded"}
	if acknowledged.has("error") and not _is_unsupported_initialized_notification(acknowledged, candidate_session):
		return acknowledged
	validated["session"] = candidate_session
	return validated


static func _time_left(deadline_ms: int) -> float:
	return maxf(0.001, float(deadline_ms - Time.get_ticks_msec()) / 1000.0)


func _is_unsupported_initialized_notification(response: Dictionary, acknowledged_session: String) -> bool:
	# Some session-based legacy servers complete initialize but implement HTTP
	# dispatch as request-only, returning Method Not Found for this notification.
	# Accept only that exact, validated JSON-RPC response shape. Transport,
	# authentication, framing, numeric and all other RPC failures remain fatal.
	if acknowledged_session.is_empty() or int(response.get("status", 0)) != 200 \
			or response.get("legacy_initialized_rejection") != true:
		return false
	var rpc_error: Variant = response.get("rpc_error")
	var wire = response.get("wire")
	if not rpc_error is Dictionary or wire == null:
		return false
	var code: Variant = rpc_error.get("code")
	if not ((code is int and code == -32601) \
			or (code is float and is_finite(code) and code == -32601.0)):
		return false
	var parsed: Variant = wire.parsed
	if not parsed is Dictionary:
		return false
	var message: Dictionary = parsed
	return message.get("jsonrpc") == "2.0" and message.has("id") \
		and message.id == null and message.has("error")


static func _failure_category(response: Dictionary) -> Dictionary:
	var category := {"http_status": int(response.get("status", 0))}
	var rpc_error: Variant = response.get("rpc_error")
	if rpc_error is Dictionary:
		category["rpc_code"] = int(rpc_error.get("code", 0))
	elif response.has("validation"):
		category["kind"] = "numeric_validation"
	else:
		category["kind"] = "invalid_initialize"
	return category

func request_method(method: String, params: Dictionary, schema: Variant = {}, context: MCPExecutionContext = null) -> Dictionary:
	if context == null:
		context = MCPExecutionContext.create("connection")
	var response: Dictionary = await _request_method_op(method, params, schema, context)
	if response.has("error") and not response.has("rpc_error"):
		return context.fail(response, "connection_error")
	return response

func _request_method_op(method: String, params: Dictionary, schema: Variant, context: MCPExecutionContext) -> Dictionary:
	if profile.era == Profile.Era.UNKNOWN:
		return {"error": "HTTP MCP connection is not negotiated"}
	var request := {"jsonrpc": "2.0", "id": _id(), "method": method, "params": params}
	if profile.era == Profile.Era.MODERN_2026_07_28:
		request = Negotiation.modern_request(method, request.id, params)
		if method in ["tools/call", "tools/list"] and not profile.supports("tools"):
			return {"error": "HTTP peer does not advertise tools"}
	if method == "set_working_directory" and params.get("directory") is String:
		_working_directory = params.directory
	var owner := generation
	var requested_session := session
	var response := await _send(request, profile.protocol_version, schema, context.remaining_seconds(),
		context, requested_session)
	if generation != owner or context.is_stopped() or requested_session.is_empty() \
			or profile.era != Profile.Era.INITIALIZED_LEGACY or not _is_expired_session(response):
		return response
	if session == requested_session:
		var renewal := _session_recovery
		if renewal == null:
			renewal = MCPExecutionContext.Completion.new()
			_session_recovery = renewal
			_renew_session(owner, renewal)
		var recovery := await context.run(_await_renewal.bind(renewal))
		if context.is_stopped():
			return context.stopped_result()
		if recovery.has("error") or generation != owner:
			return response
	# The peer rejected the old session before dispatch. Use a new request ID
	# and replay only once, even if the replacement is also refused.
	request["id"] = _id()
	return await _send(request, profile.protocol_version, schema, context.remaining_seconds(), context)


static func _is_expired_session(response: Dictionary) -> bool:
	# HTTP request decoding has already validated JSON-RPC and matched the ID.
	# Other Invalid Request errors do not prove that a tool was never dispatched.
	var rpc_error: Dictionary = response.get("rpc_error", {})
	return response.get("status") == 200 and rpc_error.get("code") == -32600 \
		and rpc_error.get("message") == "Invalid or expired session"


static func _await_renewal(renewal: MCPExecutionContext.Completion) -> Dictionary:
	if not renewal.done:
		await renewal.finished
	return renewal.result


func _renew_session(owner: int, renewal: MCPExecutionContext.Completion) -> void:
	var handshake := await _initialize_legacy(owner, Time.get_ticks_msec() + 12000)
	if owner != generation or renewal != _session_recovery:
		return
	_session_recovery = null
	if handshake.has("error"):
		renewal.finish(handshake)
		return
	var replacement: String = handshake.session
	if replacement.is_empty() or replacement == session \
			or handshake.result.protocolVersion != profile.protocol_version:
		renewal.finish({"error": "HTTP MCP session renewal did not return a compatible session"})
		return
	session = replacement
	renewal.finish({})


func _send(message: Dictionary, version: String, schema: Variant, timeout: float,
		context: MCPExecutionContext = null, request_session: Variant = null) -> Dictionary:
	if _active.size() >= 32:
		return {"error": "HTTP request admission limit reached", "error_code": "queue_full"}
	if context != null and context.is_stopped():
		return context.stopped_result()
	var session_header: String = session if request_session == null else request_session
	var built := Headers.build(message, schema, version, session_header if version != Protocol.MODERN_VERSION else "")
	if built.has("error"):
		return built
	var owner := generation
	var expires := Time.get_ticks_msec() + int(ceil(timeout * 1000.0))
	var request = Request.new()
	if context != null:
		request.caller_chat_id = context.caller_chat_id
	request.threaded_docket = threaded_docket
	_active[request.get_instance_id()] = request
	request.request_notification.connect(_on_request_notification.bind(owner, request.get_instance_id()))
	# Gate outbound Dictionary adaptation too; an unsafe integer must not reach
	# a tool simply because it originated in native rather than HTTP code.
	var serialized := JsonSerialization.encode(message)
	if not serialized.ok:
		_active.erase(request.get_instance_id())
		return {"error": serialized.error.message, "validation": serialized}
	var raw: String = serialized.raw
	var parsed: Variant = JSON.parse_string(raw)
	var numeric: Dictionary = await Adapter.validate_for_application(Wire.create(raw, parsed))
	if owner != generation or request.done:
		return {"error": "HTTP request cancelled before dispatch"}
	if context != null and context.is_stopped():
		_active.erase(request.get_instance_id())
		return context.stopped_result()
	if not numeric.get("ok", false):
		_active.erase(request.get_instance_id())
		return {"error": "Unsafe outgoing numeric representation", "validation": numeric}
	var remaining := float(expires - Time.get_ticks_msec()) / 1000.0
	if remaining <= 0.0:
		_active.erase(request.get_instance_id())
		return {"error": "HTTP deadline exceeded before submission", "error_code": "deadline_exceeded"}
	var response: Dictionary = await request.execute(endpoint, built.headers, message, raw.to_utf8_buffer(), minf(remaining, context.remaining_seconds()) if context != null else remaining, context)
	if _active.get(request.get_instance_id()) == request:
		_active.erase(request.get_instance_id())
	if owner != generation:
		return {"error": "HTTP response belongs to an old connection"}
	return response

func _on_request_notification(message: Dictionary, rpc_id: Variant, owner: int, request_id: int) -> void:
	if owner == generation and _active.has(request_id):
		request_notification.emit(message, rpc_id)

extends RefCounted
## Each POST owns one socket and one terminal result. Cancellation never relies
## on a node signal whose emitter may have been freed by disconnect.
const Decoder = preload("res://Scripts/Services/MCP/MCPSseDecoder.gd")
const Protocol = preload("res://Scripts/Services/MCP/MCPProtocol.gd")
const Wire = preload("res://Scripts/Services/MCP/MCPWireValue.gd")
const Adapter = preload("res://Scripts/Services/MCP/MCPWireAdapter.gd")
const Deadline = preload("res://Scripts/Services/MCP/MCPMonotonicDeadline.gd")
const DocketPost = preload("res://Scripts/Services/MCP/MCPDocketHttpPost.gd")
signal request_notification(message: Dictionary, request_id: Variant)
var done := false
var result: Dictionary = {}
# HTTPClient owns header/trailer parsing. These receive postparse limits below;
# the engine does not expose a preallocation cap for that parsing.
var client := HTTPClient.new()
var deadline := Deadline.new()
var submitted := false
var status := 0
var response_headers := PackedStringArray()
var threaded_docket := false
var caller_chat_id := ""
var _docket_post: DocketPost
var _context: MCPExecutionContext = null
var _subscription_mode := false

func cancel(reason: String = "cancelled") -> void:
	if _docket_post != null:
		submitted = _docket_post.cancel()
	_finish({"error": reason, "error_code": "cancelled", "outcome_unknown": submitted})

func _finish(value: Dictionary) -> void:
	if done:
		return
	done = true
	result = value
	deadline.cancel()
	client.close()
	if _context != null and value.has("error") and not value.has("rpc_error"):
		# This failure can be delivered directly from the context on cancellation.
		# Keep the parsed wire in the transport result, not the application error.
		var application_error := value.duplicate()
		application_error.erase("wire")
		_context.fail(application_error, "connection_error")


func _finish_retryable(value: Dictionary) -> void:
	if _subscription_mode:
		value["subscription_retryable"] = true
	_finish(value)

func execute(url: String, headers: PackedStringArray, request: Dictionary,
		body: PackedByteArray, timeout: float, context: MCPExecutionContext = null,
		subscription_mode: bool = false) -> Dictionary:
	_context = context
	_subscription_mode = subscription_mode
	client.read_chunk_size = 65536
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		return {"error": "No scene tree available"}
	deadline.expired.connect(_timeout)
	if not deadline.start(timeout):
		return {"error": "Cannot start HTTP deadline"}
	if context != null:
		context.lifetime.cancelled.connect(_cancel_context)
	var regex := RegEx.new()
	regex.compile("^(https?)://(\\[[^]]+\\]|[^/:?#]+)(?::([0-9]+))?([^#]*)$")
	var parsed := regex.search(url)
	if parsed == null or parsed.get_string(2).contains("@"):
		_finish({"error": "Invalid HTTP endpoint"})
	else:
		var secure := parsed.get_string(1) == "https"
		var port := int(parsed.get_string(3)) if not parsed.get_string(3).is_empty() else (443 if secure else 80)
		var host := parsed.get_string(2).trim_prefix("[").trim_suffix("]")
		var path := parsed.get_string(4)
		if path.is_empty():
			path = "/"
		if threaded_docket and not subscription_mode and not secure and host in ["127.0.0.1", "::1"]:
			await _execute_docket_post(host, port, path, headers, request, body)
		else:
			await _execute_polled(tree, host, port, path, secure, headers, request, body)
	if deadline.expired.is_connected(_timeout):
		deadline.expired.disconnect(_timeout)
	if context != null and context.lifetime.cancelled.is_connected(_cancel_context):
		context.lifetime.cancelled.disconnect(_cancel_context)
	return result


func _execute_polled(tree: SceneTree, host: String, port: int, path: String, secure: bool,
		headers: PackedStringArray, request: Dictionary, body: PackedByteArray) -> void:
	var error := client.connect_to_host(host, port, TLSOptions.client() if secure else null)
	if error != OK:
		_finish_retryable({"error": "HTTP connect failed: " + error_string(error)})
	var connecting_until := Time.get_ticks_msec() + 10000
	while not done and client.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		client.poll()
		if Time.get_ticks_msec() >= connecting_until:
			_finish_retryable({"error": "HTTP connection timed out"})
		await tree.process_frame
	if not done:
		if body.size() > DocketPost.MAX_BODY_BYTES:
			_finish({"error": "HTTP request exceeds byte budget"})
		elif client.get_status() != HTTPClient.STATUS_CONNECTED:
			_finish_retryable({"error": "HTTP connection failed"})
		else:
			error = client.request_raw(HTTPClient.METHOD_POST, path, headers, body)
			submitted = error == OK
			if error != OK:
				_finish_retryable({"error": "HTTP request failed: " + error_string(error)})
	while not done and client.get_status() == HTTPClient.STATUS_REQUESTING:
		client.poll()
		await tree.process_frame
	if not done:
		# A legacy notification may have a parsed 202 status with zero headers.
		var empty_ack := not request.has("id") and client.get_response_code() == 202
		if not client.has_response() and not empty_ack:
			_finish_retryable({"error": "HTTP peer closed before response", "outcome_unknown": submitted})
		else:
			await _receive(tree, request)


func _execute_docket_post(host: String, port: int, path: String, headers: PackedStringArray,
		request: Dictionary, body: PackedByteArray) -> void:
	if body.size() > DocketPost.MAX_BODY_BYTES:
		_finish({"error": "HTTP request exceeds byte budget"})
		return
	_docket_post = DocketPost.new()
	var reply := await _docket_post.post(host, port, path, headers, body, deadline.deadline_ms)
	_docket_post = null
	if done:
		return
	if reply.has("error"):
		_finish(reply)
		return
	submitted = true
	status = reply.status
	response_headers = reply.headers
	var content_type: String = reply.content_type
	var response_body: PackedByteArray = reply.body
	if not request.has("id") and status == 202:
		_finish({"result": {}, "status": status})
	elif content_type == "application/json":
		await _frame(response_body, request, false)
	elif content_type == "text/event-stream":
		var decoder := Decoder.new(false)
		var frames := decoder.feed(response_body)
		if not decoder.error.is_empty():
			_finish({"error": decoder.error, "status": status})
		for frame: PackedByteArray in frames:
			if done:
				break
			await _frame(frame, request, true)
	else:
		_finish({"error": "Unsupported HTTP response Content-Type", "status": status})
	if not done:
		_finish({"error": "HTTP stream ended without final response", "status": status,
			"outcome_unknown": submitted})


func _timeout() -> void:
	if _docket_post != null:
		submitted = _docket_post.cancel()
	_finish_retryable({"error": "HTTP request deadline exceeded",
		"error_code": "deadline_exceeded", "outcome_unknown": submitted})

func _cancel_context() -> void:
	cancel("HTTP request cancelled")

func _receive(tree: SceneTree, request: Dictionary) -> void:
	status = client.get_response_code()
	response_headers = client.get_response_headers()
	var metadata := DocketPost.response_content_type(response_headers)
	if metadata.has("error"):
		_finish(metadata)
		return
	var content_type: String = metadata.content_type
	if not request.has("id") and status == 202:
		_finish({"result": {}, "status": status})
		return
	if content_type not in ["application/json", "text/event-stream"]:
		_finish({"error": "Unsupported HTTP response Content-Type", "status": status})
		return
	var expected_length := client.get_response_body_length()
	var chunked := client.is_response_chunked()
	var decoder = Decoder.new(_subscription_mode)
	var body := PackedByteArray()
	while not done and client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		if client.get_status() != HTTPClient.STATUS_BODY:
			break
		var chunk := client.read_response_body_chunk()
		if content_type == "text/event-stream":
			var frames: Array[PackedByteArray] = decoder.feed(chunk)
			if not decoder.error.is_empty():
				_finish({"error": decoder.error, "status": status})
			for frame: PackedByteArray in frames:
				if done:
					break
				await _frame(frame, request, true)
		else:
			body.append_array(chunk)
			if body.size() > DocketPost.MAX_BODY_BYTES:
				_finish({"error": "HTTP response exceeds byte budget", "status": status})
		if not done:
			await tree.process_frame
	if not done and client.get_status() in [HTTPClient.STATUS_CONNECTION_ERROR, HTTPClient.STATUS_TLS_HANDSHAKE_ERROR]:
		_finish_retryable({"error": "HTTP response body interrupted", "status": status,
			"outcome_unknown": submitted})
	if not done and content_type == "application/json":
		if (chunked and client.get_status() != HTTPClient.STATUS_CONNECTED) or (not chunked and expected_length >= 0 and body.size() != expected_length):
			_finish_retryable({"error": "Incomplete HTTP response framing", "status": status,
				"outcome_unknown": submitted})
	if not done and content_type == "application/json":
		await _frame(body, request, false)
	if not done:
		_finish_retryable({"error": "HTTP stream ended without final response", "status": status,
			"outcome_unknown": submitted})

func _frame(bytes: PackedByteArray, request: Dictionary, streaming: bool) -> void:
	var raw := bytes.get_string_from_utf8()
	if raw.to_utf8_buffer() != bytes:
		_finish({"error": "Invalid UTF-8 in HTTP response", "status": status})
		return
	var json := JSON.new()
	if json.parse(raw) != OK or not json.data is Dictionary:
		_finish({"error": "Invalid JSON-RPC response", "status": status})
		return
	var message: Dictionary = json.data
	var wire = Wire.create(raw, message)
	var checked: Dictionary = await Adapter.validate_for_application(wire)
	if done:
		return
	if not checked.get("ok", false):
		_finish({"error": "Unsafe MCP numeric representation", "validation": checked, "status": status})
		return
	message = wire.parsed
	if message.has("method"):
		if not streaming or not Protocol.validate_request(message).is_empty() or message.has("id"):
			_finish({"error": "Unexpected server request on HTTP response stream", "status": status})
			return
		if _subscription_mode:
			if status < 200 or status >= 300:
				_finish({"error": "HTTP error: %d" % status, "status": status})
				return
			request_notification.emit(message, request.id)
			if message.method == "notifications/subscriptions/acknowledged":
				deadline.cancel()
			return
		if message.method == "notifications/progress":
			var expected: Variant = request.get("params", {}).get("_meta", {}).get("progressToken")
			if expected == null or message.get("params", {}).get("progressToken") != expected:
				_finish({"error": "HTTP progress does not match its originating request", "status": status})
				return
			request_notification.emit(message, request.id)
		elif message.method == "notifications/message" and request.get("params", {}).get("_meta", {}).has("io.modelcontextprotocol/logLevel"):
			request_notification.emit(message, request.id)
		return
	# A few session-based legacy HTTP servers parse initialized as though it
	# were a request and answer Method Not Found with the notification's null
	# id. Preserve only this exact, safe shape for the transport's session-aware
	# interoperability decision; ordinary response IDs stay strict below.
	if _is_legacy_initialized_rejection(request, message):
		_finish({"error": message.error.message, "rpc_error": message.error,
			"status": status, "wire": wire,
			"legacy_initialized_rejection": true})
		return
	var error := Protocol.validate_response(message, request.get("id"))
	if not error.is_empty():
		_finish({"error": error, "status": status})
	elif message.has("error"):
		_finish({"error": message.error.message, "rpc_error": message.error, "status": status, "wire": wire})
	elif status < 200 or status >= 300:
		_finish({"error": "HTTP error: %d" % status, "status": status, "wire": wire})
	else:
		_finish({"result": message.result, "status": status, "wire": wire, "headers": response_headers})


func _is_legacy_initialized_rejection(request: Dictionary,
		message: Dictionary) -> bool:
	if status != 200 or request.has("id") \
			or request.get("method") != "notifications/initialized":
		return false
	if message.get("jsonrpc") != Protocol.JSON_RPC_VERSION \
			or not message.has("id") or message.id != null \
			or not message.has("error") or message.has("result"):
		return false
	var rpc_error: Variant = message.error
	if not rpc_error is Dictionary:
		return false
	var error_message: Variant = rpc_error.get("message")
	if not error_message is String:
		return false
	var code: Variant = rpc_error.get("code")
	return (code is int and code == -32601) \
		or (code is float and is_finite(code) and code == -32601.0)

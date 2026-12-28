extends RefCounted
## The registered loopback Docket endpoint returns finite JSON responses.
## Only the worker touches its socket. Protocol decoding stays on the caller.

const Workers = preload("res://Scripts/Services/Plugins/PluginInstallWorkers.gd")
const MAX_BODY_BYTES := 32 * 1024 * 1024
const POLL_USEC := 500

var _worker: Thread
var _completion := MCPExecutionContext.Completion.new()
var _lock := Mutex.new()
var _stopped := false
var _submitted := false


func post(host: String, port: int, path: String, headers: PackedStringArray,
		body: PackedByteArray, expires: int) -> Dictionary:
	_worker = Thread.new()
	var error := _worker.start(_run.bind(host, port, path, headers, body, expires))
	if error != OK:
		return {"error": "HTTP request failed: " + error_string(error)}
	Workers.track(_worker, cancel)
	if not _completion.done:
		await _completion.finished
	Workers.untrack(_worker)
	if _worker.is_started():
		_worker.wait_to_finish()
	return _completion.result


## Return whether the POST had already begun when cancellation was requested.
func cancel() -> bool:
	_lock.lock()
	_stopped = true
	var submitted := _submitted
	_lock.unlock()
	return submitted


func _run(host: String, port: int, path: String, headers: PackedStringArray,
		body: PackedByteArray, expires: int) -> void:
	var client := HTTPClient.new()
	client.set_blocking_mode(false)
	client.read_chunk_size = 65536
	var response := _exchange(client, host, port, path, headers, body, expires)
	client.close()
	_completion.finish.call_deferred(response)


func _exchange(client: HTTPClient, host: String, port: int, path: String,
		headers: PackedStringArray, body: PackedByteArray, expires: int) -> Dictionary:
	var error := client.connect_to_host(host, port)
	if error != OK:
		return {"error": "HTTP connect failed: " + error_string(error)}
	var connect_limit := Time.get_ticks_msec() + 10000
	_poll(client, [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING], mini(expires, connect_limit))
	if _interrupted(expires):
		return _deadline_error()
	if client.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		return {"error": "HTTP connection timed out"}
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		return {"error": "HTTP connection failed"}
	_lock.lock()
	if _stopped:
		_lock.unlock()
		return _deadline_error()
	# After this point cancellation cannot promise the request stayed local.
	_submitted = true
	_lock.unlock()
	error = client.request_raw(HTTPClient.METHOD_POST, path, headers, body)
	if error != OK:
		return {"error": "HTTP request failed: " + error_string(error)}
	_poll(client, [HTTPClient.STATUS_REQUESTING], expires)
	if _interrupted(expires):
		return _deadline_error()
	var status := client.get_response_code()
	if not client.has_response() and status != 202:
		return {"error": "HTTP peer closed before response", "outcome_unknown": true}
	return _read_body(client, status, expires)


func _read_body(client: HTTPClient, status: int, expires: int) -> Dictionary:
	var headers := client.get_response_headers()
	var metadata := response_content_type(headers)
	if metadata.has("error"):
		return metadata
	var content_type: String = metadata.content_type
	if status != 202 and content_type not in ["application/json", "text/event-stream"]:
		return {"error": "Unsupported HTTP response Content-Type", "status": status}
	var expected := client.get_response_body_length()
	var chunked := client.is_response_chunked()
	var body := PackedByteArray()
	while client.get_status() == HTTPClient.STATUS_BODY and not _interrupted(expires):
		client.poll()
		if client.get_status() != HTTPClient.STATUS_BODY:
			break
		var chunk := client.read_response_body_chunk()
		if body.size() + chunk.size() > MAX_BODY_BYTES:
			return {"error": "HTTP response exceeds byte budget", "status": status}
		body.append_array(chunk)
		if chunk.is_empty():
			OS.delay_usec(POLL_USEC)
	if _interrupted(expires):
		return _deadline_error()
	if client.get_status() == HTTPClient.STATUS_CONNECTION_ERROR:
		return {"error": "HTTP response body interrupted", "status": status, "outcome_unknown": true}
	if (chunked and client.get_status() != HTTPClient.STATUS_CONNECTED) \
			or (not chunked and expected >= 0 and body.size() != expected):
		return {"error": "Incomplete HTTP response framing", "status": status, "outcome_unknown": true}
	return {"status": status, "headers": headers, "content_type": content_type, "body": body}


static func response_content_type(headers: PackedStringArray) -> Dictionary:
	var header_size := 0
	var content_type := ""
	for header: String in headers:
		var size := header.to_utf8_buffer().size()
		header_size += size
		if size > 8192:
			return {"error": "Response header exceeds byte budget"}
		if header.to_lower().begins_with("content-type:"):
			content_type = header.substr(13).split(";")[0].strip_edges().to_lower()
	if header_size > 65536:
		return {"error": "Response headers exceed byte budget"}
	return {"content_type": content_type}


func _poll(client: HTTPClient, pending: Array, expires: int) -> void:
	while client.get_status() in pending and not _interrupted(expires):
		client.poll()
		if client.get_status() in pending:
			OS.delay_usec(POLL_USEC)


func _interrupted(expires: int) -> bool:
	_lock.lock()
	var stopped := _stopped
	_lock.unlock()
	return stopped or Time.get_ticks_msec() >= expires


func _deadline_error() -> Dictionary:
	return {"error": "HTTP request deadline exceeded", "error_code": "deadline_exceeded",
		"outcome_unknown": _submitted}

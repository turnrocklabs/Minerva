extends RefCounted

const MODEL := "gpt-transcribe"
const ENDPOINT := "https://api.openai.com/v1/audio/transcriptions"
const MISSING_KEY := "Missing OpenAI API key for transcription."


## The caller retains ownership of the request node and its cancellation.
static func send(request: HTTPRequest, audio_wav: PackedByteArray, api_key: String) -> Error:
	var boundary := Crypto.new().generate_random_bytes(16).hex_encode()
	var prefix := "--%s\r\n" % boundary
	var body := (prefix + "Content-Disposition: form-data; name=\"model\"\r\n\r\n%s\r\n" % MODEL
		+ prefix + "Content-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n"
		+ prefix + "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n"
		+ "Content-Type: audio/wav\r\n\r\n").to_utf8_buffer()
	body.append_array(audio_wav)
	body.append_array(("\r\n--%s--\r\n" % boundary).to_utf8_buffer())
	return request.request_raw(ENDPOINT, PackedStringArray([
		"Authorization: Bearer " + api_key,
		"Content-Type: multipart/form-data; boundary=" + boundary,
	]), HTTPClient.METHOD_POST, body)


static func parse_result(result: int, response_code: int, body: PackedByteArray) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return failure("transport_error", "Could not reach the OpenAI transcription service.")
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	var data: Dictionary = parsed if parsed is Dictionary else {}
	if response_code == 200:
		var transcript: Variant = data.get("text")
		if transcript is String:
			return {"success": true, "text": transcript}
		return failure("invalid_response", "OpenAI returned an invalid transcription response.")
	var message := "OpenAI transcription failed (HTTP %d)." % response_code
	var error_value: Variant = data.get("error")
	if error_value is Dictionary:
		var error_data: Dictionary = error_value
		var detail: Variant = error_data.get("message")
		if detail is String and not str(detail).is_empty():
			message = detail
	return failure("http_error", message)


static func failure(code: String, message: String) -> Dictionary:
	return {"success": false, "error_code": code, "error_message": message, "error": message}

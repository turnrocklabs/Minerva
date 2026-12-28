class_name ChatGPTProvider
extends BaseProvider
## ChatGPT provider that authenticates via OAuth PKCE and calls the ChatGPT
## backend API (chatgpt.com/backend-api/codex/responses) using the Responses API format.
## This lets ChatGPT Plus/Pro subscribers use their subscription inside Minerva.

const CHATGPT_BASE_URL = "https://chatgpt.com/backend-api"
const CODEX_ENDPOINT = "/codex/responses"
const ChatGPTAuthScript = preload("res://Scripts/Services/Providers/ChatGPT/ChatGPTAuth.gd")
const GENERATED_IMAGES_DIR := "user://chatgpt_generated_images"
const CONNECTION_CHANGED_MESSAGE := "ChatGPT connection changed during this turn. Send a new message to use the current connection."

## System prompt to send with the request (set by ChatPane)
var system_prompt: String

## Available tools for agentic mode
var available_tools: Array[Dictionary] = []
var tools_enabled: bool = false

## Catalog-discovered model options.
var reasoning_effort: String = ""
var supported_reasoning_levels: Array = []
var supports_reasoning_summaries: bool = true
var default_reasoning_summary: String = "auto"

## Per-request toggle for asking the backend for a human-readable reasoning
## summary. Set per-chat by ChatPane from ServiceHistory.ReasoningSummary; when
## false, no summary is requested (saves summary tokens; the collapse stays empty).
var request_reasoning_summary: bool = true
var support_verbosity: bool = false
var default_verbosity: Variant = null
var additional_speed_tiers: Array = []
var input_modalities: Array = ["text", "image"]
var supports_parallel_tool_calls: bool = false
var supports_search_tool: bool = false
var web_search_tool_type: String = "text"
var apply_patch_tool_type: Variant = null
var experimental_supported_tools: Array = []
var supports_image_generation: bool = false
var raw_model_info: Dictionary = {}
var catalog_manager: ChatGPTModelManager

## Shared auth instance (set from PreferencesPopup or singleton)
static var auth: ChatGPTAuth = null


static func get_auth() -> ChatGPTAuth:
	if auth == null:
		auth = ChatGPTAuthScript.new()
	return auth


func _init():
	provider_name = "ChatGPT"
	BASE_URL = CHATGPT_BASE_URL
	PROVIDER = SingletonObject.API_PROVIDER.CHATGPT

	model_name = "gpt-5.4"
	display_name = "ChatGPT"
	short_name = "CG"

	# Free for subscribers
	input_token_cost = 0.0
	output_token_cost = 0.0

	# Capability flags
	supports_temperature = false
	supports_top_p = false
	supports_system_prompt = true
	is_reasoning_model = true



func set_tools(tools: Array[Dictionary]) -> void:
	available_tools = tools
	tools_enabled = not tools.is_empty()


## Format tools for Responses API format
func format_tools_for_request() -> Array:
	var formatted: Array = []
	for tool in available_tools:
		formatted.append({
			"type": "function",
			"strict": false,
			"name": tool.get("name", ""),
			"description": tool.get("description", ""),
			"parameters": tool.get("input_schema", {"type": "object", "properties": {}})
		})
	if supports_image_generation:
		formatted.append({
			"type": "image_generation",
			"output_format": "png",
		})
	return formatted


func generate_content(prompt: Array[Variant], additional_params: Dictionary = {}) -> BotResponse:
	var reasoning_options := model_reasoning_params(additional_params)
	if not reasoning_options.success:
		var failure := generation_options_failure(reasoning_options)
		failure.complete = false
		return failure
	additional_params = reasoning_options.values
	var bot_response := BotResponse.new()
	bot_response.provider = self
	bot_response.complete = false

	var chatgpt_auth := get_auth()

	# Ensure we have a valid token
	if not chatgpt_auth.is_authenticated():
		chatgpt_auth.load_tokens()

	if not chatgpt_auth.is_authenticated():
		bot_response.error = "ChatGPT not connected. Please connect via Preferences."
		SingletonObject.chat_completed.emit(bot_response)
		return bot_response
	var generation := chatgpt_auth.connection_generation
	var can_send := func() -> bool:
		return chatgpt_auth.connection_generation == generation and chatgpt_auth.is_authenticated()

	# Refresh token if needed
	var scene_tree := _get_scene_tree()
	if scene_tree == null:
		bot_response.error = "ChatGPT provider is not attached to the scene tree."
		SingletonObject.chat_completed.emit(bot_response)
		return bot_response
	var cancel_generation: int = _cancel_generation
	var token_valid: bool = await chatgpt_auth.ensure_valid_token(scene_tree)
	if cancel_generation != _cancel_generation:
		bot_response.error = "Request cancelled."
		SingletonObject.chat_completed.emit(bot_response)
		return bot_response
	if not can_send.call():
		bot_response.error = CONNECTION_CHANGED_MESSAGE
		SingletonObject.chat_completed.emit(bot_response)
		return bot_response
	if not token_valid:
		bot_response.error = "ChatGPT token expired. Please reconnect via Preferences."
		SingletonObject.chat_completed.emit(bot_response)
		return bot_response

	# Build Responses API input array (flatten arrays from Format())
	# Also convert standard content types to ChatGPT-specific ones:
	# text -> input_text/output_text, image_url -> input_image
	var input_items: Array = []
	for item in prompt:
		if item is Array:
			for sub_item in item:
				if sub_item != null:
					input_items.append(_convert_content_types(sub_item))
		elif item != null:
			input_items.append(_convert_content_types(item))
	var missing_modality := _unsupported_input_modality(input_items)
	if not missing_modality.is_empty():
		bot_response.error = "%s does not accept %s input. Change the input or select another model." % [display_name, missing_modality]
		SingletonObject.chat_completed.emit(bot_response)
		return bot_response

	# Build request body — instructions is always required by the backend
	var instructions: String = system_prompt if not system_prompt.is_empty() else "You are a helpful AI assistant."
	var request_body: Dictionary = {
		"model": model_name,
		"instructions": instructions,
		"input": input_items,
		"store": false,
		"stream": true,
	}
	if is_reasoning_model:
		request_body["include"] = ["reasoning.encrypted_content"]
	var cache_id := _prompt_cache_chat_id()
	if not cache_id.is_empty():
		request_body["prompt_cache_key"] = cache_id

	var reasoning := _build_reasoning_options()
	var reasoning_override: Dictionary = additional_params.get("reasoning", {})
	reasoning.merge(reasoning_override, true)
	additional_params = additional_params.duplicate(true)
	additional_params.erase("reasoning")
	if not reasoning.is_empty():
		request_body["reasoning"] = reasoning
	var text_options := _build_text_options()
	if not text_options.is_empty():
		request_body["text"] = text_options

	# Add tools if enabled
	if (tools_enabled and not available_tools.is_empty()) or supports_image_generation:
		request_body["tools"] = format_tools_for_request()

	request_body.merge(additional_params)
	request_body.erase("parallel_tool_calls")
	var raw_tools: Variant = request_body.get("tools")
	var request_tools: Array = raw_tools if raw_tools is Array else []
	if supports_parallel_tool_calls and not request_tools.is_empty():
		request_body["parallel_tool_calls"] = true

	var body_str := JSON.stringify(request_body)
	var url := "%s%s" % [CHATGPT_BASE_URL, CODEX_ENDPOINT]

	var headers: Array[String] = [
		"Content-Type: application/json",
		"Authorization: Bearer %s" % chatgpt_auth.access_token,
		"ChatGPT-Account-ID: %s" % chatgpt_auth.account_id,
		"OpenAI-Beta: responses=experimental",
		"originator: codex_cli_rs",
		"accept: text/event-stream",
	]
	if not cache_id.is_empty() and not cache_id.contains("\r") and not cache_id.contains("\n"):
		headers.append("session-id: %s" % cache_id)

	var response := await make_request(url, HTTPClient.METHOD_POST, body_str, headers)
	if not can_send.call():
		bot_response.error = CONNECTION_CHANGED_MESSAGE
	else:
		bot_response = _parse_sse_response(response)
		var error_code: String = bot_response.get_meta("error_code", "")
		if catalog_manager != null and (response.response_code in [401, 403, 404]
				or error_code in ["model_not_found", "model_not_available", "model_access_denied"]):
			catalog_manager.refresh_catalog(true)

	SingletonObject.chat_completed.emit(bot_response)
	return bot_response


func _can_send_request(headers: Array[String]) -> bool:
	var chatgpt_auth := get_auth()
	return chatgpt_auth.is_authenticated() and ("Authorization: Bearer %s" % chatgpt_auth.access_token) in headers \
		and ("ChatGPT-Account-ID: %s" % chatgpt_auth.account_id) in headers


func _get_scene_tree() -> SceneTree:
	if is_inside_tree():
		return get_tree()
	if SingletonObject != null and SingletonObject.is_inside_tree():
		return SingletonObject.get_tree()
	return null


func generate_image(prompt: String, options: Dictionary = {}) -> BotResponse:
	var image_tool := {
		"type": "image_generation",
		"output_format": str(options.get("output_format", "png")),
	}
	for key in ["size", "quality", "background", "action", "partial_images"]:
		if options.has(key):
			image_tool[key] = options[key]

	var input := [{
		"type": "message",
		"role": "user",
		"content": [{"type": "text", "text": prompt}]
	}]

	var old_tools := available_tools
	var old_tools_enabled := tools_enabled
	var old_supports_image_generation := supports_image_generation
	available_tools = []
	tools_enabled = false
	supports_image_generation = false

	var response := await generate_content(input, {
		"tools": [image_tool],
		"tool_choice": {"type": "image_generation"},
	})

	available_tools = old_tools
	tools_enabled = old_tools_enabled
	supports_image_generation = old_supports_image_generation
	return response


func _build_reasoning_options() -> Dictionary:
	var reasoning := {}
	var effort := default_reasoning_effort()
	if not effort.is_empty():
		reasoning["effort"] = effort
	# Request a human-readable reasoning summary whenever the model supports one
	# and the chat hasn't turned it off. The raw chain-of-thought comes back
	# encrypted (reasoning.encrypted_content); the summary is the only displayable
	# part, so default to "auto" when the catalog leaves default_reasoning_summary
	# blank.
	if supports_reasoning_summaries and request_reasoning_summary:
		var summary := _valid_reasoning_summary(default_reasoning_summary)
		if summary.is_empty():
			summary = "auto"
		reasoning["summary"] = summary
	return reasoning


func _build_text_options() -> Dictionary:
	if not support_verbosity or not default_verbosity is String:
		return {}
	var verbosity: String = default_verbosity
	return {"verbosity": verbosity} if not verbosity.is_empty() else {}


func _valid_reasoning_summary(summary: String) -> String:
	var normalized := summary.strip_edges().to_lower()
	if normalized in ["concise", "detailed", "auto"]:
		return normalized
	return ""


## Effort is a per-request setting; the catalog supplies the supported values.
func uses_reasoning_effort_picker() -> bool:
	return true


func reasoning_effort_levels() -> Array:
	var levels: Array = []
	for preset: Variant in supported_reasoning_levels:
		if preset is Dictionary:
			var preset_config: Dictionary = preset
			var effort: Variant = preset_config.get("effort")
			if effort is String:
				levels.append(effort)
	if levels.is_empty() and not reasoning_effort.is_empty():
		levels.append(reasoning_effort)
	return levels


func apply_reasoning_options(params: Dictionary, level: String, enabled: bool) -> void:
	var effort := level if enabled else "none"
	if effort in reasoning_effort_levels():
		params["reasoning"] = {"effort": effort}


func default_reasoning_effort() -> String:
	return reasoning_effort if reasoning_effort in reasoning_effort_levels() else ""


## Parse the SSE response from the ChatGPT backend
func _parse_sse_response(response: RequestResults) -> BotResponse:
	var bot_response := BotResponse.new()
	bot_response.provider = self
	bot_response.complete = false

	if not response.success:
		bot_response.error = response.message
		return bot_response

	if response.http_request_result != HTTPRequest.RESULT_SUCCESS:
		bot_response.error = "HTTP request failed with code %s" % response.http_request_result
		return bot_response

	if response.response_code < 200 or response.response_code > 299:
		var err_body := response.body.get_string_from_utf8()
		var err_json: Variant = JSON.parse_string(err_body)
		var err_data: Dictionary = err_json if err_json is Dictionary else {}
		var http_error: Variant = err_data.get("error", err_data)

		# Check for rate limiting first
		if response.response_code == 429:
			bot_response.is_rate_limited = true
			bot_response.rate_limit_retry_after = parse_retry_after(response.headers)
			_set_response_error(bot_response, http_error, "ChatGPT usage limit reached. Check usage in ChatGPT settings.")
			return bot_response

		_set_response_error(bot_response, http_error, "ChatGPT API error (HTTP %d)" % response.response_code)
		return bot_response

	# Parse SSE events from the response body
	var body_text := response.body.get_string_from_utf8()
	var text_parts := PackedStringArray()
	var response_id := ""
	var prompt_tokens := 0
	var completion_tokens := 0
	var generated_image: Image = null
	var completed := false

	# Track function call metadata from output_item events (name, call_id)
	# since function_call_arguments.done may have name=null (known OpenAI API bug)
	var _pending_func_calls: Dictionary = {}  # item_id → {"name": ..., "call_id": ...}
	var reasoning_parts := PackedStringArray()
	# Raw reasoning items (id → item) captured for round-trip replay in tool loops.
	var reasoning_items: Dictionary = {}

	# Split on double newline to get individual events
	var events := body_text.split("\n\n")
	for event_str in events:
		if event_str.strip_edges().is_empty():
			continue

		# Extract data lines
		for line in event_str.split("\n"):
			if not line.begins_with("data: "):
				continue

			var data_str := line.substr(6)  # Remove "data: " prefix
			if data_str == "[DONE]":
				continue

			var parsed_event: Variant = JSON.parse_string(data_str)
			if not parsed_event is Dictionary:
				continue
			var data: Dictionary = parsed_event

			# Extract response ID
			if response_id.is_empty() and "id" in data:
				response_id = data["id"]

			var event_type: String = data.get("type", "")

			# Collect text content from various event types
			match event_type:
				"response.output_text.delta":
					var delta_text: String = data.get("delta", "")
					if not delta_text.is_empty():
						text_parts.append(delta_text)

				"response.output_text.done":
					var full_text: String = data.get("text", "")
					if not full_text.is_empty() and text_parts.is_empty():
						text_parts.append(full_text)

				"response.reasoning_summary_text.delta":
					var delta_text: String = data.get("delta", "")
					if not delta_text.is_empty():
						reasoning_parts.append(delta_text)

				"response.output_item.added", "response.output_item.done":
					# Capture function_call metadata (name, call_id) from output items.
					# These events carry the full item including name, which
					# function_call_arguments.done may omit (OpenAI API bug).
					var item = data.get("item", {})
					if item is Dictionary and item.get("type") == "function_call":
						var item_id: String = item.get("id", "")
						if not item_id.is_empty():
							_pending_func_calls[item_id] = {
								"name": str(item.get("name", "")),
								"call_id": str(item.get("call_id", item_id)),
								"arguments": str(item.get("arguments", "")),
							}
					elif item is Dictionary and item.get("type") == "image_generation_call":
						var image := _image_from_generation_item(item)
						if image != null:
							generated_image = image
					elif item is Dictionary and item.get("type") == "reasoning":
						# Capture the full reasoning item (id + encrypted_content) so
						# it can be replayed verbatim in the next tool-loop request.
						var rid: String = str(item.get("id", ""))
						if not rid.is_empty():
							reasoning_items[rid] = item

				"response.function_call_arguments.done":
					# Individual function call completion — arguments are final here.
					# Name may be null (OpenAI bug), so fall back to _pending_func_calls.
					var item_id: String = data.get("item_id", "")
					var func_name: String = str(data.get("name", ""))
					var call_id: String = str(data.get("call_id", ""))
					var args_str: String = data.get("arguments", "{}")

					# Fall back to pending metadata if name is missing
					if func_name.is_empty() and _pending_func_calls.has(item_id):
						var pending: Dictionary = _pending_func_calls[item_id]
						func_name = pending.get("name", "")
						if call_id.is_empty():
							call_id = pending.get("call_id", item_id)
					if call_id.is_empty():
						call_id = item_id

					var args: Dictionary = {}
					var parsed = JSON.parse_string(args_str)
					if parsed is Dictionary:
						args = parsed
					if not func_name.is_empty():
						bot_response.add_tool_call(call_id, func_name, args)

				"response.completed", "response.done":
					var event_response: Variant = data.get("response")
					if event_response is Dictionary:
						var resp: Dictionary = event_response
						var status: String = str(resp.get("status", ""))
						if status == "incomplete":
							_set_incomplete_error(bot_response, resp)
							return bot_response
						if status != "completed" and (event_type != "response.completed" or not status.is_empty()):
							_set_response_error(bot_response, resp.get("error"), "ChatGPT ended the response with status %s." % status)
							return bot_response
						completed = true
						if response_id.is_empty() and "id" in resp:
							response_id = resp["id"]
						var response_usage: Variant = resp.get("usage", {})
						if response_usage is Dictionary:
							var usage: Dictionary = response_usage
							prompt_tokens = usage.get("input_tokens", usage.get("prompt_tokens", 0))
							completion_tokens = usage.get("output_tokens", usage.get("completion_tokens", 0))
							var details_value: Variant = usage.get("input_tokens_details")
							if details_value is Dictionary:
								var input_details: Dictionary = details_value
								if input_details.has("cached_tokens"):
									bot_response.cache_read_tokens = _parse_cache_read_count(input_details["cached_tokens"])

						# Capture reasoning items from the final output (fallback if the
						# per-item events were missed) for round-trip replay.
						var completed_output = resp.get("output", [])
						if completed_output is Array:
							for oi in completed_output:
								if oi is Dictionary and oi.get("type") == "reasoning":
									var oid: String = str(oi.get("id", ""))
									if not oid.is_empty():
										reasoning_items[oid] = oi

						# Extract text from output array if we didn't get deltas
						if text_parts.is_empty():
							var output_items = resp.get("output", [])
							if output_items is Array:
								for item in output_items:
									if item is Dictionary and item.get("type") == "message":
										var content = item.get("content", [])
										if content is Array:
											for part in content:
												if part is Dictionary and part.get("type") == "output_text":
													text_parts.append(part.get("text", ""))

						# Parse tool calls from output (fallback if streaming events missed them)
						if bot_response.tool_calls.is_empty():
							var output = resp.get("output", [])
							if output is Array:
								for item in output:
									if item is Dictionary and item.get("type") == "function_call":
										var tc_name: String = str(item.get("name", ""))
										var tc_call_id: String = str(item.get("call_id", item.get("id", "")))
										var tc_args_str: String = item.get("arguments", "{}")
										var tc_args: Dictionary = {}
										var tc_parsed = JSON.parse_string(tc_args_str)
										if tc_parsed is Dictionary:
											tc_args = tc_parsed
										if not tc_name.is_empty():
											bot_response.add_tool_call(tc_call_id, tc_name, tc_args)
									elif item is Dictionary and item.get("type") == "image_generation_call":
										var image := _image_from_generation_item(item)
										if image != null:
											generated_image = image

				"response.failed", "response.cancelled", "error":
					var failed: Variant = data.get("response", data)
					var details: Variant = null
					if failed is Dictionary:
						var failure: Dictionary = failed
						details = failure.get("error", failure)
					_set_response_error(bot_response, details, "ChatGPT did not complete the response.")
					return bot_response

				"response.incomplete":
					var incomplete: Variant = data.get("response")
					var incomplete_event: Dictionary = incomplete if incomplete is Dictionary else {}
					_set_incomplete_error(bot_response, incomplete_event)
					return bot_response

	if not completed:
		_set_response_error(bot_response, null, "The ChatGPT stream ended before the response completed.")
		return bot_response

	bot_response.complete = true
	bot_response.text = "".join(text_parts)
	if generated_image != null:
		bot_response.image = generated_image
	# Surface the accumulated reasoning summary (OpenAI Responses streams the raw
	# chain-of-thought only as encrypted_content; the human-readable part is the
	# reasoning_summary_text deltas) into the display sequence as one summary segment.
	var reasoning_summary: String = "".join(reasoning_parts)
	# Fallback: the Codex backend is inconsistent about streaming
	# reasoning_summary_text deltas — some turns deliver the same summary only
	# inside the reasoning item's `summary` array. Pull it from there when the
	# deltas were absent so the collapse renders regardless of delivery path.
	if reasoning_summary.is_empty():
		var summary_texts: PackedStringArray = []
		for r_item in reasoning_items.values():
			var summ = r_item.get("summary", [])
			if summ is Array:
				for part in summ:
					if part is Dictionary and part.has("text"):
						var t := str(part["text"])
						if not t.is_empty():
							summary_texts.append(t)
		reasoning_summary = "\n\n".join(summary_texts)
	if not reasoning_summary.is_empty():
		bot_response.add_reasoning(reasoning_summary, "summary", false)
	# Raw reasoning items (insertion order preserved) for same-model tool-loop replay.
	if not reasoning_items.is_empty():
		bot_response.reasoning_raw = reasoning_items.values()
	bot_response.id = response_id
	bot_response.prompt_tokens = prompt_tokens
	bot_response.completion_tokens = completion_tokens

	return bot_response


func _set_response_error(response: BotResponse, detail: Variant, fallback: String) -> void:
	response.tool_calls.clear()
	response.error = fallback
	if detail is String:
		var error_text: String = detail
		if not error_text.is_empty():
			response.error = error_text
	elif detail is Dictionary:
		var error_data: Dictionary = detail
		var raw_message: Variant = error_data.get("message")
		var message: String = raw_message if raw_message is String else ""
		if not message.is_empty():
			response.error = message
		var raw_code: Variant = error_data.get("code")
		var code: String = raw_code if raw_code is String else ""
		if not code.is_empty():
			response.set_meta("error_code", code)
			if code in ["rate_limit_exceeded", "usage_limit_reached", "subscription_sharing_usage_limit_exceeded"]:
				response.is_rate_limited = true


func _set_incomplete_error(response: BotResponse, event: Dictionary) -> void:
	var details: Variant = event.get("incomplete_details")
	var incomplete: Dictionary = details if details is Dictionary else {}
	var raw_reason: Variant = incomplete.get("reason")
	var reason: String = raw_reason if raw_reason is String else ""
	var message := "ChatGPT returned an incomplete response."
	if not reason.is_empty():
		message = "ChatGPT returned an incomplete response (%s)." % reason
	_set_response_error(response, null, message)


func _unsupported_input_modality(items: Array) -> String:
	for item: Variant in items:
		if not item is Dictionary:
			continue
		var message: Dictionary = item
		var raw_content: Variant = message.get("content")
		if not raw_content is Array:
			continue
		var content: Array = raw_content
		for part: Variant in content:
			if not part is Dictionary:
				continue
			var block: Dictionary = part
			var kind: String = str(block.get("type", ""))
			if kind in ["input_text", "input_image", "input_audio", "input_video", "input_file"]:
				var modality := kind.trim_prefix("input_")
				if modality not in input_modalities:
					return modality
	return ""


func _image_from_generation_item(item: Dictionary) -> Image:
	var result_b64: String = str(item.get("result", ""))
	if result_b64.is_empty():
		return null
	if result_b64.begins_with("data:") and "," in result_b64:
		result_b64 = result_b64.split(",", true, 1)[1]

	var bytes := Marshalls.base64_to_raw(result_b64)
	if bytes.is_empty():
		push_warning("[ChatGPT] image_generation_call returned invalid base64")
		return null

	var image := Image.new()
	var err := image.load_png_from_buffer(bytes)
	if err != OK:
		push_warning("[ChatGPT] image_generation_call PNG decode failed: %s" % error_string(err))
		return null

	var output_path := _save_generated_image(bytes, str(item.get("id", "")))
	if not output_path.is_empty():
		image.set_meta("output_path", output_path)
		image.set_meta("caption", str(item.get("revised_prompt", "Generated by ChatGPT")))
	return image


func _save_generated_image(bytes: PackedByteArray, call_id: String) -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(GENERATED_IMAGES_DIR))
	var safe_id := sanitize_tool_id(call_id)
	if safe_id.is_empty():
		safe_id = "image"
	var timestamp := Time.get_datetime_string_from_system(false, true).replace(":", "").replace("-", "").replace(" ", "_")
	var path := "%s/%s_%s.png" % [GENERATED_IMAGES_DIR, timestamp, safe_id]
	var file := FileAccess.open(path, FileAccess.WRITE)
	if not file:
		push_warning("[ChatGPT] Could not save generated image: %s" % error_string(FileAccess.get_open_error()))
		return ""
	file.store_buffer(bytes)
	file.close()
	return path


func Format(chat_item: ChatHistoryItem) -> Variant:
	# Handle TOOL role (function call output)
	if chat_item.Role == ChatHistoryItem.ChatRole.TOOL:
		return {
			"type": "function_call_output",
			"call_id": sanitize_tool_id(chat_item.ToolCallId),
			"output": chat_item.Message,
		}

	var is_assistant := chat_item.Role == ChatHistoryItem.ChatRole.ASSISTANT or chat_item.Role == ChatHistoryItem.ChatRole.MODEL

	# Handle assistant messages with tool calls
	if is_assistant and chat_item.IsToolCall and not chat_item.ToolCalls.is_empty():
		# Return individual function_call items for each tool call
		# The Responses API expects these as separate input items
		var items: Array = []

		# Replay this turn's raw reasoning items (encrypted_content) so the model
		# retains its chain of thought across tool calls. Reasoning items must
		# precede the function_call items. SAME-MODEL ONLY — replaying another
		# model's reasoning items would 400; ReasoningRaw is transient so it is
		# empty for reloaded history (only live in-loop turns carry it).
		if chat_item.ModelName == model_name:
			for r_item in chat_item.ReasoningRaw:
				items.append(r_item)

		# Add text content as a message if present
		if not chat_item.Message.is_empty():
			items.append({
				"type": "message",
				"role": "assistant",
				"content": [{"type": "text", "text": chat_item.Message}]
			})

		for tool_call in chat_item.ToolCalls:
			var args = tool_call.get("arguments", {})
			var args_string: String
			if args is String:
				args_string = args
			else:
				args_string = JSON.stringify(args)

			items.append({
				"type": "function_call",
				"call_id": sanitize_tool_id(tool_call.get("id", "")),
				"name": tool_call.get("name", ""),
				"arguments": args_string,
			})

		# If only one item, return it directly; otherwise the caller
		# needs to handle arrays (will be flattened in generate_content)
		if items.size() == 1:
			return items[0]
		return items

	# Build content based on role
	# Use standard "text"/"image_url" content types for cross-provider compatibility.
	# The ChatGPT-specific conversion happens in generate_content().
	var role: String

	match chat_item.Role:
		ChatHistoryItem.ChatRole.USER:
			role = "user"
		ChatHistoryItem.ChatRole.ASSISTANT, ChatHistoryItem.ChatRole.MODEL:
			role = "assistant"
		ChatHistoryItem.ChatRole.SYSTEM:
			# System messages are handled via the instructions field
			return null
		_:
			role = "user"

	# Collect text and image notes separately: text is folded into one block,
	# images ride beside it as their own content parts.
	var text_notes := PackedStringArray()
	var image_notes: Array[Image] = []
	for note: Variant in chat_item.InjectedNotes:
		if note is String:
			text_notes.append(note)
		elif note is Image:
			image_notes.append(note)

	var notes_section := ""
	if not text_notes.is_empty():
		notes_section = "### Reference Information ###\n"
		notes_section += "\n\n".join(text_notes)
		notes_section += "\n### End Reference Information ###\n\n"

	var full_text := "%s%s" % [notes_section, chat_item.Message]
	full_text = full_text.strip_edges()

	var content: Array = [{"type": "text", "text": full_text}]

	# Images use the standard "image_url" block for cross-provider consistency;
	# _convert_content_types() turns it into the Responses API "input_image" part
	# at request time. Only an input (user) message may carry image parts — the
	# API rejects them inside an assistant message, whose parts are output_text.
	if role == "user":
		for img: Image in image_notes:
			content.append({
				"type": "image_url",
				"image_url": {"url": _png_data_url(img)}
			})

	return {
		"type": "message",
		"role": role,
		"content": content
	}


## Encode an image as a PNG base64 data URL, the form the Responses API accepts
## for inline image input.
func _png_data_url(img: Image) -> String:
	return "data:image/png;base64,%s" % Marshalls.raw_to_base64(img.save_png_to_buffer())


## Convert standard "text"/"image_url" content types to ChatGPT Responses
## API-specific types. Format() uses the standard spellings for cross-provider
## compatibility; this converts at API call time.
func _convert_content_types(item: Variant) -> Variant:
	if not item is Dictionary:
		return item
	# Only convert "message" type items that have content arrays
	if item.get("type", "") != "message":
		return item
	var content: Variant = item.get("content", [])
	if not content is Array:
		return item
	var role: String = item.get("role", "user")
	var target_type: String = "input_text" if role == "user" else "output_text"
	var new_content: Array = []
	for block in content:
		if block is Dictionary and block.get("type", "") == "text":
			new_content.append({"type": target_type, "text": block.get("text", "")})
		elif block is Dictionary and block.get("type", "") == "image_url":
			# The Responses API takes the data URL as a bare string under
			# "image_url", not the nested {"url": ...} object other APIs use.
			var url_field: Variant = block.get("image_url", "")
			var data_url: String = str(url_field.get("url", "")) if url_field is Dictionary else str(url_field)
			new_content.append({"type": "input_image", "image_url": data_url})
		else:
			new_content.append(block)
	var result: Dictionary = item.duplicate()
	result["content"] = new_content
	return result


func wrap_memory(item: Note) -> Variant:
	if item.type == Note.Type.IMAGE:
		return (item.get_controls_container() as NoteImageControls).image
	elif item.type == Note.Type.TEXT:
		return (item.get_controls_container() as NoteTextControls).content
	else:
		push_warning("Tried to wrap memory but the given note type is not implemented")
	return ""


func estimate_tokens(input: String) -> int:
	return roundi(input.get_slice_count(" ") * 1.335)


func estimate_tokens_from_prompt(input: Array[Variant]):
	var tokens: float = 0.0
	for item: Variant in input:
		if item is Dictionary:
			var content = item.get("content", [])
			if content is Array:
				for part in content:
					if part is Dictionary and part.get("type", "").ends_with("_text"):
						tokens += estimate_tokens(part.get("text", ""))
			elif content is String:
				tokens += estimate_tokens(content)
	return tokens


func continue_partial_response(_partial_chi: ChatHistoryItem):
	var chi = ChatHistoryItem.new(ChatHistoryItem.PartType.TEXT, ChatHistoryItem.ChatRole.USER)
	chi.Message = "finish"
	return chi


# ============================================================================
# Dynamic Model Factory
# ============================================================================

static func create_from_config(config: Dictionary, manager: ChatGPTModelManager = null) -> ChatGPTProvider:
	var provider := ChatGPTProvider.new()
	provider.apply_model_config(config, manager)
	return provider


func apply_model_config(config: Dictionary, manager: ChatGPTModelManager = null) -> void:
	catalog_manager = manager
	model_name = config.get("model_name", model_name)
	display_name = config.get("display_name", model_name)
	short_name = config.get("short_name", "CG")
	input_token_cost = config.get("input_token_cost", 0.0)
	output_token_cost = config.get("output_token_cost", 0.0)
	reasoning_effort = str(config.get("default_reasoning_level", ""))
	supported_reasoning_levels = config.get("supported_reasoning_levels", [])
	supports_reasoning_summaries = bool(config.get("supports_reasoning_summaries", false))
	default_reasoning_summary = str(config.get("default_reasoning_summary", "auto"))
	support_verbosity = bool(config.get("support_verbosity", false))
	default_verbosity = config.get("default_verbosity", null)
	additional_speed_tiers = config.get("additional_speed_tiers", [])
	input_modalities = config.get("input_modalities", ["text", "image"])
	supports_parallel_tool_calls = bool(config.get("supports_parallel_tool_calls", false))
	supports_search_tool = bool(config.get("supports_search_tool", false))
	web_search_tool_type = str(config.get("web_search_tool_type", "text"))
	apply_patch_tool_type = config.get("apply_patch_tool_type", null)
	experimental_supported_tools = config.get("experimental_supported_tools", [])
	raw_model_info = config.get("raw_model_info", {})
	is_reasoning_model = not supported_reasoning_levels.is_empty() or not reasoning_effort.is_empty()
	supports_image_generation = ChatGPTModelManager.supports_image_generation(config)
	var max_ctx = config.get("max_context_window", config.get("context_window", null))
	if max_ctx != null:
		default_context = int(max_ctx)

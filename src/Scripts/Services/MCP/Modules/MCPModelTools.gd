class_name MCPModelTools
extends MCPToolModule
## MCP tool module for Model management, Cost tracking, Meta (tool sets), and Utility tools.
## Combines _register_model_tools, _register_cost_tools, _register_meta_tools,
## and _register_utility_tools from MinervaMCPServer.


func get_tool_names() -> Array[String]:
	return [
		"minerva_list_models",
		"minerva_add_model",
		"minerva_update_model",
		"minerva_remove_model",
		"minerva_refresh_chatgpt_models",
		"minerva_chatgpt_image_gen",
		"minerva_get_cost_summary",
		"minerva_get_chat_cost",
		"minerva_set_budget",
		"minerva_extend_budget",
		"minerva_list_tool_sets",
		"minerva_enable_tool_sets",
		"minerva_disable_tool_sets",
		"minerva_clock",
	]


func register_tools() -> void:
	# Model management tools
	server._register_tool("minerva_list_models",
		"List enabled chat providers, or enabled models for a provider. Core models include their stable model_spec and generation schema. Use provider=plugin for registered plugin chat entries.",
		{"type": "object", "properties": {"provider": {"type": "string", "description": "Provider key; omit to list providers"}}}, "models")

	server._register_tool("minerva_add_model",
		"Add a new dynamic model to a provider. The model will be available for use in chats immediately and persists across restarts.",
		{
			"type": "object",
			"properties": {
				"provider": {
					"type": "string",
					"enum": ["anthropic", "openai", "google", "openrouter", "local", "chatgpt"],
					"description": "The provider to add the model to"
				},
				"model_name": {
					"type": "string",
					"description": "The API model ID (e.g., 'claude-sonnet-5-5', 'gpt-5.2', 'gemini-3-flash')"
				},
				"display_name": {
					"type": "string",
					"description": "Human-readable display name (defaults to model_name)"
				},
				"short_name": {
					"type": "string",
					"description": "Short abbreviation for the model (e.g., 'CO', 'G5'). Auto-generated if not provided."
				},
				"input_token_cost": {
					"type": "number",
					"description": "Cost per million input tokens in USD (default: 0)"
				},
				"output_token_cost": {
					"type": "number",
					"description": "Cost per million output tokens in USD (default: 0)"
				},
				"cached_input_token_cost": {
					"type": ["number", "null"],
					"minimum": 0,
					"description": "Anthropic only. USD per million cache-read tokens. Omit or pass null to use the input price."
				},
				"cache_write_token_cost": {
					"type": ["number", "null"],
					"minimum": 0,
					"description": "Anthropic only. USD per million five-minute cache-write tokens. Omit or pass null to use 1.25 times the input price."
				},
				"is_reasoning_model": {
					"type": "boolean",
					"description": "Whether this is a reasoning/thinking model (default: false)"
				}
			},
			"required": ["provider", "model_name"]
		}
	, "models")

	server._register_tool("minerva_update_model",
		"Update fields on an existing dynamic model. Only user-added dynamic models can be updated (not built-in models).",
		{
			"type": "object",
			"properties": {
				"model_id": {
					"type": "integer",
					"description": "The dynamic model ID to update"
				},
				"display_name": {
					"type": "string",
					"description": "New display name"
				},
				"short_name": {
					"type": "string",
					"description": "New short abbreviation"
				},
				"input_token_cost": {
					"type": "number",
					"description": "New cost per million input tokens in USD"
				},
				"output_token_cost": {
					"type": "number",
					"description": "New cost per million output tokens in USD"
				},
				"cached_input_token_cost": {
					"type": ["number", "null"],
					"minimum": 0,
					"description": "Anthropic only. USD per million cache-read tokens. Omit to keep the stored rate or pass null to inherit the input price."
				},
				"cache_write_token_cost": {
					"type": ["number", "null"],
					"minimum": 0,
					"description": "Anthropic only. USD per million five-minute cache-write tokens. Omit to keep the stored rate or pass null to inherit 1.25 times the input price."
				},
				"is_reasoning_model": {
					"type": "boolean",
					"description": "Whether this is a reasoning/thinking model"
				}
			},
			"required": ["model_id"]
		}
	, "models")

	server._register_tool("minerva_remove_model",
		"Remove a dynamic model. Only user-added dynamic models can be removed (not built-in models). The model will no longer appear in the model selector.",
		{
			"type": "object",
			"properties": {
				"model_id": {
					"type": "integer",
					"description": "The dynamic model ID to remove"
				}
			},
			"required": ["model_id"]
		}
	, "models")

	server._register_tool("minerva_refresh_chatgpt_models",
		"Discover ChatGPT/Codex models and refresh metadata for selected models. Returns available models without registering them; use minerva_add_model to select a model.",
		{
			"type": "object",
			"properties": {},
			"required": []
		}
	, "models")

	server._register_tool("minerva_chatgpt_image_gen",
		"Generate an image through the signed-in ChatGPT backend using the hosted image_generation tool. Returns the saved PNG path and metadata.",
		{
			"type": "object",
			"properties": {
				"prompt": {
					"type": "string",
					"description": "Image prompt"
				},
				"model_id": {
					"type": "integer",
					"description": "Optional ChatGPT dynamic model ID from minerva_list_models. If omitted, Minerva picks a configured ChatGPT model."
				},
				"model_name": {
					"type": "string",
					"description": "Optional ChatGPT model name/display name/catalog key to use when model_id is omitted."
				},
				"size": {
					"type": "string",
					"description": "Optional output size such as 1024x1024, if accepted by the ChatGPT backend."
				},
				"quality": {
					"type": "string",
					"description": "Optional quality such as auto, low, medium, or high."
				},
				"background": {
					"type": "string",
					"description": "Optional background setting such as auto, opaque, or transparent."
				},
				"output_format": {
					"type": "string",
					"description": "Optional output format. Defaults to png."
				},
				"return_base64": {
					"type": "boolean",
					"description": "If true, include the generated PNG as base64 in the tool result."
				}
			},
			"required": ["prompt"]
		}
	, "models")

	# Cost tracking tools
	server._register_tool("minerva_get_cost_summary",
		"Get a cost summary for API usage over a time period, optionally filtered by provider. Shows total cost, token counts, and breakdowns by provider and model.",
		{
			"type": "object",
			"properties": {
				"period": {
					"type": "string",
					"enum": ["today", "week", "month", "all"],
					"description": "Time period to summarize (default: today)"
				},
				"provider": {
					"type": "string",
					"description": "Filter to a specific provider name (e.g., 'Anthropic', 'OpenAI', 'Google')"
				}
			},
			"required": []
		}
	, "costs")

	server._register_tool("minerva_get_chat_cost",
		"Get the cost breakdown for a specific chat, including token counts, total cost, and budget status if a budget is set.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The chat UUID to get costs for"
				}
			},
			"required": ["chat_id"]
		}
	, "costs")

	server._register_tool("minerva_set_budget",
		"Set a spending budget for a chat. When the budget is exceeded, API calls for that chat will be blocked until the budget is extended.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The chat UUID to set a budget for"
				},
				"budget_usd": {
					"type": "number",
					"description": "Budget amount in USD (e.g., 5.0 for a $5 budget)"
				},
				"warn_pct": {
					"type": "number",
					"description": "Warning threshold as a fraction (default: 0.8 = warn at 80%)"
				},
				"period": {
					"type": "string",
					"enum": ["hour", "day", "week", "month"],
					"description": "Budget time period (default: day). Spend is calculated over a rolling window."
				}
			},
			"required": ["chat_id", "budget_usd"]
		}
	, "costs")

	server._register_tool("minerva_extend_budget",
		"Add additional funds to an existing chat budget. If no budget exists, creates one with the specified amount.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The chat UUID to extend the budget for"
				},
				"additional_usd": {
					"type": "number",
					"description": "Amount in USD to add to the budget"
				}
			},
			"required": ["chat_id", "additional_usd"]
		}
	, "costs")

	# Meta tools (tool set management)
	server._register_tool("minerva_list_tool_sets",
		"List ordinary tool sets with their counts, this chat's effective sets and override, and the current defaults. No calling chat means an unfiltered external caller. Tool sets group related tools (e.g., 'autocoder', 'spreadsheet', 'chat'). Use this to discover what sets are available before enabling/disabling them.",
		{
			"type": "object",
			"properties": {},
			"required": []
		}
	, "meta")

	server._register_tool("minerva_enable_tool_sets",
		"Replace the calling chat's tool-set override for future requests. Meta and unscoped tools always pass. Pass an empty array to inherit skills and defaults. Requires a calling chat.",
		{
			"type": "object",
			"properties": {
				"sets": {
					"type": "array",
					"items": {"type": "string"},
					"description": "List of tool set names to enable (e.g., ['autocoder', 'chat']). Pass empty array to inherit skills and defaults."
				}
			},
			"required": ["sets"]
		}
	, "meta")

	server._register_tool("minerva_disable_tool_sets",
		"Remove ordinary tool sets from the calling chat's effective sets for future requests. Meta and unscoped tools always pass; disabling the last ordinary set leaves meta only. Requires a calling chat.",
		{
			"type": "object",
			"properties": {
				"sets": {
					"type": "array",
					"items": {"type": "string"},
					"description": "List of tool set names to disable (e.g., ['editor', 'video'])"
				}
			},
			"required": ["sets"]
		}
	, "meta")

	# Utility tools
	server._register_tool("minerva_clock",
		"Get a Unix timestamp. Three modes: (1) No arguments = current time. (2) delta_seconds = relative to now (negative for past, e.g. -300 for 5 minutes ago). (3) year/month/day/hour/minute/second = absolute date/time conversion.",
		{
			"type": "object",
			"properties": {
				"delta_seconds": {
					"type": "integer",
					"description": "Offset from current time in seconds. Negative for past (e.g. -300 = 5 minutes ago), positive for future (e.g. 3600 = 1 hour from now)."
				},
				"year": {
					"type": "integer",
					"description": "Year (e.g. 2026). Use year/month/day for absolute time conversion."
				},
				"month": {
					"type": "integer",
					"description": "Month (1-12)"
				},
				"day": {
					"type": "integer",
					"description": "Day of month (1-31)"
				},
				"hour": {
					"type": "integer",
					"description": "Hour (0-23), default 0"
				},
				"minute": {
					"type": "integer",
					"description": "Minute (0-59), default 0"
				},
				"second": {
					"type": "integer",
					"description": "Second (0-59), default 0"
				}
			},
			"required": []
		}
	, "utility")


func handle_with_context(tool_name: String, arguments: Dictionary, context: MCPExecutionContext) -> Dictionary:
	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
	match tool_name:
		"minerva_list_tool_sets": return _list_tool_sets(arguments, history)
		"minerva_enable_tool_sets": return _enable_tool_sets(arguments, history)
		"minerva_disable_tool_sets": return _disable_tool_sets(arguments, history)
	return await handle(tool_name, arguments)


func handle(tool_name: String, arguments: Dictionary) -> Dictionary:
	match tool_name:
		"minerva_list_models": return _list_models(arguments)
		"minerva_add_model": return _add_model(arguments)
		"minerva_update_model": return _update_model(arguments)
		"minerva_remove_model": return _remove_model(arguments)
		"minerva_refresh_chatgpt_models": return await _refresh_chatgpt_models()
		"minerva_chatgpt_image_gen": return await _chatgpt_image_gen(arguments)
		"minerva_get_cost_summary": return _get_cost_summary(arguments)
		"minerva_get_chat_cost": return _get_chat_cost(arguments)
		"minerva_set_budget": return _set_budget(arguments)
		"minerva_extend_budget": return _extend_budget(arguments)
		"minerva_list_tool_sets": return _list_tool_sets(arguments)
		"minerva_enable_tool_sets": return _enable_tool_sets(arguments)
		"minerva_disable_tool_sets": return _disable_tool_sets(arguments)
		"minerva_clock": return _clock(arguments)
	return MCPToolUtils.error("Unknown tool: %s" % tool_name)


#region Model Handlers

func _get_provider_name_for_enum(provider_enum) -> String:
	match provider_enum:
		SingletonObject.API_PROVIDER.ANTHROPIC:
			return "anthropic"
		SingletonObject.API_PROVIDER.OPENAI:
			return "openai"
		SingletonObject.API_PROVIDER.GOOGLE:
			return "google"
		SingletonObject.API_PROVIDER.OPENROUTER:
			return "openrouter"
		SingletonObject.API_PROVIDER.LOCAL:
			return "local"
		SingletonObject.API_PROVIDER.CLAUDE_CODE:
			return "claude_code"
		SingletonObject.API_PROVIDER.TURNROCK:
			return "turnrock"
		SingletonObject.API_PROVIDER.CHATGPT:
			return "chatgpt"
		_:
			return "unknown"


func _get_manager_for_provider_string(provider: String):
	match provider:
		"anthropic":
			return SingletonObject.anthropic_model_manager
		"openai":
			return SingletonObject.openai_model_manager
		"google":
			return SingletonObject.google_model_manager
		"openrouter":
			return SingletonObject.openrouter_model_manager
		"local":
			return SingletonObject.local_model_manager
		"chatgpt":
			return SingletonObject.chatgpt_model_manager
		_:
			return null


func _list_models(args: Dictionary) -> Dictionary:
	var key: String = str(args.get("provider", ""))
	if key.is_empty():
		return MCPToolUtils.success({"providers": ModelResolver.list_providers()})
	return MCPToolUtils.success({"provider": key, "models": ModelResolver.list_models(key)})


func _refresh_chatgpt_models() -> Dictionary:
	if SingletonObject.chatgpt_model_manager == null:
		return MCPToolUtils.error("ChatGPT model manager not initialized")
	var result: Dictionary = await SingletonObject.chatgpt_model_manager.refresh_from_account(SingletonObject.get_tree())
	if not result.get("success", false):
		return MCPToolUtils.error(str(result.get("error", "ChatGPT model refresh failed")))
	return result


func _chatgpt_image_gen(args: Dictionary) -> Dictionary:
	var required = MCPToolUtils.check_required(args, ["prompt"])
	if required != null:
		return required

	var prompt: String = str(args.get("prompt", "")).strip_edges()
	var provider_result := _resolve_chatgpt_image_provider(args)
	if provider_result.has("error"):
		return MCPToolUtils.error(str(provider_result["error"]))

	var provider: ChatGPTProvider = provider_result["provider"]
	var options := {
		"output_format": str(args.get("output_format", "png")),
	}
	for key in ["size", "quality", "background", "action", "partial_images"]:
		if args.has(key):
			var value = args[key]
			if not (value is String and value.strip_edges().is_empty()):
				options[key] = value

	var attached_provider := false
	if not provider.is_inside_tree():
		SingletonObject.add_child(provider)
		attached_provider = true
		await SingletonObject.get_tree().process_frame

	var response: BotResponse = await provider.generate_image(prompt, options)
	if attached_provider:
		provider.queue_free()
	if response == null:
		return MCPToolUtils.error("ChatGPT image generation returned no response")
	if not response.error.is_empty():
		return MCPToolUtils.error(response.error)
	if response.image == null:
		var details := response.text.strip_edges()
		if details.is_empty():
			details = "No image_generation_call result was returned."
		return MCPToolUtils.error("ChatGPT returned no generated image. %s" % details)

	var image: Image = response.image
	var output_path := ""
	if image.has_meta("output_path"):
		output_path = str(image.get_meta("output_path"))
	var absolute_path := output_path
	if output_path.begins_with("user://") or output_path.begins_with("res://"):
		absolute_path = ProjectSettings.globalize_path(output_path)

	var result := MCPToolUtils.success({
		"path": output_path,
		"absolute_path": absolute_path,
		"width": image.get_width(),
		"height": image.get_height(),
		"model": provider.model_name,
		"display_name": provider.display_name,
		"response_id": str(response.id),
		"revised_prompt": str(image.get_meta("caption", "")),
		"content_type": "image/png",
	})
	if provider.has_meta("dynamic_model_id"):
		result["model_id"] = int(provider.get_meta("dynamic_model_id"))
	if bool(args.get("return_base64", false)):
		var png_buffer := image.save_png_to_buffer()
		if png_buffer.is_empty():
			return MCPToolUtils.error("Generated image could not be encoded as PNG")
		result["image_base64"] = Marshalls.raw_to_base64(png_buffer)
	return result


func _resolve_chatgpt_image_provider(args: Dictionary) -> Dictionary:
	var model_id := MCPToolUtils.coerce_int(args.get("model_id", 0), 0)
	if model_id > 0:
		var provider = SingletonObject.create_dynamic_provider(model_id)
		if provider == null:
			return {"error": "ChatGPT model_id not found: %d" % model_id}
		if not provider is ChatGPTProvider:
			provider.free()
			return {"error": "model_id %d is not a ChatGPT model" % model_id}
		return {"provider": provider}

	var manager = SingletonObject.chatgpt_model_manager
	var model_name := str(args.get("model_name", "")).strip_edges()
	if manager != null and not model_name.is_empty():
		for config in manager.models:
			if _chatgpt_config_matches_name(config, model_name):
				return {"provider": _provider_from_chatgpt_config(config)}
		return {"error": "ChatGPT model not found: %s" % model_name}

	if manager != null:
		for config in manager.models:
			if _chatgpt_config_supports_image_generation(config):
				return {"provider": _provider_from_chatgpt_config(config)}
		for config in manager.models:
			if "image" in config.get("input_modalities", []):
				return {"provider": _provider_from_chatgpt_config(config)}
		if not manager.models.is_empty():
			return {"provider": _provider_from_chatgpt_config(manager.models[0])}

	return {"provider": SingletonObject.ChatGPTProviderScript.new()}


func _provider_from_chatgpt_config(config: Dictionary) -> ChatGPTProvider:
	var model_id := MCPToolUtils.coerce_int(config.get("id", 0), 0)
	if model_id > 0:
		var provider = SingletonObject.create_dynamic_provider(model_id)
		if provider is ChatGPTProvider:
			return provider
		if provider != null:
			provider.free()
	var fallback: ChatGPTProvider = SingletonObject.ChatGPTProviderScript.create_from_config(config)
	return fallback


func _chatgpt_config_matches_name(config: Dictionary, model_name: String) -> bool:
	var needle := model_name.to_lower()
	for key in ["model_name", "display_name", "catalog_key"]:
		if str(config.get(key, "")).to_lower() == needle:
			return true
	return false


func _chatgpt_config_supports_image_generation(config: Dictionary) -> bool:
	var tool_lists := [
		config.get("experimental_supported_tools", []),
		config.get("supported_tools", []),
		config.get("tools", []),
	]
	var raw: Dictionary = config.get("raw_model_info", {})
	tool_lists.append(raw.get("experimental_supported_tools", []))
	tool_lists.append(raw.get("supported_tools", []))
	tool_lists.append(raw.get("tools", []))
	for tools in tool_lists:
		if not tools is Array:
			continue
		for tool in tools:
			if _chatgpt_tool_is_image_generation(tool):
				return true
	return false


func _chatgpt_tool_is_image_generation(tool: Variant) -> bool:
	if tool is String:
		return str(tool).to_lower() == "image_generation"
	if tool is Dictionary:
		var tool_name := str(tool.get("type", tool.get("name", ""))).to_lower()
		return tool_name == "image_generation"
	return false


func _add_model(args: Dictionary) -> Dictionary:
	var provider: String = args.get("provider", "")
	if provider.is_empty():
		return MCPToolUtils.error("provider is required")
	var model_name: String = args.get("model_name", "")
	if model_name.is_empty():
		return MCPToolUtils.error("model_name is required")

	var manager = _get_manager_for_provider_string(provider)
	if manager == null:
		return MCPToolUtils.error("Unknown provider: %s" % provider)

	var display_name: String = args.get("display_name", model_name)
	var short_name: String = args.get("short_name", "")
	if short_name.is_empty():
		# Auto-generate: first letter of each word, uppercase
		var parts: PackedStringArray = display_name.split(" ")
		for part in parts:
			if not part.is_empty():
				short_name += part[0].to_upper()
		if short_name.is_empty():
			short_name = model_name.left(2).to_upper()

	var config: Dictionary = {
		"model_name": model_name,
		"display_name": display_name,
		"short_name": short_name,
		"input_token_cost": args.get("input_token_cost", 0.0),
		"output_token_cost": args.get("output_token_cost", 0.0),
	}

	# Anthropic and OpenRouter need api_model_id
	if provider == "anthropic" or provider == "openrouter":
		config["api_model_id"] = model_name

	# Reasoning model flag (OpenAI, OpenRouter)
	if args.has("is_reasoning_model"):
		config["is_reasoning_model"] = args.get("is_reasoning_model", false)

	var cache_prices := _apply_cache_prices(args, config, provider == "anthropic")
	if not cache_prices.success:
		return cache_prices

	var model_id: int = manager.add_model(config)
	return {"success": true, "model_id": model_id, "message": "Model '%s' added to %s" % [display_name, provider]}


func _update_model(args: Dictionary) -> Dictionary:
	var model_id: int = args.get("model_id", -1)
	if model_id < 0:
		return MCPToolUtils.error("model_id is required")
	if model_id < SingletonObject.DYNAMIC_MODEL_ID_BASE:
		return MCPToolUtils.error("Cannot update built-in model (id %d). Only dynamic models can be updated." % model_id)

	var manager = SingletonObject.get_model_manager_for_id(model_id)
	if manager == null:
		return MCPToolUtils.error("No model manager found for model_id %d" % model_id)
	if manager is SelectedModelManager:
		var selections: SelectedModelManager = manager
		if not selections.is_selected(model_id):
			return MCPToolUtils.error("Model %d is no longer selected. Add it again to edit its preferences." % model_id)

	var existing: Dictionary = manager.get_model(model_id)
	if existing.is_empty():
		return MCPToolUtils.error("Model with id %d not found" % model_id)

	# Work on a copy so an invalid cache price does not mutate the live model.
	existing = existing.duplicate(true)
	var anthropic: bool = manager == SingletonObject.anthropic_model_manager
	var cache_prices := _apply_cache_prices(args, existing, anthropic)
	if not cache_prices.success:
		return cache_prices

	var updatable_fields: Array = ["display_name", "short_name", "input_token_cost", "output_token_cost", "is_reasoning_model"]
	var updated: bool = cache_prices.changed
	for field in updatable_fields:
		if args.has(field):
			existing[field] = args[field]
			updated = true

	if not updated:
		if anthropic:
			updatable_fields.append_array(AnthropicProvider.CACHE_PRICE_KEYS)
		return MCPToolUtils.error("No updatable fields provided. Updatable fields: %s" % str(updatable_fields))

	manager.update_model(model_id, existing)
	return {"success": true, "model_id": model_id, "message": "Model %d updated" % model_id}


static func _apply_cache_prices(args: Dictionary, config: Dictionary, anthropic: bool) -> Dictionary:
	var changed := false
	for key: String in AnthropicProvider.CACHE_PRICE_KEYS:
		if not args.has(key):
			continue
		if not anthropic:
			return {"success": false, "error": "%s is only available for Anthropic models." % key}
		var value: Variant = args[key]
		if value == null:
			config.erase(key)
		else:
			var rate: float = value if value is int or value is float else -1.0
			if not is_finite(rate) or rate < 0.0:
				return {"success": false, "error": "%s must be a non-negative finite number or null." % key}
			config[key] = rate
		changed = true
	return {"success": true, "changed": changed}


func _remove_model(args: Dictionary) -> Dictionary:
	var model_id: int = args.get("model_id", -1)
	if model_id < 0:
		return MCPToolUtils.error("model_id is required")
	if model_id < SingletonObject.DYNAMIC_MODEL_ID_BASE:
		return MCPToolUtils.error("Cannot remove built-in model (id %d). Only dynamic models can be removed." % model_id)

	var manager = SingletonObject.get_model_manager_for_id(model_id)
	if manager == null:
		return MCPToolUtils.error("No model manager found for model_id %d" % model_id)
	if manager is SelectedModelManager:
		var selections: SelectedModelManager = manager
		if not selections.is_selected(model_id):
			return MCPToolUtils.error("Model %d is already absent from selected models." % model_id)

	var existing: Dictionary = manager.get_model(model_id)
	if existing.is_empty():
		return MCPToolUtils.error("Model with id %d not found" % model_id)

	var display_name: String = existing.get("display_name", str(model_id))
	manager.remove_model(model_id)
	return {"success": true, "model_id": model_id, "message": "Model '%s' (id %d) removed" % [display_name, model_id]}

#endregion


#region Cost Handlers

func _get_cost_summary(args: Dictionary) -> Dictionary:
	if not SingletonObject.cost_tracker:
		return MCPToolUtils.error("Cost tracker not initialized")
	var period: String = args.get("period", "today")
	var provider_filter: String = args.get("provider", "")
	var summary: Dictionary = SingletonObject.cost_tracker.get_cost_summary(period, provider_filter)
	summary["success"] = true
	return summary


func _get_chat_cost(args: Dictionary) -> Dictionary:
	if not SingletonObject.cost_tracker:
		return MCPToolUtils.error("Cost tracker not initialized")
	var chat_id: String = args.get("chat_id", "")
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")
	var result: Dictionary = SingletonObject.cost_tracker.get_cost_for_chat(chat_id)
	var history = MCPToolUtils.find_chat_by_id(chat_id)
	if history and not history.AgentContextTelemetry.is_empty():
		result["agent_context"] = history.AgentContextTelemetry
	result["success"] = true
	result["chat_id"] = chat_id
	return result


func _set_budget(args: Dictionary) -> Dictionary:
	if not SingletonObject.cost_tracker:
		return MCPToolUtils.error("Cost tracker not initialized")
	var chat_id: String = args.get("chat_id", "")
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")
	var budget_usd: float = args.get("budget_usd", 0.0)
	if budget_usd <= 0:
		return MCPToolUtils.error("budget_usd must be positive")
	var warn_pct: float = args.get("warn_pct", 0.8)
	var period: String = args.get("period", "day")
	if period not in SingletonObject.cost_tracker.BUDGET_PERIODS:
		return MCPToolUtils.error("Invalid period. Must be one of: hour, day, week, month")
	var previous: float = SingletonObject.cost_tracker.set_budget(chat_id, budget_usd, warn_pct, period)
	return {
		"success": true,
		"chat_id": chat_id,
		"budget_usd": budget_usd,
		"warn_pct": warn_pct,
		"period": period,
		"previous_budget": previous,
		"message": "Budget set to $%.2f/%s for chat %s" % [budget_usd, period, chat_id],
	}


func _extend_budget(args: Dictionary) -> Dictionary:
	if not SingletonObject.cost_tracker:
		return MCPToolUtils.error("Cost tracker not initialized")
	var chat_id: String = args.get("chat_id", "")
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")
	var additional_usd: float = args.get("additional_usd", 0.0)
	if additional_usd <= 0:
		return MCPToolUtils.error("additional_usd must be positive")
	var new_total: float = SingletonObject.cost_tracker.extend_budget(chat_id, additional_usd)
	return {
		"success": true,
		"chat_id": chat_id,
		"added_usd": additional_usd,
		"new_total_budget": new_total,
		"message": "Budget extended by $%.2f to $%.2f for chat %s" % [additional_usd, new_total, chat_id],
	}

#endregion


#region Meta Handlers

func _tool_set_manager() -> MCPManager:
	var host: MinervaMCPServer = server
	var manager: MCPManager = host.mcp_manager
	return manager


func _list_tool_sets(_args: Dictionary, history: ServiceHistory = null) -> Dictionary:
	var manager: MCPManager = _tool_set_manager()
	var sets: Array[String] = manager._effective_tool_sets_for_history(history)
	var override: Array[String] = []
	if history != null:
		override.assign(history.ToolSetOverride)
	return {"success": true, "tool_sets": manager.get_tool_set_counts(),
		"enabled_sets": sets, "all_enabled": sets.is_empty(),
		"default_sets": manager.get_default_tool_sets(),
		"override": override}


func _enable_tool_sets(args: Dictionary, history: ServiceHistory = null) -> Dictionary:
	if history == null:
		return MCPToolUtils.error("calling chat required")
	var sets: Array[String] = []
	var requested: Array = args.get("sets", [])
	sets.assign(requested)
	history.ToolSetOverride = sets
	return _list_tool_sets({}, history)


func _disable_tool_sets(args: Dictionary, history: ServiceHistory = null) -> Dictionary:
	if history == null:
		return MCPToolUtils.error("calling chat required")
	var disabled: Array = args.get("sets", [])
	if disabled.is_empty():
		return MCPToolUtils.error("sets array required and must not be empty")
	var manager: MCPManager = _tool_set_manager()
	var sets: Array[String] = manager._effective_tool_sets_for_history(history).duplicate()
	if sets.is_empty():
		sets.assign(manager.get_tool_set_counts().keys())
	# Remove selected sets even when their plugin is currently unregistered.
	for tool_set_key: String in sets.duplicate():
		if tool_set_key in disabled:
			sets.erase(tool_set_key)
	if sets.is_empty():
		sets.append("meta")
	history.ToolSetOverride = sets
	var result: Dictionary = _list_tool_sets({}, history)
	result["disabled"] = disabled
	return result

#endregion


#region Utility Handlers

func _clock(arguments: Dictionary) -> Dictionary:
	var unix_now := int(Time.get_unix_time_from_system())

	# Mode 1: delta_seconds — relative to now
	if arguments.has("delta_seconds"):
		var delta := MCPToolUtils.coerce_int(arguments.get("delta_seconds", 0))
		var target_ts := unix_now + delta
		var delta_dt := Time.get_datetime_dict_from_unix_time(target_ts)
		return {
			"success": true,
			"unix_timestamp": target_ts,
			"datetime": "%04d-%02d-%02dT%02d:%02d:%02d" % [delta_dt.year, delta_dt.month, delta_dt.day, delta_dt.hour, delta_dt.minute, delta_dt.second],
			"timezone": "UTC",
			"now_unix": unix_now,
			"delta_seconds": delta
		}

	# Mode 2: absolute date/time
	if arguments.has("year"):
		var abs_dt := {
			"year": MCPToolUtils.coerce_int(arguments.get("year", 1970)),
			"month": MCPToolUtils.coerce_int(arguments.get("month", 1)),
			"day": MCPToolUtils.coerce_int(arguments.get("day", 1)),
			"hour": MCPToolUtils.coerce_int(arguments.get("hour", 0)),
			"minute": MCPToolUtils.coerce_int(arguments.get("minute", 0)),
			"second": MCPToolUtils.coerce_int(arguments.get("second", 0)),
		}
		var unix_ts := Time.get_unix_time_from_datetime_dict(abs_dt)
		return {
			"success": true,
			"unix_timestamp": int(unix_ts),
			"datetime": "%04d-%02d-%02dT%02d:%02d:%02d" % [abs_dt.year, abs_dt.month, abs_dt.day, abs_dt.hour, abs_dt.minute, abs_dt.second],
			"timezone": "UTC"
		}

	# Mode 3: no arguments — current local time
	var dt := Time.get_datetime_dict_from_system(false)
	var tz := Time.get_time_zone_from_system()
	var tz_name: String = tz.get("name", "Local")
	return {
		"success": true,
		"unix_timestamp": unix_now,
		"datetime": "%04d-%02d-%02dT%02d:%02d:%02d" % [dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second],
		"timezone": tz_name
	}

#endregion

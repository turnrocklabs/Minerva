class_name MCPChatTools
extends MCPToolModule
## MCP tool module for Chat domain tools.
## Handles create/send/read/close chat operations, system prompts,
## agent mode configuration, and ledger/compact tools.

const ExecutionContext = preload("res://Scripts/Services/MCP/MCPExecutionContext.gd")


func get_tool_names() -> Array[String]:
	return [
		"minerva_create_chat",
		"minerva_create_focused_chat",
		"minerva_set_chat_model",
		"minerva_set_system_prompt",
		"minerva_set_agent_mode",
		"minerva_send_message",
		"minerva_left_pane_view",
		"minerva_get_chat_history",
		"minerva_get_chat_messages",
		"minerva_get_tool_calls",
		"minerva_list_chats",
		"minerva_close_chat",
		"minerva_list_ledger_entries",
		"minerva_get_ledger_entry",
		"minerva_compact_chat",
		"minerva_list_chat_groups",
		"minerva_create_chat_group",
		"minerva_rename_chat_group",
		"minerva_set_chat_group",
		"minerva_delete_chat_group",
		"minerva_undo_chat_group_delete",
		"minerva_select_chat_group",
		"minerva_list_deleted_chats",
		"minerva_restore_chat",
		"minerva_purge_deleted_chats",
	]


func register_tools() -> void:
	var tool_server: MinervaMCPServer = server
	tool_server._register_tool("minerva_left_pane_view",
		"Read the active left-pane view and available views, or select one by ID.",
		{"type": "object", "properties": {
			"view": {"type": "string", "description": "View ID to select. Omit to read the current view."},
		}}, "chat")
	server._register_tool("minerva_create_chat",
		"Create a new chat tab in Minerva. Returns a chat_id (UUID) that MUST be used for all subsequent operations on this chat. Do not use the name as the chat_id. Next steps: use minerva_set_system_prompt to configure behavior, then minerva_send_message to start conversation.",
		{
			"type": "object",
			"properties": {
				"name": {
					"type": "string",
					"description": "Display name for the chat tab"
				},
				"model_spec": ModelResolver.selection_schema(),
				"provider": {
					"type": "string",
					"description": "Model provider. Use enum name (e.g. gpt_standard, gemini_flash, or the name of a configured model) or 'current' to use the calling chat's provider. Native names are case-insensitive. Plugin entry: plugin:<plugin_id>:<entry_id> (exact). Default: current UI selection."
				},
				"provider_enum_id": {
					"type": "integer",
					"description": "Alternative: a built-in or configured dynamic model ID from minerva_list_models. Takes precedence over provider name."
				},
				"group": {
					"type": "string",
					"description": "Chat group to create this chat in — a group id or an exact group name from minerva_list_chat_groups. Omit to inherit the chats pane's currently selected group."
				},
				"show": {
					"type": "boolean",
					"description": "Show and select the newly created chat. Defaults to false. The reply reports whether the chat was shown."
				}
			},
			"required": ["name"]
		}
	, "chat")

	server._register_tool("minerva_create_focused_chat",
		"Create a focused chat with a fixed tool set (static mode). Skills resolve to tools — no dynamic tool discovery. Ideal for models that struggle with 2-step tool calling. Returns chat_id for subsequent operations.",
		{
			"type": "object",
			"properties": {
				"name": {
					"type": "string",
					"description": "Display name for the chat tab"
				},
				"show": {"type": "boolean", "description": "Show and select the new chat in the Minerva UI."},
				"model_spec": ModelResolver.selection_schema(),
				"provider": {
					"type": "string",
					"description": "Model provider (e.g. gpt_standard, chatgpt, or a configured model name), or exact plugin:<plugin_id>:<entry_id>. Default: current UI selection."
				},
				"provider_enum_id": {
					"type": "integer",
					"description": "Alternative: provider enum ID. Takes precedence over provider name."
				},
				"skills": {
					"type": "array",
					"items": {"type": "string"},
					"description": "Skill names or IDs to resolve (docket skills). Their tool_deps become the tool set."
				},
				"extra_tools": {
					"type": "array",
					"items": {"type": "string"},
					"description": "Additional tool names to include beyond what skills provide."
				},
				"system_prompt": {
					"type": "string",
					"description": "System prompt. Skill instructions are automatically prepended."
				}
			},
			"required": ["name"]
		}
	, "chat")

	server._register_tool("minerva_set_chat_model",
		"Set the model/provider for an existing normal chat. Use a model_spec from minerva_list_models, including Core actions and registered plugin chat entries (list provider=plugin).",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat"
				},
				"model_spec": ModelResolver.selection_schema(),
				"provider": {
					"type": "string",
					"description": "Native model provider name, current, or exact plugin:<plugin_id>:<entry_id>."
				},
				"provider_enum_id": {
					"type": "integer",
					"description": "Fallback provider enum/model ID. Use model_spec for Core/model-chat actions."
				}
			},
			"required": ["chat_id"]
		}
	, "chat")

	server._register_tool("minerva_set_system_prompt",
		"Set the system prompt for a specific chat. Requires chat_id from minerva_list_chats or minerva_create_chat.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat (not the display name)"
				},
				"prompt": {
					"type": "string",
					"description": "The system prompt text"
				}
			},
			"required": ["chat_id", "prompt"]
		}
	, "chat")

	server._register_tool("minerva_set_agent_mode",
		"Configure agent mode settings for a chat. When enabled, the chat can use MCP tools.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat (not the display name)"
				},
				"enabled": {
					"type": "boolean",
					"description": "Whether to enable agent mode"
				},
				"agentic_prompt": {
					"type": "string",
					"description": "Optional custom agentic system prompt"
				},
				"max_rounds": {
					"type": "integer",
					"description": "Maximum tool call rounds (default: 10)"
				},
				"disabled_tools": {
					"type": "array",
					"items": {"type": "string"},
					"description": "List of tool names to disable for this chat"
				}
			},
			"required": ["chat_id", "enabled"]
		}
	, "chat")

	server._register_tool("minerva_send_message",
		"Wake a Minerva chat or send it an async handoff. Send a message to a chat. Returns immediately (fire and forget). For worker chats, use minerva_check_worker to monitor status (compact, ~100 tokens). Only use minerva_get_chat_history when you need the full transcript. Requires chat_id — get it from minerva_list_chats or minerva_create_chat.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat (not the display name)"
				},
				"generation_options": {"type": "object", "description": "Per-request Core generation or API reasoning options; inspect advertised keys with minerva_get_generation_options. Not saved as chat/model preferences; saved model reasoning choices take precedence."},
				"show": {"type": "boolean", "description": "Show and select the destination chat. Defaults to false."},
				"message": {
					"type": "string",
					"description": "The message to send"
				}
			},
			"required": ["chat_id", "message"]
		}
	, "chat")

	server._register_tool("minerva_get_chat_history",
		"Get a metadata-only message list for a chat. Returns one entry per message with index, role, chars, tool_calls, and tool_names when present. Use this to decide which specific messages to hydrate with minerva_get_chat_messages. Requires chat_id from minerva_list_chats.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat (not the display name)"
				}
			},
			"required": ["chat_id"]
		}
	, "chat")

	server._register_tool("minerva_get_chat_messages",
		"Get full content and compact request_metadata (tool names and request settings) for specific messages in a chat by 0-based index. Set full_metadata=true for the full saved system prompt and tool schemas. Use minerva_get_chat_history first, then hydrate only the indices you need. Requires chat_id and indices. Recommended: fetch 5 or fewer messages at a time.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat (not the display name)"
				},
				"indices": {
					"type": "array",
					"items": {"type": "integer"},
					"description": "Array of 0-based message indices to hydrate"
				},
				"full_metadata": {"type": "boolean", "description": "Include full request metadata; default false. The system prompt and tool schemas can be large."}
			},
			"required": ["chat_id", "indices"]
		}
	, "chat")

	server._register_tool("minerva_list_chats",
		"List open chat tabs with their IDs, names, message counts, group and agent info. Soft-deleted chats are EXCLUDED unless include_deleted is true — see minerva_list_deleted_chats.",
		{
			"type": "object",
			"properties": {
				"group": {
					"type": "string",
					"description": "Only list chats in this group — a group id or exact group name from minerva_list_chat_groups."
				},
				"include_deleted": {
					"type": "boolean",
					"description": "Include soft-deleted chats. Default false."
				}
			},
			"required": []
		}
	, "chat")

	server._register_tool("minerva_close_chat",
		"Close a chat tab. NON-DESTRUCTIVE since DCR 01a017494904: the chat is soft-deleted into the hidden Deleted group and keeps its full history. Use minerva_list_deleted_chats to find it and minerva_restore_chat to bring it back; nothing is purged automatically.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The UUID returned from minerva_create_chat (not the display name)"
				}
			},
			"required": ["chat_id"]
		}
	, "chat")

	server._register_tool("minerva_list_chat_groups",
		"List chat groups with their ids, names and live chat counts, plus which group the chats pane is currently filtered to. Group ids — not names — are what minerva_set_chat_group and minerva_create_chat accept.",
		{
			"type": "object",
			"properties": {},
			"required": []
		}
	, "chat")

	server._register_tool("minerva_create_chat_group",
		"Create a chat group and select it in the chats pane. Names are deduplicated, so the returned group_id is authoritative. Groups are destroyed implicitly when their last chat leaves.",
		{
			"type": "object",
			"properties": {
				"name": {
					"type": "string",
					"description": "Display name for the group"
				}
			},
			"required": ["name"]
		}
	, "chat")

	server._register_tool("minerva_rename_chat_group",
		"Rename a chat group. One write — chats store the group id, not its name, so no chat is touched.",
		{
			"type": "object",
			"properties": {
				"group_id": {
					"type": "string",
					"description": "Group id from minerva_list_chat_groups"
				},
				"name": {
					"type": "string",
					"description": "New display name"
				}
			},
			"required": ["group_id", "name"]
		}
	, "chat")

	server._register_tool("minerva_set_chat_group",
		"Move a chat into a group, or out of every group. Pass an empty group_id to make the chat ungrouped.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The chat UUID from minerva_list_chats"
				},
				"group_id": {
					"type": "string",
					"description": "Group id from minerva_list_chat_groups, or \"\" for ungrouped"
				}
			},
			"required": ["chat_id", "group_id"]
		}
	, "chat")

	server._register_tool("minerva_list_deleted_chats",
		"List soft-deleted chats, most recently deleted first. These do NOT appear in minerva_list_chats by default.",
		{
			"type": "object",
			"properties": {},
			"required": []
		}
	, "chat")

	server._register_tool("minerva_restore_chat",
		"Restore a soft-deleted chat. It returns to the group it was deleted from, or to Ungrouped if that group no longer exists.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The chat UUID from minerva_list_deleted_chats"
				}
			},
			"required": ["chat_id"]
		}
	, "chat")

	server._register_tool("minerva_delete_chat_group",
		"Delete a chat group. Its chats are NOT deleted — they move to reassign_to, or become ungrouped. Undo with minerva_undo_chat_group_delete. (Groups also disappear on their own once their last chat leaves; this is for dissolving a group whose chats you want to keep.)",
		{
			"type": "object",
			"properties": {
				"group_id": {
					"type": "string",
					"description": "Group id or exact name from minerva_list_chat_groups"
				},
				"reassign_to": {
					"type": "string",
					"description": "Group to move this group's chats into. Omit or pass \"\" to make them ungrouped."
				}
			},
			"required": ["group_id"]
		}
	, "chat")

	server._register_tool("minerva_undo_chat_group_delete",
		"Undo the most recent minerva_delete_chat_group: recreates the group with its original id and name and puts its members back. One level deep.",
		{
			"type": "object",
			"properties": {},
			"required": []
		}
	, "chat")

	server._register_tool("minerva_select_chat_group",
		"Filter the chats pane to a group — the same action as clicking a card in the group dock. Accepts a group id/name, or the views \"__all__\", \"__ungrouped__\", \"__deleted__\".",
		{
			"type": "object",
			"properties": {
				"group_id": {
					"type": "string",
					"description": "Group id, exact group name, or one of __all__ / __ungrouped__ / __deleted__"
				}
			},
			"required": ["group_id"]
		}
	, "chat")

	server._register_tool("minerva_purge_deleted_chats",
		"PERMANENTLY discard soft-deleted chats and their history. This is the only destructive chat operation and cannot be undone — nothing is ever purged automatically. Omit older_than_days to empty the whole Deleted group.",
		{
			"type": "object",
			"properties": {
				"older_than_days": {
					"type": "integer",
					"description": "Only purge chats deleted at least this many days ago. Omit to purge all of them."
				}
			},
			"required": []
		}
	, "chat")

	server._register_tool("minerva_get_tool_calls",
		"Get detailed tool call arguments and results for a specific message in a chat. Use after minerva_get_chat_history shows tool_calls > 0 on a message. Returns the full arguments passed to each tool and a summary of the result.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "The chat ID from minerva_list_chats"
				},
				"message_index": {
					"type": "integer",
					"description": "0-based index of the message in chat history"
				}
			},
			"required": ["chat_id", "message_index"]
		}
	, "chat")

	server._register_tool("minerva_list_ledger_entries",
		"List compaction ledger entries. Optionally filter by chat_id. Returns archived conversation segments.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "Filter by chat history ID. Omit for all entries."
				}
			},
			"required": []
		}
	, "compaction")

	server._register_tool("minerva_get_ledger_entry",
		"Get a specific ledger entry by ID, including original messages.",
		{
			"type": "object",
			"properties": {
				"entry_id": {
					"type": "string",
					"description": "ID of the ledger entry to retrieve"
				}
			},
			"required": ["entry_id"]
		}
	, "compaction")

	server._register_tool("minerva_compact_chat",
		"Compact a chat's history by summarizing older messages. Keeps recent messages and archives originals in the Ledger. Uses LLM summarization when available.",
		{
			"type": "object",
			"properties": {
				"chat_id": {
					"type": "string",
					"description": "ID of the chat to compact"
				}
			},
			"required": ["chat_id"]
		}
	, "compaction")


func handle_with_context(tool_name: String, arguments: Dictionary, context: ExecutionContext) -> Dictionary:
	if tool_name == "minerva_create_chat":
		return _create_chat(arguments, context)
	if tool_name == "minerva_send_message":
		return _send_message(arguments, context)
	if tool_name == "minerva_create_focused_chat":
		return await _create_focused_chat(arguments, context)
	return await handle(tool_name, arguments)


func handle(tool_name: String, arguments: Dictionary) -> Dictionary:
	match tool_name:
		"minerva_create_chat":
			return _create_chat(arguments)
		"minerva_create_focused_chat":
			return await _create_focused_chat(arguments, ExecutionContext.create("module"))
		"minerva_set_chat_model":
			return _set_chat_model(arguments)
		"minerva_set_system_prompt":
			return _set_system_prompt(arguments)
		"minerva_set_agent_mode":
			return _set_agent_mode(arguments)
		"minerva_send_message":
			return _send_message(arguments)
		"minerva_left_pane_view":
			var chat: Chat = SingletonObject.chat
			if chat == null:
				return MCPToolUtils.error("Left pane unavailable")
			if arguments.has("view"):
				if not arguments.view is String:
					return MCPToolUtils.error("The view ID must be text.")
				var view_id: String = arguments.view
				return chat.choose_left_view(view_id, true)
			return {"view": chat.get_left_view(), "plugin_views": chat.get_plugin_left_views(),
				"built_in_views": ["chat", "autocoder", "hidden"]}
		"minerva_get_chat_history":
			return _get_chat_history(arguments)
		"minerva_get_chat_messages":
			return _get_chat_messages(arguments)
		"minerva_get_tool_calls":
			return _get_tool_calls(arguments)
		"minerva_list_chats":
			return _list_chats(arguments)
		"minerva_close_chat":
			return _close_chat(arguments)
		"minerva_list_ledger_entries":
			return _list_ledger_entries(arguments)
		"minerva_get_ledger_entry":
			return _get_ledger_entry(arguments)
		"minerva_compact_chat":
			return await _compact_chat_mcp(arguments)
		"minerva_list_chat_groups":
			return _list_chat_groups(arguments)
		"minerva_create_chat_group":
			return _create_chat_group(arguments)
		"minerva_rename_chat_group":
			return _rename_chat_group(arguments)
		"minerva_set_chat_group":
			return _set_chat_group(arguments)
		"minerva_list_deleted_chats":
			return _list_deleted_chats(arguments)
		"minerva_restore_chat":
			return _restore_chat(arguments)
		"minerva_delete_chat_group":
			return _delete_chat_group(arguments)
		"minerva_undo_chat_group_delete":
			return _undo_chat_group_delete(arguments)
		"minerva_select_chat_group":
			return _select_chat_group(arguments)
		"minerva_purge_deleted_chats":
			return _purge_deleted_chats(arguments)
	return MCPToolUtils.error("Unknown tool: %s" % tool_name)


#region Chat Tool Implementations

func _resolve_chat_provider(args: Dictionary, chat_pane, allow_ui_fallback: bool) -> Dictionary:
	if args.has("model_spec"):
		var spec: Dictionary = MCPToolUtils.coerce_object(args.model_spec, {})
		return ModelResolver.create(spec, false, allow_ui_fallback)
	if args.has("provider_enum_id"):
		var id: Variant = args.provider_enum_id
		return ModelResolver.create({"kind": "dynamic" if (id is int or id is float) and id >= SingletonObject.DYNAMIC_MODEL_ID_BASE else "builtin", "model_id": id}, false, allow_ui_fallback)
	if args.has("provider"):
		var name: String = str(args.provider)
		if name == "current":
			if chat_pane.current_tab >= 0 and chat_pane.current_tab < SingletonObject.ChatList.size():
				return ModelResolver.create(ModelResolver.spec_for(SingletonObject.ChatList[chat_pane.current_tab].provider), false, allow_ui_fallback)
			return {"error": "No current chat provider", "error_code": "model_not_available"}
		var aliases := {"google": "gemini_flash", "gemini": "gemini_flash"}
		var lookup := name.strip_edges().to_lower().replace("-", "_").replace(" ", "_")
		if lookup in ["anthropic", "claude"]:
			return GenerationOptions.failure("model_not_available", "Name a configured Anthropic model or supply its model_spec from minerva_list_models.")
		lookup = aliases.get(lookup, lookup)
		for key in SingletonObject.API_MODEL_PROVIDERS:
			if str(key).to_lower() == lookup:
				return ModelResolver.create({"kind": "builtin", "model_id": SingletonObject.API_MODEL_PROVIDERS[key]}, false, allow_ui_fallback)
		return ModelResolver.create_by_name("", name, false, allow_ui_fallback)
	if allow_ui_fallback:
		var chosen: BaseProvider = chat_pane._provider_option_button.get_selected_provider()
		if chosen != null:
			var spec := ModelResolver.spec_for(chosen)
			chosen.free()
			return ModelResolver.create(spec, false, allow_ui_fallback)
		return ModelResolver.create({"kind": "builtin", "model_id": SingletonObject.API_MODEL_PROVIDERS.GPT_NANO}, false, allow_ui_fallback)
	return {"error": "Specify provider, provider_enum_id or model_spec", "error_code": "invalid_model_spec"}


func _resolve_provider_from_model_spec(spec: Dictionary) -> Dictionary:
	return ModelResolver.create(spec)


func _create_chat(args: Dictionary, context: ExecutionContext = null) -> Dictionary:
	var blocker := SingletonObject.project_open_blocker()
	if not blocker.is_empty():
		return MCPToolUtils.error(blocker)
	var name_: String = args.get("name", "Agent Chat")

	# Before creating, check if resource with same name exists
	# If it does, return it with already_existed: true
	if not name_.is_empty():
		for existing in SingletonObject.ChatList:
			# Soft-deleted chats must NOT satisfy create-by-name. Since closing a
			# chat no longer removes it (DCR 01a017494904), matching one here
			# would hand back a chat that minerva_list_chats does not show and
			# that no message can reach — reported as a success. Restoring is an
			# explicit act: minerva_restore_chat.
			if existing.Deleted:
				continue
			if existing.HistoryName == name_:
				return {"success": true, "already_existed": true, "chat_id": existing.HistoryId, "name": existing.HistoryName}

	# Get the chat pane
	var chat_pane := SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")

	var provider_result := _resolve_chat_provider(args, chat_pane, true)
	if provider_result.has("error"):
		return provider_result
	var provider_obj: BaseProvider = provider_result.get("provider", null) as BaseProvider

	# Create new chat history
	var ChatHistoryScript = load("res://Scripts/Models/ChatHistory.gd")
	var history: ChatHistory = ChatHistoryScript.new(provider_obj)
	history.HistoryName = name_
	history.CallerDriven = context != null and context.origin == "http"
	# Note: HistoryItemList is already initialized in the constructor

	# Group membership (DCR 01a017494904). Set BEFORE render_history, which
	# otherwise assigns the pane's currently selected group as the default.
	var requested_group: String = str(args.get("group", ""))
	if not requested_group.is_empty():
		var resolved_group := _resolve_group_id(requested_group)
		if resolved_group.is_empty():
			return MCPToolUtils.error("Unknown chat group: %s (use minerva_list_chat_groups)" % requested_group)
		history.ChatGroupId = resolved_group

	var show_chat: bool = args.get("show", false) == true
	if show_chat and chat_pane.get_active_group_id() == ChatGroupRegistry.VIEW_DELETED:
		chat_pane.set_active_group(ChatGroupRegistry.VIEW_ALL)
	SingletonObject.ChatList.append(history)
	chat_pane.render_history(history)

	var provider_display = provider_obj.model_name if "model_name" in provider_obj else "unknown"
	print("[MCPChatTools] Created chat '%s' with id: %s (model: %s)" % [history.HistoryName, history.HistoryId, provider_display])

	var result := {
		"success": true,
		"chat_id": history.HistoryId,
		"name": history.HistoryName,
		"provider": provider_display,
		"group_id": history.ChatGroupId,
		"group": SingletonObject.chat_groups.get_name(history.ChatGroupId),
		"message": "Chat created. Use the chat_id value (not the name) for subsequent operations."
	}
	if show_chat:
		result["shown"] = chat_pane.show_new_chat(history)
	return result


func _set_chat_model(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var history = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	if "PassthroughMode" in history and history.PassthroughMode:
		return MCPToolUtils.error("Chat %s is a passthrough chat — its provider is locked to its bound terminal and cannot be changed" % chat_id)

	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")

	var provider_result := _resolve_chat_provider(args, chat_pane, false)
	if provider_result.has("error"):
		return provider_result

	var provider_obj: BaseProvider = provider_result.get("provider", null) as BaseProvider
	if not provider_obj:
		return MCPToolUtils.error("Could not resolve provider")

	history.provider = provider_obj
	provider_obj.owner_history_id = history.HistoryId
	if history.VBox and not provider_obj.is_inside_tree():
		history.VBox.add_child(provider_obj)
	if history.VBox:
		history.VBox.add_program_message("Changed provider to %s %s" % [provider_obj.provider_name, provider_obj.display_name])
	if chat_pane.has_method("sync_provider_picker_to_chat"):
		chat_pane.sync_provider_picker_to_chat(history.HistoryId)

	var provider_display: String = provider_obj.model_name if "model_name" in provider_obj else "unknown"
	return {
		"success": true,
		"chat_id": history.HistoryId,
		"name": history.HistoryName,
		"provider": provider_display,
		"message": "Chat model set"
	}


func _create_focused_chat(args: Dictionary, context: ExecutionContext) -> Dictionary:
	# 1. Resolve skills, all or none, and the whole tool set before the chat
	# is created: a requested skill that cannot be resolved creates nothing,
	# whatever extra_tools were given.
	var skill_names_raw: Array = args.get("skills", [])
	var extra_tools_raw: Array = args.get("extra_tools", [])
	var system_prompt: String = args.get("system_prompt", "")

	var resolved_tools: Array[String] = []
	var instructions := ""
	if not skill_names_raw.is_empty():
		var skill_names: Array[String] = []
		for sn in skill_names_raw:
			skill_names.append(str(sn))
		var skill_module = null
		for module in server._modules:
			if module is MCPSkillTools:
				skill_module = module
				break
		if not skill_module:
			return MCPToolUtils.error("The chat's skills cannot be resolved: the skill tools are not available")
		var resolved: Dictionary = await skill_module.resolve_skills(skill_names)
		if context.is_stopped():
			return context.stopped_result()
		if resolved.status != "ok":
			var refused := MCPToolUtils.error(str(resolved.message))
			for key in ["code", "skill", "candidates"]:
				if resolved.has(key):
					refused[key] = resolved[key]
			return refused
		instructions = resolved.instructions
		resolved_tools.assign(resolved.tools)

	# 2. Union with extra_tools
	for et in extra_tools_raw:
		var tool_name: String = str(et)
		if tool_name not in resolved_tools:
			resolved_tools.append(tool_name)

	if resolved_tools.is_empty():
		return MCPToolUtils.error("No tools resolved — provide skills or extra_tools")

	var mcp: MCPManager = SingletonObject.get_mcp_manager()
	if not mcp:
		return MCPToolUtils.error("MCP manager not available")

	var alias_server: MinervaMCPServer = mcp.minerva_server
	var canonical_tools: Array[String] = []
	for dependency: String in resolved_tools:
		var canonical: String = alias_server.canonical_tool_name(dependency) if alias_server != null else dependency
		if canonical not in canonical_tools:
			canonical_tools.append(canonical)
	resolved_tools = canonical_tools

	# 3. Create the chat via the normal path (handles provider resolution)
	var create_result := _create_chat(args, context)
	if not create_result.get("success", false):
		return create_result
	if args.get("show", false) == true and create_result.get("already_existed", false):
		return create_result

	var chat_id: String = create_result.get("chat_id", "")
	var history = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat created but not found: %s" % chat_id)

	# 4. Compute disabled set
	var discovery_tools := ["minerva_tool_search", "minerva_list_skills", "minerva_get_skill"]
	var disabled: Array[String] = []
	for tool_def in mcp.tool_registry.values():
		var tool_name: String = str(tool_def.name)
		if tool_name not in resolved_tools or tool_name in discovery_tools:
			disabled.append(tool_name)

	# 5. Configure static mode on history
	history.StaticToolMode = true
	history.ConfiguredTools = resolved_tools
	var configured_skills: Array[String] = []
	for sn in skill_names_raw:
		configured_skills.append(str(sn))
	history.ConfiguredSkills = configured_skills
	history.DisabledTools = disabled
	history.AgentModeEnabled = true

	# 6. Set system prompt with skill instructions prepended
	if not instructions.is_empty() or not system_prompt.is_empty():
		var full_prompt := ""
		if not instructions.is_empty():
			full_prompt = instructions
		if not system_prompt.is_empty():
			full_prompt = full_prompt + "\n\n---\n\n" + system_prompt if not full_prompt.is_empty() else system_prompt
		history.AgenticSystemPrompt = full_prompt

	var skill_count := skill_names_raw.size()
	print("[MCPChatTools] Created focused chat '%s' (id: %s) — %d skills, %d tools, %d disabled" % [
		history.HistoryName, chat_id, skill_count, resolved_tools.size(), disabled.size()])

	return {
		"success": true,
		"chat_id": chat_id,
		"name": history.HistoryName,
		"shown": create_result.get("shown", false),
		"already_existed": create_result.get("already_existed", false),
		"tool_count": resolved_tools.size(),
		"skills_resolved": skill_count,
		"tools": resolved_tools,
		"message": "Focused chat created with %d tools. Static tool mode — no dynamic discovery." % resolved_tools.size(),
	}


func _set_system_prompt(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	var prompt: String = args.get("prompt", "")

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	history.set_system_prompt(prompt)
	return {"success": true, "message": "System prompt set"}


func _set_agent_mode(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	var enabled: bool = args.get("enabled", false)

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var history = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	history.AgentModeEnabled = enabled
	# Any chat with agent mode enabled via MCP is an agent chat —
	# ensures agent_chat_finished fires on completion for completion routing
	if enabled:
		history.IsAgentChat = true

	if args.has("agentic_prompt"):
		history.AgenticSystemPrompt = args.get("agentic_prompt", "")

	if args.has("max_rounds"):
		history.MaxToolCallRounds = MCPToolUtils.coerce_int(args.get("max_rounds", 15))

	if args.has("disabled_tools"):
		var disabled = args.get("disabled_tools", [])
		history.DisabledTools.clear()
		for tool_name in disabled:
			history.DisabledTools.append(str(tool_name))

	return {"success": true, "agent_mode": enabled}


func _send_message(args: Dictionary, context: ExecutionContext = null) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	var message: String = args.get("message", "")

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	if message.is_empty():
		return MCPToolUtils.error("message is required")

	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)
	if SingletonObject.chat != null and SingletonObject.chat.blocks_left_view_message(history):
		return MCPToolUtils.error("Select this plugin chat before sending it a message.")

	var generation_options: Dictionary = {}
	if args.has("generation_options"):
		var checked := GenerationOptions.public_request(history.provider, args.generation_options)
		if not checked.success:
			return checked
		generation_options = checked.values

	# Tool fence: reject if the target chat has pending tool calls.
	# Inserting a user message between an assistant's tool_calls and their
	# tool_results violates the OpenAI API contract and causes
	# "No tool output found for function call" errors.
	var pending := _count_pending_tool_calls(history)
	if pending > 0:
		return MCPToolUtils.error(
			"Worker has %d pending tool call(s). Wait for them to complete before sending a message. Use minerva_check_worker to monitor progress." % pending)

	print("[MCPChatTools] Sending message to chat '%s': %s" % [history.HistoryName, message.left(50)])
	# Shared submit path (tab switch, execute_regular_chat, deferred restore) —
	# the same one minerva_terminal_notify uses, so both inherit the per-chat
	# outgoing queue rather than each reimplementing the send.
	var was_caller_driven: bool = history.CallerDriven
	if context != null and context.origin == "http":
		history.CallerDriven = true
	var shown := false
	if args.get("show", false) == true and history is ChatHistory and not history.Deleted and SingletonObject.Chats:
		shown = SingletonObject.Chats.show_new_chat(history as ChatHistory)
	var submitted: Dictionary = MCPToolUtils.submit_user_message(
		history, message, generation_options)
	if not submitted.get("success", false):
		history.CallerDriven = was_caller_driven
		return submitted

	# A busy chat queues this message instead of starting a second, overlapping
	# request — say so, or the caller reads "sent" as "the turn started now".
	if bool(submitted.get("queued", false)):
		return {
			"success": true,
			"queued": true,
			"shown": shown,
			"message": "Chat was mid-request — message queued and will run when that turn ends. Use minerva_check_worker to monitor progress."
		}

	return {
		"success": true,
		"shown": shown,
		"message": "Message sent. Use minerva_check_worker to monitor worker progress (compact). Use minerva_get_chat_history only to read final results."
	}


## Returns the number of unresolved tool calls in the chat's most recent
## assistant tool_call message. Returns 0 if no tool calls are pending.
func _count_pending_tool_calls(history) -> int:
	var items: Array = history.HistoryItemList
	# Walk backward to find the last assistant message with tool calls
	for i in range(items.size() - 1, -1, -1):
		var item: ChatHistoryItem = items[i]
		if item.Role == ChatHistoryItem.ChatRole.USER:
			return 0  # Hit a user message first — no pending tool calls
		if (item.Role == ChatHistoryItem.ChatRole.ASSISTANT or item.Role == ChatHistoryItem.ChatRole.MODEL) and item.IsToolCall:
			# Found it — count expected vs received
			var expected_ids: Dictionary = {}
			for tc in item.ToolCalls:
				var cid: String = tc.get("id", "")
				if not cid.is_empty():
					expected_ids[cid] = true
			# Remove IDs that have matching TOOL responses after this message
			for j in range(i + 1, items.size()):
				if items[j].Role == ChatHistoryItem.ChatRole.TOOL:
					expected_ids.erase(items[j].ToolCallId)
			return expected_ids.size()
	return 0


func _chat_role_name(item: ChatHistoryItem) -> String:
	match item.Role:
		ChatHistoryItem.ChatRole.USER:
			return "user"
		ChatHistoryItem.ChatRole.ASSISTANT, ChatHistoryItem.ChatRole.MODEL:
			return "assistant"
		ChatHistoryItem.ChatRole.SYSTEM:
			return "system"
		ChatHistoryItem.ChatRole.TOOL:
			return "tool"
	return "unknown"


func _tool_names_from_item(item: ChatHistoryItem) -> Array[String]:
	var names: Array[String] = []
	for tc in item.ToolCalls:
		names.append(tc.get("name", ""))
	return names


func _serialize_chat_message_metadata(item: ChatHistoryItem, index: int) -> Dictionary:
	var msg: Dictionary = {
		"index": index,
		"role": _chat_role_name(item),
		"chars": item.Message.length(),
		"tool_calls": item.ToolCalls.size() if item.IsToolCall else 0,
	}
	if item.IsToolCall and not item.ToolCalls.is_empty():
		msg["tool_names"] = _tool_names_from_item(item)
	if item.Role == ChatHistoryItem.ChatRole.TOOL:
		msg["tool_name"] = item.ToolName
	return msg


func _serialize_chat_message_full(item: ChatHistoryItem, index: int, full_metadata: bool = false) -> Dictionary:
	var msg: Dictionary = {
		"index": index,
		"role": _chat_role_name(item),
		"content": item.Message,
	}
	if not item.RequestMetadata.is_empty():
		msg["request_metadata"] = item.RequestMetadata.duplicate(true) if full_metadata else _compact_request_metadata(item.RequestMetadata)
	if item.IsToolCall and not item.ToolCalls.is_empty():
		msg["tool_calls"] = item.ToolCalls.duplicate(true)
		msg["tool_names"] = _tool_names_from_item(item)
	if item.Role == ChatHistoryItem.ChatRole.TOOL:
		msg["tool_call_id"] = item.ToolCallId
		msg["tool_name"] = item.ToolName
	return msg


static func _compact_request_metadata(source: Dictionary) -> Dictionary:
	var metadata: Dictionary = {}
	for key: String in source:
		if key == "system_prompt":
			continue
		var value: Variant = source[key]
		if value is bool or value is int or value is float or value is String:
			metadata[key] = value
	var tools: Array = source.get("tools", [])
	var names: Array[String] = []
	for tool: Dictionary in tools:
		var function_schema: Dictionary = tool.get("function", {})
		var name: String = tool.get("name", function_schema.get("name", ""))
		if not name.is_empty():
			names.append(name)
	metadata["tool_names"] = names
	metadata["tool_count"] = source.get("tool_count", tools.size())
	metadata["system_prompt_chars"] = str(source.get("system_prompt", "")).length()
	return metadata


func _get_chat_history(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	var messages: Array = []
	for i in range(history.HistoryItemList.size()):
		messages.append(_serialize_chat_message_metadata(history.HistoryItemList[i], i))

	return {
		"success": true,
		"chat_id": chat_id,
		"name": history.HistoryName,
		"termination_reason": history.termination_reason,
		"termination_message": history.termination_message,
		"messages": messages,
		"count": messages.size(),
	}


func _get_chat_messages(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	var full_metadata: bool = args.get("full_metadata", false)
	var indices_raw = args.get("indices", [])

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")
	if not (indices_raw is Array) or indices_raw.is_empty():
		return MCPToolUtils.error("indices is required")

	var history: ServiceHistory = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	var history_size: int = history.HistoryItemList.size()
	if history_size == 0:
		return MCPToolUtils.error("Chat has no messages")

	var indices: Array[int] = []
	for raw_index in indices_raw:
		var msg_index := MCPToolUtils.coerce_int(raw_index, -1)
		if msg_index < 0 or msg_index >= history_size:
			return MCPToolUtils.error("message index %d out of range (0-%d)" % [msg_index, history_size - 1])
		indices.append(msg_index)

	var messages: Array = []
	for msg_index in indices:
		messages.append(_serialize_chat_message_full(history.HistoryItemList[msg_index], msg_index, full_metadata))

	return {
		"success": true,
		"chat_id": chat_id,
		"name": history.HistoryName,
		"termination_reason": history.termination_reason,
		"termination_message": history.termination_message,
		"messages": messages,
		"count": messages.size(),
	}


func _get_tool_calls(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	var msg_index: int = MCPToolUtils.coerce_int(args.get("message_index", -1))

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var history = MCPToolUtils.find_chat_by_id(chat_id)
	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	if msg_index < 0 or msg_index >= history.HistoryItemList.size():
		return MCPToolUtils.error("message_index %d out of range (0-%d)" % [msg_index, history.HistoryItemList.size() - 1])

	var item = history.HistoryItemList[msg_index]

	if not item.IsToolCall or item.ToolCalls.is_empty():
		return MCPToolUtils.error("Message at index %d has no tool calls" % msg_index)

	# Build detailed tool call info
	var calls: Array = []
	for tc in item.ToolCalls:
		var call_info: Dictionary = {
			"tool_name": tc.get("name", ""),
			"arguments": tc.get("arguments", {}),
			"call_id": tc.get("id", ""),
		}
		calls.append(call_info)

	# Also include ToolExecutions if available (has results)
	var executions: Array = []
	for exec in item.ToolExecutions:
		executions.append({
			"tool_name": exec.get("tool_name", ""),
			"arguments": exec.get("arguments", {}),
			"call_id": exec.get("call_id", ""),
			"status": exec.get("status", ""),
			"result": exec.get("result", "").left(500),  # Truncate result
		})

	return {
		"success": true,
		"chat_id": chat_id,
		"message_index": msg_index,
		"tool_calls": calls,
		"tool_executions": executions,
		"count": calls.size(),
	}


func _list_chats(_args: Dictionary) -> Dictionary:
	# Soft-deleted chats are excluded unless explicitly asked for: closing a chat
	# no longer removes it (DCR 01a017494904), so without this filter every chat
	# the user ever closed would keep showing up here.
	var include_deleted: bool = bool(_args.get("include_deleted", false))
	var group_filter: String = str(_args.get("group", ""))
	var resolved_filter := ""
	if not group_filter.is_empty():
		resolved_filter = _resolve_group_id(group_filter)
		if resolved_filter.is_empty():
			return MCPToolUtils.error("Unknown chat group: %s (use minerva_list_chat_groups)" % group_filter)

	var result: Array[Dictionary] = []
	for history in SingletonObject.ChatList:
		if history.Deleted and not include_deleted:
			continue
		if not resolved_filter.is_empty() and str(history.ChatGroupId) != resolved_filter:
			continue
		var entry: Dictionary = {
			"chat_id": history.HistoryId,
			"name": history.HistoryName,
			"message_count": history.HistoryItemList.size(),
			"is_agent": history.IsAgentChat,
			"agent_mode": history.AgentModeEnabled,
			"group_id": history.ChatGroupId,
			"group": SingletonObject.chat_groups.get_name(history.ChatGroupId),
			"archived": history.Archived,
		}
		if history.Deleted:
			entry["deleted"] = true
		if not history.LeftViewPluginId.is_empty() and not history.LeftViewId.is_empty():
			entry["left_view"] = history.LeftViewPluginId.path_join(history.LeftViewId)
		if history.IsAgentChat:
			entry["agent_definition_id"] = history.AgentDefinitionId
			entry["max_tool_rounds"] = history.MaxToolCallRounds
		result.append(entry)
	return {"success": true, "chats": result, "count": result.size(),
		"directory_epoch": SingletonObject.chat_directory_epoch}


#region Chat group tools (DCR 01a017494904)

## Resolve a caller-supplied group reference — an id, or an exact (case
## insensitive) group name — to a real group id. Returns "" when unknown, which
## every caller must treat as an error rather than silently ungrouping a chat.
func _resolve_group_id(group_ref: String) -> String:
	var ref := group_ref.strip_edges()
	if ref.is_empty():
		return ""
	if SingletonObject.chat_groups.has_group(ref):
		return ref
	return SingletonObject.chat_groups.find_by_name(ref)


func _list_chat_groups(_args: Dictionary) -> Dictionary:
	var chat_pane = SingletonObject.Chats
	var groups: Array[Dictionary] = []
	for g in SingletonObject.chat_groups.list_groups():
		var gid := str(g["id"])
		groups.append({
			"group_id": gid,
			"name": str(g["name"]),
			"chat_count": chat_pane.count_in_group(gid) if chat_pane else 0,
		})
	var out: Dictionary = {
		"success": true,
		"groups": groups,
		"count": groups.size(),
	}
	if chat_pane:
		out["active_view"] = chat_pane.get_active_group_id()
		out["ungrouped_count"] = chat_pane.count_in_group(ChatGroupRegistry.VIEW_UNGROUPED)
		out["deleted_count"] = chat_pane.count_in_group(ChatGroupRegistry.VIEW_DELETED)
	return out


func _create_chat_group(args: Dictionary) -> Dictionary:
	var name_: String = str(args.get("name", "")).strip_edges()
	if name_.is_empty():
		return MCPToolUtils.error("name is required")
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")

	var existing := SingletonObject.chat_groups.find_by_name(name_)
	if not existing.is_empty():
		return {"success": true, "already_existed": true, "group_id": existing, "name": SingletonObject.chat_groups.get_name(existing)}

	var gid: String = chat_pane.create_group(name_)
	var final_name := SingletonObject.chat_groups.get_name(gid)
	SingletonObject.create_toast_notification("Chat group created: %s" % final_name)
	return {"success": true, "group_id": gid, "name": final_name}


func _rename_chat_group(args: Dictionary) -> Dictionary:
	var gid: String = _resolve_group_id(str(args.get("group_id", "")))
	if gid.is_empty():
		return MCPToolUtils.error("Unknown chat group: %s (use minerva_list_chat_groups)" % str(args.get("group_id", "")))
	var name_: String = str(args.get("name", "")).strip_edges()
	if name_.is_empty():
		return MCPToolUtils.error("name is required")
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	if not chat_pane.rename_group(gid, name_):
		return MCPToolUtils.error("Rename failed for group: %s" % gid)
	var final_name := SingletonObject.chat_groups.get_name(gid)
	SingletonObject.create_toast_notification("Chat group renamed: %s" % final_name)
	return {"success": true, "group_id": gid, "name": final_name}


func _set_chat_group(args: Dictionary) -> Dictionary:
	var chat_id: String = str(args.get("chat_id", ""))
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")

	var history = chat_pane.find_chat_by_id(chat_id)
	if history == null:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	# An explicit empty string means "ungrouped"; anything else must resolve, so
	# a typo cannot silently drop the chat out of its group.
	var raw_group: String = str(args.get("group_id", ""))
	var target := ""
	if not raw_group.strip_edges().is_empty():
		target = _resolve_group_id(raw_group)
		if target.is_empty():
			return MCPToolUtils.error("Unknown chat group: %s (use minerva_list_chat_groups)" % raw_group)

	if not chat_pane.set_chat_group(history, target):
		return MCPToolUtils.error("Could not move chat %s into group %s" % [chat_id, raw_group])

	var label := SingletonObject.chat_groups.get_name(target)
	if label.is_empty():
		label = "Ungrouped"
	SingletonObject.create_toast_notification("Moved \"%s\" to %s" % [history.HistoryName, label])
	return {"success": true, "chat_id": chat_id, "group_id": target, "group": label}


func _list_deleted_chats(_args: Dictionary) -> Dictionary:
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	var result: Array[Dictionary] = []
	for history in chat_pane.list_deleted_chats():
		result.append({
			"chat_id": history.HistoryId,
			"name": history.HistoryName,
			"message_count": history.HistoryItemList.size(),
			"deleted_at": history.DeletedAt,
			"restores_to_group_id": history.PreDeleteGroupId,
			"restores_to_group": SingletonObject.chat_groups.get_name(history.PreDeleteGroupId),
		})
	return {"success": true, "chats": result, "count": result.size()}


func _restore_chat(args: Dictionary) -> Dictionary:
	var chat_id: String = str(args.get("chat_id", ""))
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	var history = chat_pane.find_chat_by_id(chat_id)
	if history == null:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)
	if not history.Deleted:
		return {"success": true, "already_restored": true, "chat_id": chat_id}
	if not chat_pane.restore_chat(history):
		return MCPToolUtils.error("Restore failed for chat: %s" % chat_id)
	return {
		"success": true,
		"chat_id": chat_id,
		"name": history.HistoryName,
		"group_id": history.ChatGroupId,
		"group": SingletonObject.chat_groups.get_name(history.ChatGroupId),
	}

func _delete_chat_group(args: Dictionary) -> Dictionary:
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	var gid: String = _resolve_group_id(str(args.get("group_id", "")))
	if gid.is_empty():
		return MCPToolUtils.error("Unknown chat group: %s (use minerva_list_chat_groups)" % str(args.get("group_id", "")))

	var raw_target: String = str(args.get("reassign_to", ""))
	var target := ""
	if not raw_target.strip_edges().is_empty():
		target = _resolve_group_id(raw_target)
		if target.is_empty():
			return MCPToolUtils.error("Unknown reassign target: %s" % raw_target)

	var group_name := SingletonObject.chat_groups.get_name(gid)
	var res: Dictionary = chat_pane.delete_group(gid, target)
	if not bool(res.get("ok", false)):
		return MCPToolUtils.error(str(res.get("error", "Delete failed")))

	var where := SingletonObject.chat_groups.get_name(target)
	if where.is_empty():
		where = "Ungrouped"
	SingletonObject.create_toast_notification("Group deleted: %s (chats moved to %s)" % [group_name, where])
	return {
		"success": true,
		"group_id": gid,
		"name": group_name,
		"reassigned_to": target,
		"chat_ids": res.get("chat_ids", []),
		"message": "Group dissolved; its chats were kept. Undo with minerva_undo_chat_group_delete."
	}


func _undo_chat_group_delete(_args: Dictionary) -> Dictionary:
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	var res: Dictionary = chat_pane.undo_group_delete()
	if not bool(res.get("ok", false)):
		return MCPToolUtils.error(str(res.get("error", "Nothing to undo")))
	SingletonObject.create_toast_notification("Group restored: %s" % str(res.get("name", "")))
	return {
		"success": true,
		"group_id": res.get("group_id", ""),
		"name": res.get("name", ""),
		"chat_ids": res.get("chat_ids", []),
	}


func _select_chat_group(args: Dictionary) -> Dictionary:
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	var raw: String = str(args.get("group_id", "")).strip_edges()
	if raw.is_empty():
		return MCPToolUtils.error("group_id is required (or one of __all__ / __ungrouped__ / __deleted__)")

	var target := raw
	if not ChatGroupRegistry.is_view_sentinel(raw):
		target = _resolve_group_id(raw)
		if target.is_empty():
			return MCPToolUtils.error("Unknown chat group: %s (use minerva_list_chat_groups)" % raw)

	chat_pane.set_active_group(target)
	# set_active_group falls back to All rather than stranding the pane, so
	# report what it actually settled on instead of what was asked for.
	var settled: String = chat_pane.get_active_group_id()
	return {
		"success": true,
		"active_view": settled,
		"name": SingletonObject.chat_groups.get_name(settled),
		"visible_chat_count": chat_pane.count_in_group(settled),
	}


func _purge_deleted_chats(args: Dictionary) -> Dictionary:
	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")
	var older_than: int = int(args.get("older_than_days", -1))
	var n: int = chat_pane.purge_deleted_chats(older_than)
	if n > 0:
		SingletonObject.create_toast_notification("Purged %d deleted chat%s" % [n, "" if n == 1 else "s"])
	return {
		"success": true,
		"purged": n,
		"remaining": chat_pane.list_deleted_chats().size(),
		"message": "Purged chats are gone permanently; this cannot be undone." if n > 0 else "Nothing matched."
	}


#endregion Chat group tools


func _close_chat(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")

	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var tab_idx = MCPToolUtils.find_chat_tab_index(chat_id)
	if tab_idx == -1:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	var chat_pane = SingletonObject.Chats
	if not chat_pane:
		return MCPToolUtils.error("Chat pane not available")

	# Close the tab. Since DCR 01a017494904 this soft-deletes: the chat keeps its
	# history and moves to the hidden Deleted group.
	chat_pane.get_tab_bar().tab_close_pressed.emit(tab_idx)

	return {
		"success": true,
		"deleted": true,
		"message": "Chat soft-deleted. It keeps its full history and can be brought back with minerva_restore_chat."
	}

#endregion


#region Ledger / Compaction Tool Implementations

func _list_ledger_entries(args: Dictionary) -> Dictionary:
	var lm = SingletonObject.ledger_manager
	if not lm:
		return MCPToolUtils.error("Ledger manager not available")

	var chat_id: String = args.get("chat_id", "")
	var entries: Array[LedgerEntry]
	if not chat_id.is_empty():
		entries = lm.get_entries_for_chat(chat_id)
	else:
		entries = lm.entries

	var result: Array[Dictionary] = []
	for e in entries:
		result.append({
			"id": e.id,
			"chat_id": e.chat_id,
			"chat_name": e.chat_name,
			"timestamp": e.timestamp,
			"message_range": e.message_range,
			"message_count": e.original_messages.size(),
		})
	return {"success": true, "entries": result, "count": result.size()}


func _get_ledger_entry(args: Dictionary) -> Dictionary:
	var lm = SingletonObject.ledger_manager
	if not lm:
		return MCPToolUtils.error("Ledger manager not available")

	var entry_id: String = args.get("entry_id", "")
	if entry_id.is_empty():
		return MCPToolUtils.error("entry_id is required")

	var entry = lm.get_entry(entry_id)
	if not entry:
		return MCPToolUtils.error("Ledger entry not found: %s" % entry_id)

	return {
		"success": true,
		"entry": entry.serialize(),
		"evidence_provenance": "archive",
	}


func _compact_chat_mcp(args: Dictionary) -> Dictionary:
	var chat_id: String = args.get("chat_id", "")
	if chat_id.is_empty():
		return MCPToolUtils.error("chat_id is required")

	var chats: ChatPane = SingletonObject.Chats
	if not chats:
		return MCPToolUtils.error("Chat pane not available")

	# Find the chat by ID
	var history: ChatHistory = MCPToolUtils.find_chat_by_id(chat_id)

	if not history:
		return MCPToolUtils.error("Chat not found: %s" % chat_id)

	if history.is_request_active:
		return MCPToolUtils.error("Chat is busy; compact after the active request finishes")

	var result: bool = await chats.compact_chat(history)
	if not result:
		return {"success": false, "message": "Not enough messages to compact"}

	# Get the ledger entry ID if one was created
	var ledger_id := ""
	if SingletonObject.ledger_manager and not SingletonObject.ledger_manager.entries.is_empty():
		var last_entry = SingletonObject.ledger_manager.entries.back()
		if last_entry.chat_id == chat_id:
			ledger_id = last_entry.id

	return {
		"success": true,
		"message": "Chat compacted successfully",
		"ledger_entry_id": ledger_id,
		"new_history_size": history.HistoryItemList.size()
	}

#endregion

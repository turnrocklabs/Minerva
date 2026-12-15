class_name MCPSkillTools
extends MCPToolModule

const ExecutionContext = preload("res://Scripts/Services/MCP/MCPExecutionContext.gd")
## MCP tool module for Skill management and Voice tools.
## Combines _register_skill_tools and _register_voice_tools from MinervaMCPServer.


func get_tool_names() -> Array[String]:
	return [
		"minerva_list_skills",
		"minerva_get_skill",
		"minerva_skill_create",
		"minerva_skill_update",
		"minerva_activate_skill",
		"minerva_deactivate_skill",
		"minerva_update_skill_instructions",
		"minerva_speak",
		"minerva_speak_to_file",
		"minerva_speech_log",
		"minerva_list_voices",
		"minerva_list_audio_devices",
		"minerva_set_audio_device",
	]


func register_tools() -> void:
	var budget_server: MinervaMCPServer = server
	# Skill tools — these are PROTECTED (always available, never pruned)
	var list_desc := "List available skills (lean: name + description only). Skills provide step-by-step instructions — load before starting unfamiliar work. Key categories: tool-usage (efficient tool patterns), tool-suite (docket, cobrowser, terminal guides — load before first use of a suite), agent-supervision (decompose work, spawn sub-agents, coordinate). Use query/tags to filter. Call minerva_get_skill to load full instructions."
	var list_schema := {
		"type": "object",
		"properties": {
			"query": {
				"type": "string",
				"description": "Text search across skill titles and descriptions"
			},
			"tags": {
				"type": "array",
				"items": {"type": "string"},
				"description": "Filter by tags (e.g. 'tool-suite', 'agent-supervision', 'tool-usage')"
			},
			"include_profiles": {
				"type": "boolean",
				"description": "Also include tool profiles (default false)"
			}
		},
	}
	server._register_tool("minerva_list_skills", list_desc, list_schema, "utility")
	budget_server.seed_tool_budget("minerva_list_skills")

	var get_desc := "Get full skill details: step-by-step instructions, preconditions, and expected outcome. Use skill_id from minerva_list_skills, or search by title. Searches across all loaded docket projects."
	var get_schema := {
		"type": "object",
		"properties": {
			"skill_id": {
				"type": "string",
				"description": "The skill ID to retrieve (from minerva_list_skills)"
			},
			"title": {
				"type": "string",
				"description": "Search by skill title (alternative to skill_id)"
			},
			"project": {
				"type": "string",
				"description": "Docket project name (optional — when given, only that project is searched; all open projects otherwise)"
			}
		},
	}
	server._register_tool("minerva_get_skill", get_desc, get_schema, "utility")
	budget_server.seed_tool_budget("minerva_get_skill")

	server._register_tool("minerva_activate_skill",
		"Activate a skill globally. Active local skills inject their instructions into the system prompt and register any executable tools; a Docket skill is loaded as minerva_get_skill loads it (its instructions returned, its tools activated).",
		{
			"type": "object",
			"properties": {
				"skill_id": {
					"type": "string",
					"description": "The skill ID to activate"
				}
			},
			"required": ["skill_id"]
		}
	, "utility")

	server._register_tool("minerva_deactivate_skill",
		"Deactivate a skill globally. Removes its instructions from future prompts and unregisters any executable tools.",
		{
			"type": "object",
			"properties": {
				"skill_id": {
					"type": "string",
					"description": "The skill ID to deactivate"
				}
			},
			"required": ["skill_id"]
		}
	, "utility")

	var create_desc := "Create a new skill in the docket with tool_deps for auto-activation. Use this to author skills at runtime — it handles insertion, active-status transition, and tool activation in one call. Writes to the master, or to `project` when given. Use this rather than minerva_docket_create for skills, so the skill becomes active and its tools are activated."
	var create_schema := {
		"type": "object",
		"properties": {
			"title": {"type": "string", "description": "Skill title — appears in the skill chooser. Keep short."},
			"description": {"type": "string", "description": "One-line explanation shown in skill_list results. Lead with when the skill should be used."},
			"steps": {"type": "string", "description": "Numbered imperative steps. Use exact tool names (not paraphrases). Include recovery patterns and a call budget."},
			"preconditions": {"type": "string", "description": "What must be true before using this skill."},
			"outcome": {"type": "string", "description": "What success looks like when the skill completes."},
			"tool_deps": {
				"type": "array",
				"items": {"type": "string"},
				"description": "Exact MCP tool names this skill needs. Auto-activated on skill load.",
			},
			"tags": {"type": "array", "items": {"type": "string"}, "description": "Category filters (e.g. 'editor', 'notes', 'tool-suite')."},
			"optimization": {"type": "object", "description": "Optional runtime profile: {context_window: int, summary_mode: 'deterministic'|'llm', tool_idle_turns: int, tool_budget: int (TOKENS), max_tool_call_rounds: int (raises the per-message tool-call ROUND cap for this skill's workflow)}"},
			"status": {"type": "string", "enum": ["active", "draft"], "description": "Initial status (default 'active')."},
			"project": {"type": "string", "description": "Target docket project (default: the master)."},
		},
		"required": ["title"],
	}
	server._register_tool("minerva_skill_create", create_desc, create_schema, "utility")

	var update_desc := "Update fields on an existing skill, including tool_deps (which minerva_docket_update's schema omits). Pass only the fields you want to change. Use this to evolve skills as their workflows mature. Does NOT transition status — use minerva_docket_transition for that."
	var update_schema := {
		"type": "object",
		"properties": {
			"id": {"type": "string", "description": "Skill id (from minerva_get_skill or minerva_skill_create). Full id or short prefix."},
			"title": {"type": "string"},
			"description": {"type": "string"},
			"steps": {"type": "string"},
			"preconditions": {"type": "string"},
			"outcome": {"type": "string"},
			"tool_deps": {
				"type": "array",
				"items": {"type": "string"},
				"description": "Replaces the existing tool_deps list. Auto-activation re-runs after update.",
			},
			"tags": {"type": "array", "items": {"type": "string"}},
			"optimization": {"type": "object"},
			"project": {"type": "string", "description": "Docket project holding the skill (optional — all open projects are searched when omitted)."},
		},
		"required": ["id"],
	}
	server._register_tool("minerva_skill_update", update_desc, update_schema, "utility")

	server._register_tool("minerva_update_skill_instructions",
		"Update the instructions text for a user-created skill. Instructions are markdown injected into the system prompt when the skill is active.",
		{
			"type": "object",
			"properties": {
				"skill_id": {
					"type": "string",
					"description": "The skill ID to update"
				},
				"instructions": {
					"type": "string",
					"description": "New markdown instructions text"
				}
			},
			"required": ["skill_id", "instructions"]
		}
	, "utility")

	var audio_server: MinervaMCPServer = server
	audio_server._register_tool("minerva_list_audio_devices", "List OS and granted plugin microphone and speaker endpoints, availability and selection.",
		{"type": "object", "properties": {}}, "chat")
	audio_server._register_tool("minerva_set_audio_device", "Select a microphone or speaker endpoint; uses the same selection as Voice preferences.",
		{"type": "object", "properties": {"direction": {"type": "string", "enum": ["input", "output"]},
			"device_id": {"type": "string"}}, "required": ["direction", "device_id"]}, "chat")
	audio_server._register_tool("minerva_speech_log", "List, inspect, replay, mark or explicitly delete persisted speech. Replay uses a plugin speaker or the current PC output, without changing selection.",
		{"type": "object", "properties": {"op": {"type": "string", "enum": ["list", "state", "play", "mark", "delete", "delete_all"]},
			"log_id": {"type": "string"}, "topic": {"type": "string"}, "device_id": {"type": "string"},
			"confirmed": {"type": "boolean", "description": "Required true for explicit delete_all after user confirmation."},
			"heard": {"type": "boolean"}, "offset": {"type": "integer", "minimum": 0}, "limit": {"type": "integer", "minimum": 1, "maximum": 100}}, "required": ["op"]}, "chat")
	# Voice tools
	server._register_tool("minerva_speak",
		"Speak text aloud using text-to-speech. Works regardless of auto-play TTS preference — use this when you want to audibly communicate something to the user. Requires voice-service via Core.",
		{
			"type": "object",
			"properties": {
				"text": {
					"type": "string",
					"description": "The text to speak aloud"
				},
				"topic": {"type": "string", "description": "Exact topic key for replacing older unheard queued statuses"},
				"summary": {"type": "string", "description": "Short display summary (21 characters)"},
				"voice_name": {"type": "string", "description": "Optional exact voice name. Takes precedence over voice_id."},
				"voice_id": {
					"type": "string",
					"description": "Optional voice ID or name. With neither voice argument, uses the saved voice."
				},
				"backend": {
					"type": "string",
					"description": "Optional TTS backend (kokoro, qwen3-base, etc. — uses preference default if omitted)"
				}
			},
			"required": ["text"]
		}
	, "chat")

	server._register_tool("minerva_speak_to_file",
		"Synthesize speech to a persistent WAV file without playing it. Returns an absolute path. The default is user://speech; an external directory must already be approved in the calling chat's AllowedDirectories.",
		{"type": "object", "properties": {
			"text": {"type": "string", "description": "Text to synthesize"},
			"voice_name": {"type": "string", "description": "Exact voice name. Takes precedence over voice_id."},
			"voice_id": {"type": "string", "description": "Voice ID or name. With neither voice argument, uses the saved voice."},
			"backend": {"type": "string", "description": "TTS backend (default: voice preferences)"},
			"directory": {"type": "string", "description": "user:// folder or a previously approved write folder"}
		}, "required": ["text"]}, "chat")

	server._register_tool("minerva_list_voices",
		"List available TTS voices from the voice-service. Use this to discover voice IDs for minerva_speak. Optionally filter by backend.",
		{
			"type": "object",
			"properties": {
				"backend": {
					"type": "string",
					"description": "Optional backend filter (kokoro, qwen3-base, qwen3-customvoice, qwen3-voicedesign, gpt-sovits)"
				}
			}
		}
	, "chat")


func handle(tool_name: String, arguments: Dictionary) -> Dictionary:
	return await handle_with_context(tool_name, arguments, ExecutionContext.create("module"))


func handle_with_context(tool_name: String, arguments: Dictionary, context: ExecutionContext) -> Dictionary:
	match tool_name:
		"minerva_list_skills": return await _skill_list(arguments)
		"minerva_get_skill": return await _skill_get(arguments, context)
		"minerva_skill_create": return await _skill_create(arguments, context)
		"minerva_skill_update": return await _skill_update(arguments, context)
		"minerva_activate_skill": return await _skill_activate(arguments, context)
		"minerva_deactivate_skill": return _skill_deactivate(arguments)
		"minerva_update_skill_instructions": return _skill_update_instructions(arguments)
		"minerva_speech_log":
			return SingletonObject.speech_delivery.handle(arguments) if SingletonObject.speech_delivery != null else VoiceServiceClient.failure("speech_log_unavailable", "Speech log is unavailable.")
		"minerva_speak": return await _speak(arguments)
		"minerva_speak_to_file":
			var approved: Array[String] = ["user://"]
			var history: Variant = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
			if history is ServiceHistory:
				approved.append_array(history.AllowedDirectories)
			return await _speak_to_file(arguments, SingletonObject.get_voice_config(),
				SingletonObject.get_voice_client(), approved, context)
		"minerva_list_voices": return await _list_voices(arguments)
		"minerva_list_audio_devices":
			var devices: PluginAudioDevices = SingletonObject.plugin_audio_devices
			if devices == null:
				return VoiceServiceClient.failure("audio_unavailable", "Audio endpoint registry is unavailable.")
			return {"success": true, "output": devices.devices("output"), "selected_output": devices.selected_output(),
				"input": devices.devices("input"), "selected_input": devices.selected_input()}
		"minerva_set_audio_device":
			var devices: PluginAudioDevices = SingletonObject.plugin_audio_devices
			if devices == null:
				return VoiceServiceClient.failure("audio_unavailable", "Audio endpoint registry is unavailable.")
			return devices.select(str(arguments.get("direction", "")), str(arguments.get("device_id", "")))
	return MCPToolUtils.error("Unknown tool: %s" % tool_name)


## Resolves requested skills, all or none, before anything is created for
## them: {status: "ok", tools (the union of their tool_deps), instructions
## (each skill's under a "## Skill:" header), skills: [{ref, title, origin}]},
## or {status: "error", code, message, skill, candidates?} for the first that
## cannot be resolved (missing, ambiguous, or its owner unreadable). No
## requested skill is an empty success. Each name is resolved by
## _resolve_skill.
func resolve_skills(skill_names: Array[String]) -> Dictionary:
	var all_tools: Array[String] = []
	var all_instructions: Array[String] = []
	var skills: Array = []
	for skill_name in skill_names:
		var resolved := await _resolve_skill(str(skill_name))
		if resolved.status != "found":
			return resolved
		for dep in resolved.tools:
			if dep not in all_tools:
				all_tools.append(dep)
		if not str(resolved.instructions).is_empty():
			all_instructions.append("## Skill: %s\n\n%s" % [resolved.title, resolved.instructions])
		skills.append({"ref": resolved.ref, "title": resolved.title, "origin": resolved.origin})
	return {"status": "ok", "tools": all_tools, "instructions": "\n\n".join(all_instructions), "skills": skills}


## One requested skill: {status: "found", ref, title, origin, tools,
## instructions} or {status: "error", code, message, skill, candidates?}.
## A qualified reference (SkillRef) names its origin; a legacy name that is a
## SkillManager id is that local skill (so local skills work while Docket is
## unavailable); any other legacy name is looked up in Docket, through DocketHost. A Docket
## failure is never answered from SkillManager.
func _resolve_skill(skill_name: String) -> Dictionary:
	var failed := func(code: String, why: String) -> Dictionary:
		return {"status": "error", "code": code, "skill": skill_name,
			"message": "Skill '%s' could not be resolved: %s" % [skill_name, why]}
	var qualified := SkillRef.parse(skill_name)
	if qualified.is_empty() and SkillRef.is_qualified(skill_name):
		return failed.call("bad_ref", "it is not a valid skill reference")
	var skill_manager = SingletonObject.get_skill_manager()
	var local_id := ""
	if qualified.get("origin", "") == SkillRef.LOCAL:
		local_id = str(qualified.id)
	elif qualified.is_empty() and skill_manager and skill_manager.get_skill(skill_name):
		local_id = skill_name
	if not local_id.is_empty():
		var skill = skill_manager.get_skill(local_id) if skill_manager else null
		if skill == null:
			return failed.call("missing", "no such local skill")
		var deps: Array[String] = []
		for dep in (skill.tool_deps if "tool_deps" in skill else []):
			deps.append(str(dep))
		return {"status": "found", "ref": SkillRef.local(skill.id), "title": skill.name, "origin": SkillRef.LOCAL,
			"tools": deps, "instructions": skill.instructions}

	var found := await docket_skill(skill_name)
	match found.status:
		"found":
			var record: Dictionary = found.item
			var tools: Array[String] = []
			tools.assign(record.tool_deps)
			return {"status": "found", "ref": record.ref, "title": record.title, "origin": SkillRef.DOCKET,
				"tools": tools, "instructions": _compose_skill_instructions(record)}
		"missing":
			return failed.call("missing", "no skill has that id or title")
	var refused: Dictionary = failed.call(str(found.get("code", "error")), str(found.get("message", "")))
	if found.has("candidates"):
		refused["candidates"] = found.candidates
	return refused


## The Docket skill `selector` through DocketHost, bound to its open project.
func docket_skill(selector: String, project_name: String = "") -> Dictionary:
	var host: DocketHost = SingletonObject.docket_host
	if host == null:
		return {"status": "error", "code": "unavailable", "message": "no Docket owns Minerva's projects"}
	return await host.skill_lookup(selector, project_name)


## The active Docket skills of every open project through DocketHost.
func docket_skill_catalog() -> Dictionary:
	var host: DocketHost = SingletonObject.docket_host
	if host == null:
		return {"status": "error", "code": "unavailable", "message": "no Docket owns Minerva's projects"}
	return await host.skill_catalog()


## Concat a docket skill record's prompt_text + steps into a single instructions
## body. prompt_text holds the long-form §0–§N system prompt (manifest's
## `system_prompt` field), steps holds the numbered checklist. Skills shipped
## via plugin manifests rely on prompt_text — without this concat the §0
## "MCAD is NOT OpenSCAD" callout (and similar) never reaches the agent.
static func _compose_skill_instructions(record: Dictionary) -> String:
	var prompt_text: String = str(record.get("prompt_text", "")).strip_edges()
	var steps: String = str(record.get("steps", "")).strip_edges()
	if prompt_text.is_empty():
		return steps
	if steps.is_empty():
		return prompt_text
	return "%s\n\n---\n\n%s" % [prompt_text, steps]


#region Skill Handlers

## Local skills (SkillManager; profiles only when asked) and the Docket
## skills of every open project, filtered by query and tags (all of them when
## the filter matches none). When the Docket skills cannot be listed the
## local ones are still given, marked incomplete with the reason.
func _skill_list(arguments: Dictionary) -> Dictionary:
	var query_text: String = str(arguments.get("query", "")).to_lower()
	var filter_tags: Array = arguments.get("tags", [])
	var entries: Array[Dictionary] = []

	var skill_manager = SingletonObject.get_skill_manager()
	if skill_manager:
		var include_profiles: bool = arguments.get("include_profiles", false)
		for skill in skill_manager.skills:
			if not include_profiles and skill.is_profile():
				continue
			entries.append({
				"id": skill.id,
				"ref": SkillRef.local(skill.id),
				"name": skill.name,
				"description": skill.description,
				"origin": "minerva",
			})

	var catalog := await docket_skill_catalog()
	if catalog.status == "ok":
		for record in catalog.skills:
			entries.append({
				"id": record.id,
				"ref": record.ref,
				"name": record.title,
				"description": record.description,
				"origin": "docket",
				"project": record.project,
			})

	var result: Array[Dictionary] = []
	for entry in entries:
		if _matches_filters(entry, query_text, filter_tags):
			result.append(entry)
	# A filter that matches nothing gives the whole catalog.
	if result.is_empty():
		result = entries
	for entry: Dictionary in result:
		entry["description"] = str(entry.get("description", "")).strip_edges().get_slice("\n", 0).left(160)
	if catalog.status != "ok":
		return {"success": false, "incomplete": true, "skills": result, "count": result.size(),
			"error": "Docket skills could not be listed: %s" % catalog.message}
	return {"success": true, "skills": result, "count": result.size()}


func _matches_filters(entry: Dictionary, query_text: String, filter_tags: Array) -> bool:
	# Text search on name + description
	if not query_text.is_empty():
		var name_lower: String = str(entry.get("name", "")).to_lower()
		var desc_lower: String = str(entry.get("description", "")).to_lower()
		if not name_lower.contains(query_text) and not desc_lower.contains(query_text):
			return false
	# Tag filtering (if we have tags on the entry)
	if not filter_tags.is_empty() and entry.has("tags"):
		var entry_tags: Array = entry.get("tags", [])
		for required_tag in filter_tags:
			if str(required_tag) not in entry_tags:
				return false
	return true


func _activate_dependencies(tool_deps: Array, context: ExecutionContext = null) -> Dictionary:
	var budget_server: MinervaMCPServer = server
	var schemas: Array[Dictionary] = []
	var skipped: Array[String] = []
	var resolved: Array[String] = []
	for dep_name: Variant in tool_deps:
		var name: String = budget_server.canonical_tool_name(str(dep_name))
		if name in resolved:
			continue
		resolved.append(name)
		var search_results: Array[Dictionary] = budget_server.tool_search_index.search(name, "", 1)
		if search_results.is_empty() or str(search_results[0].get("name", "")) != name:
			skipped.append(name)
			continue
		var schema: Dictionary = search_results[0].get("schema", {})
		if schema.is_empty():
			skipped.append(name)
		else:
			schemas.append(schema)

	var admission: Dictionary = {"activated": [], "rejected": [], "evicted": []}
	if context == null or context.origin != "http":
		admission = budget_server.get_context_tool_budget(context).activate_group(schemas)
	var unavailable: Array[String] = []
	for rejected: Dictionary in admission.get("rejected", []):
		unavailable.append(str(rejected.get("name", "")))
	return {
		"activated_tools": admission.get("activated", []),
		"unavailable_tools": unavailable,
		"skipped_tools": skipped,
		"evicted_tools": admission.get("evicted", []),
		"activation_failures": admission.get("rejected", []),
	}


## Readiness describes dependency admission; success still describes the skill
## read/write operation so existing clients retain its established contract.
static func _set_activation_readiness(result: Dictionary, activation: Dictionary) -> void:
	var unavailable: Array = activation.get("unavailable_tools", [])
	var skipped: Array = activation.get("skipped_tools", [])
	result["ready"] = unavailable.is_empty() and skipped.is_empty()
	result["readiness"] = "ready" if result.ready else "degraded"


static func _activation_message(activation: Dictionary) -> String:
	var activated: Array = activation.get("activated_tools", [])
	var unavailable: Array = activation.get("unavailable_tools", [])
	var skipped: Array = activation.get("skipped_tools", [])
	var message := "%d tools activated." % activated.size()
	if unavailable.is_empty() and skipped.is_empty():
		message += " All declared dependencies are ready."
	else:
		message += " Skill readiness is degraded; do not claim all required tools are ready."
	if not unavailable.is_empty():
		message += " %d could not fit the active tool budget." % unavailable.size()
	if not skipped.is_empty():
		message += " %d tool names were not found. Check installed plugin availability and the shipped skill/resource version; use minerva_tool_search to find current tools before execution." % skipped.size()
	return message


## One skill's full details. A local reference, or a skill_id that is a
## SkillManager id (with no project given), is that local skill. Otherwise
## the Docket skill skill_id (or title) names is read afresh (only in
## `project` when given) before anything is applied: its optimization, its
## tool_deps activated as one group, and its targeted hints and insights
## (_targeted_knowledge; when those cannot be read the skill is still given,
## with knowledge_status "error" and a warning). A Docket skill that cannot
## be read is an error saying why, never "not found".
func _skill_get(arguments: Dictionary, context: ExecutionContext) -> Dictionary:
	var skill_id: String = str(arguments.get("skill_id", ""))
	var title: String = str(arguments.get("title", ""))
	var project_name: String = str(arguments.get("project", ""))

	if skill_id.is_empty() and title.is_empty():
		return MCPToolUtils.error("skill_id or title is required")

	var skill_manager = SingletonObject.get_skill_manager()
	var qualified := SkillRef.parse(skill_id)
	if qualified.is_empty() and SkillRef.is_qualified(skill_id):
		return MCPToolUtils.error("%s is not a valid skill reference" % skill_id)
	var local_id := ""
	if qualified.get("origin", "") == SkillRef.LOCAL:
		local_id = str(qualified.id)
	elif qualified.is_empty() and project_name.is_empty() and not skill_id.is_empty() \
			and skill_manager and skill_manager.get_skill(skill_id):
		local_id = skill_id
	if not local_id.is_empty():
		return _local_skill(local_id)

	var selector := skill_id if not skill_id.is_empty() else title
	var found := await docket_skill(selector, project_name)
	if context.is_stopped():
		return context.stopped_result()
	if found.status == "missing":
		return MCPToolUtils.error("Skill not found: %s" % selector)
	if found.status != "found":
		var refused := MCPToolUtils.error("Skill %s could not be read: %s" % [selector, found.message])
		for key in ["code", "candidates"]:
			if found.has(key):
				refused[key] = found[key]
		return refused

	var record: Dictionary = found.item
	var result := {
		"success": true,
		"id": record.id,
		"ref": record.ref,
		"name": record.title,
		"description": record.description,
		"origin": "docket",
		"ready": true,
		"readiness": "ready",
		"project": record.project,
		"type": "skill",
		"instructions": _compose_skill_instructions(record),
		"preconditions": record.preconditions,
		"outcome": record.outcome,
	}
	# Apply the skill's budget before admitting its dependency group.
	var optimization: Dictionary = record.optimization
	if not optimization.is_empty():
		var optimization_result := _apply_skill_optimization(optimization, context)
		if not (optimization_result.applied as Dictionary).is_empty():
			result["optimization_applied"] = optimization_result.applied
		if not (optimization_result.failures as Array).is_empty():
			result["optimization_failures"] = optimization_result.failures

	# Auto-activate tools listed in tool_deps as one protected group.
	var tool_deps: Array = record.tool_deps
	if not tool_deps.is_empty():
		result["tool_deps"] = tool_deps
		var activation := _activate_dependencies(tool_deps, context)
		for key: String in activation:
			if not (activation[key] as Array).is_empty():
				result[key] = activation[key]
		_set_activation_readiness(result, activation)
		result["message"] = _activation_message(activation)

	# Surface model-targeted insights/hints for this skill's domain
	var knowledge := await _targeted_knowledge(record, context.caller_chat_id)
	var msg: String = result.get("message", "")
	var sep := " " if not msg.is_empty() else ""
	if knowledge.status != "ok":
		result["knowledge_status"] = "error"
		result["knowledge_error"] = knowledge.message
		result["warning"] = "Targeted hints and insights could not be read: %s" % knowledge.message
	elif not (knowledge.items as Array).is_empty():
		result["insights"] = knowledge.items
		result["message"] = msg + sep + "%d targeted insights — review before starting." % knowledge.items.size()
	return result


# A local (SkillManager) skill's details, as minerva_get_skill gives them.
func _local_skill(skill_id: String) -> Dictionary:
	var skill_manager = SingletonObject.get_skill_manager()
	var skill = skill_manager.get_skill(skill_id) if skill_manager else null
	if not skill:
		return MCPToolUtils.error("Skill not found: %s" % skill_id)

	var data := {
		"success": true,
		"id": skill.id,
		"ref": SkillRef.local(skill.id),
		"name": skill.name,
		"description": skill.description,
		"origin": skill.origin,
		"type": "profile" if skill.is_profile() else "skill",
		"active": skill_manager.is_active(skill.id),
		"instructions": skill.instructions,
	}

	if skill.has_executable():
		data["executable"] = {
			"path": skill.executable_path,
			"args": Array(skill.executable_args),
			"description": skill.executable_description,
			"working_dir": skill.executable_working_dir,
		}

	if skill.is_profile():
		data["tool_sets"] = Array(skill.tool_sets)
		data["required_servers"] = Array(skill.required_servers)

	return data


func _skill_activate(arguments: Dictionary, context: ExecutionContext) -> Dictionary:
	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return MCPToolUtils.error("Skill manager not available")

	var skill_id: String = arguments.get("skill_id", "")
	if skill_id.is_empty():
		return MCPToolUtils.error("skill_id is required")
	var qualified := SkillRef.parse(skill_id)
	if qualified.get("origin", "") == SkillRef.LOCAL:
		skill_id = str(qualified.id)

	var skill = skill_manager.get_skill(skill_id)
	if not skill:
		# A Docket skill is activated as minerva_get_skill loads it (its
		# tool_deps admitted); why it could not be is its answer.
		return await _skill_get(arguments, context)

	if skill_manager.is_active(skill_id):
		return {"success": true, "skill_id": skill_id, "message": "Already active"}

	await skill_manager.activate_skill(skill_id, server.mcp_manager)
	return {"success": true, "skill_id": skill_id, "message": "Skill activated: %s" % skill.name}


func _skill_deactivate(arguments: Dictionary) -> Dictionary:
	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return MCPToolUtils.error("Skill manager not available")

	var skill_id: String = arguments.get("skill_id", "")
	if skill_id.is_empty():
		return MCPToolUtils.error("skill_id is required")

	var skill = skill_manager.get_skill(skill_id)
	if not skill:
		return MCPToolUtils.error("Skill not found: %s" % skill_id)

	if not skill_manager.is_active(skill_id):
		return {"success": true, "skill_id": skill_id, "message": "Already inactive"}

	skill_manager.deactivate_skill(skill_id, server.mcp_manager)
	return {"success": true, "skill_id": skill_id, "message": "Skill deactivated: %s" % skill.name}


## Create a new docket-backed skill, including tool_deps (which the embedded
## docket_create's MCP schema omits), in `project` or, when none is given, the master.
## Created as a draft, then moved to active unless status "draft" is asked
## for; when that move fails the skill stays a draft, and the result says so
## with its id. Its tools are activated once it exists. Through the Docket
## plugin, the writes are the agent tools minerva_docket_create and
## minerva_docket_transition, dispatched with the caller's context (its
## policies and approvals apply); when the plugin's process changed while
## one was sent, the result is outcome "unknown" (with the id when known),
## never a retry.
func _skill_create(arguments: Dictionary, context: ExecutionContext) -> Dictionary:
	var title: String = str(arguments.get("title", "")).strip_edges()
	if title.is_empty():
		return MCPToolUtils.error("title is required")

	var target := await _skill_write_target(str(arguments.get("project", "")))
	if target.has("error"):
		return target
	var project: String = target.project

	# Forward the skill type's optional fields to docket_create, including
	# tool_deps and optimization, so the persisted item carries them.
	var create_args := {
		"project": project,
		"type": "skill",
		"title": title,
	}
	var forwarded := ["description", "steps", "preconditions", "outcome",
		"tool_deps", "optimization", "tags", "component", "topic", "subtopic", "target"]
	for key in forwarded:
		if arguments.has(key):
			create_args[key] = arguments[key]

	var created := await _docket_write("create", create_args, context, target.target,
		{"tool": "minerva_skill_create", "project": project, "title": title, "outcome": "unknown"})
	var create_result: Dictionary = created.result
	if created.get("unknown", false):
		return _outcome_unknown("created", created.why, str(create_result.get("id", "")), project)
	if not MinervaMCPServer.policy_call_succeeded(create_result):
		return create_result

	var skill_id: String = str(create_result.get("id", ""))
	if skill_id.is_empty():
		return MCPToolUtils.error("docket_create returned no id")

	# Transition to active unless caller asked for draft. New skills start in
	# "draft" state per the schema (skill.initial_state); skill_list filters
	# out drafts by default so we flip to active immediately.
	var requested_status: String = str(arguments.get("status", "active"))
	var final_status: String = "draft"
	var transition_warning := ""
	var activation_outcome_unknown := false
	# Created: a caller stopped from now on is told its id (lifetime.recovery).
	context.lifetime.recovery = {"tool": "minerva_skill_create", "id": skill_id, "project": project, "title": title,
		"status": "draft"}
	if requested_status == "active":
		var moved := await _docket_write("transition", {
			"project": project,
			"id": skill_id,
			"to": "active",
		}, context, target.target, {"tool": "minerva_skill_create", "id": skill_id, "project": project,
			"title": title, "status": "unknown", "outcome": "unknown"})
		if moved.get("unknown", false):
			transition_warning = "Skill created; whether it became active is unknown (%s)" % moved.why
			final_status = "unknown"
			activation_outcome_unknown = true
		elif not MinervaMCPServer.policy_call_succeeded(moved.result):
			transition_warning = "Skill created in draft; transition to active failed: %s" % str(moved.result.get("error", ""))
		else:
			final_status = "active"

	var known := {"tool": "minerva_skill_create", "id": skill_id, "project": project, "title": title,
		"status": final_status}
	if activation_outcome_unknown:
		known["outcome"] = "unknown"
	context.lifetime.recovery = known
	# A call stopped by now activates nothing; the skill exists all the same,
	# and its caller was answered with its id (lifetime.recovery).
	if context.is_stopped():
		return context.stopped_result()

	# Auto-activate declared tools in the caller's budget manager so the
	# skill is immediately usable without a second minerva_activate_skill call.
	var tool_deps: Array = arguments.get("tool_deps", [])
	var activation := _activate_dependencies(tool_deps, context)

	var result := {
		"success": true,
		"id": skill_id,
		"title": title,
		"status": final_status,
		"project": project,
		"activated_tools": activation.activated_tools,
	}
	for key: String in ["unavailable_tools", "skipped_tools", "evicted_tools",
			"activation_failures"]:
		if not (activation[key] as Array).is_empty():
			result[key] = activation[key]
	_set_activation_readiness(result, activation)
	result["message"] = "Skill created. " + _activation_message(activation)
	if not transition_warning.is_empty():
		result["warning"] = transition_warning
	if activation_outcome_unknown:
		result["outcome"] = "unknown"
	return result


## Update fields on an existing docket-backed skill, including tool_deps
## (which the embedded minerva_docket_update's MCP schema omits). `id` (full, a prefix, or
## a qualified reference) must name one skill, in `project` when given;
## anything else, a non-skill item included, is refused. Its status is not
## changed. Written as minerva_skill_create writes (the agent tool
## minerva_docket_update through the Docket plugin; outcome "unknown" when
## the plugin restarted meanwhile). Re-runs auto-activation for tool_deps
## when they change.
func _skill_update(arguments: Dictionary, context: ExecutionContext) -> Dictionary:
	var id: String = str(arguments.get("id", "")).strip_edges()
	if id.is_empty():
		return MCPToolUtils.error("id is required")

	var update_args := {}
	var forwarded := ["title", "description", "steps", "preconditions", "outcome",
		"tool_deps", "optimization", "tags", "component", "topic", "subtopic", "target"]
	for key in forwarded:
		if arguments.has(key):
			update_args[key] = arguments[key]
	if update_args.is_empty():
		return MCPToolUtils.error("No updatable fields provided")

	var found := await docket_skill(id, str(arguments.get("project", "")))
	if found.status == "error":
		return MCPToolUtils.error("Skill %s could not be read: %s" % [id, found.message])
	var record: Dictionary = found.get("item", {})
	var qualified := SkillRef.parse(id)
	# Named by its id: the full id, a qualified reference, or a prefix of four
	# or more hex digits (never by a title that happens to start the same).
	var named_by_id: bool = not record.is_empty() and (not qualified.is_empty() or record.id == id
		or (id.length() >= 4 and id.is_valid_hex_number(false) and str(record.id).to_lower().begins_with(id.to_lower())))
	if not named_by_id:
		return MCPToolUtils.error("No skill has the id %s" % id)

	# Through the Docket plugin the update is held to where the skill was
	# read (the lookup's target), never to whatever holds that name now.
	var project := str(record.project)
	var target := {}
	target = found.get("target", {})
	if target.is_empty():
		return MCPToolUtils.error("Skill %s cannot be updated: where it was read is not known" % id)
	project = str(target.project.get("name", ""))
	update_args["project"] = project
	update_args["id"] = record.id

	var updated := await _docket_write("update", update_args, context, target,
		{"tool": "minerva_skill_update", "id": record.id, "project": project, "outcome": "unknown"})
	if updated.get("unknown", false):
		return _outcome_unknown("updated", updated.why, str(record.id), project)
	if not MinervaMCPServer.policy_call_succeeded(updated.result):
		return updated.result

	var result := {
		"success": true,
		"id": record.id,
		"project": project,
		"updated_fields": update_args.keys().filter(func(k): return k != "id" and k != "project"),
	}

	# If tool_deps was part of the update, re-activate them so the caller's
	# budget manager reflects the new set immediately. We don't try to
	# deactivate removed tools — activation is idempotent and old deps
	# expire naturally via tool_idle_turns.
	if arguments.has("tool_deps"):
		var tool_deps: Array = arguments.get("tool_deps", [])
		var activation := _activate_dependencies(tool_deps, context)
		_set_activation_readiness(result, activation)
		result["message"] = _activation_message(activation)
		for key: String in activation:
			if not (activation[key] as Array).is_empty():
				result[key] = activation[key]

	return result


# Where a new skill is written, bound through DocketHost.skill_target.
func _skill_write_target(project_name: String) -> Dictionary:
	var host: DocketHost = SingletonObject.docket_host
	if host == null:
		return MCPToolUtils.error("no Docket owns Minerva's projects")
	var target := await host.skill_target(project_name)
	if target.status != "ok":
		return MCPToolUtils.error("The skill cannot be written: %s" % target.message)
	return {"project": str(target.project.get("name", "")), "target": target}


# Sends Docket write `tool` ("create", "update" or "transition") with
# `arguments`: as minerva_docket_<tool> through the governed dispatch with the
# caller's `context`, bound (a write_binding for this call only) to `target`
# (DocketHost.skill_target or skill_lookup), so it is refused rather than
# sent to another project that took its project's name meanwhile. Once it is
# sent, a caller stopped is told `sent` (lifetime.dispatch_recovery).
# {result}, plus, when the write was sent but its success was not confirmed
# (the reply was a failure, the plugin restarted, or the call was stopped),
# unknown: true and why: it may or may not have been made. A write refused
# before it was sent is simply its failure.
func _docket_write(tool: String, arguments: Dictionary, context: ExecutionContext, target: Dictionary,
		sent: Dictionary) -> Dictionary:
	var host: DocketHost = SingletonObject.docket_host
	# Coerced now as the dispatch will coerce them (a caller's JSON-string
	# object, say), so the bound arguments are the ones the guard is shown.
	var definition = server.mcp_manager.tool_registry.get("minerva_docket_" + tool)
	if definition != null:
		arguments = MCPToolUtils.coerce_args_to_schema(arguments, definition.input_schema)
	var binding := {"tool": "docket_" + tool, "arguments": arguments.duplicate(true), "target": target}
	# lifetime.dispatched tells whether this write reached the backend; it is
	# set again afterwards as it was, or as this write left it.
	var was_dispatched: bool = context.lifetime.dispatched
	context.lifetime.dispatched = false
	context.lifetime.dispatch_recovery = sent
	var result: Dictionary = await server.call_tool("minerva_docket_" + tool, arguments, context, binding)
	context.lifetime.dispatch_recovery = {}
	var dispatched: bool = context.lifetime.dispatched
	context.lifetime.dispatched = was_dispatched or dispatched
	if MinervaMCPServer.policy_call_succeeded(result) or not dispatched:
		return {"result": result}
	var why := "Docket restarted" if not host.same_process(target.process) \
		else "the call was stopped" if context.is_stopped() \
		else "Docket's reply did not confirm it: %s" % str(result.get("error", "no reply"))
	return {"result": result, "unknown": true, "why": why}


static func _outcome_unknown(what: String, why: String, id: String, project: String) -> Dictionary:
	var result := MCPToolUtils.error("The skill may or may not have been %s (%s); it was not tried again" % [what, why])
	result["outcome"] = "unknown"
	result["project"] = project
	if not id.is_empty():
		result["id"] = id
	return result


func _skill_update_instructions(arguments: Dictionary) -> Dictionary:
	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return MCPToolUtils.error("Skill manager not available")

	var skill_id: String = arguments.get("skill_id", "")
	if skill_id.is_empty():
		return MCPToolUtils.error("skill_id is required")

	var skill = skill_manager.get_skill(skill_id)
	if not skill:
		return MCPToolUtils.error("Skill not found: %s" % skill_id)

	if not skill.is_skill():
		return MCPToolUtils.error("Cannot update instructions on a profile (only user skills)")

	var instructions: String = arguments.get("instructions", "")
	skill.instructions = instructions
	skill_manager.save_config()

	return {
		"success": true,
		"skill_id": skill_id,
		"message": "Instructions updated for: %s" % skill.name,
		"instructions_length": instructions.length(),
	}

#endregion


#region Voice Handlers

func _speech_config(arguments: Dictionary, cfg: VoiceConfig) -> VoiceConfig:
	var selected := VoiceConfig.new()
	selected.voice_name = arguments.get("voice_name", "")
	selected.voice_id = arguments.get("voice_id", "")
	if selected.voice_name.is_empty() and selected.voice_id.is_empty():
		selected.voice_name = cfg.voice_name
		selected.voice_id = cfg.voice_id
	selected.tts_backend = arguments.get("backend", "")
	if selected.tts_backend.is_empty():
		selected.tts_backend = cfg.tts_backend
	selected.tts_volume = cfg.tts_volume
	return selected


func _speak(arguments: Dictionary) -> Dictionary:
	var text: String = arguments.get("text", "")
	if text.is_empty():
		return MCPToolUtils.error("text is required")

	var speech_cfg := _speech_config(arguments, SingletonObject.get_voice_config())

	var chats: ChatPane = SingletonObject.Chats
	if not is_instance_valid(chats):
		return VoiceServiceClient.failure("no_audio_player", "No chat pane is available for speech.")
	var operation := SpeechOperation.new()
	var player := AudioStreamPlayer.new()
	# Synthesis can return before playback completes; the playback owner
	# retains the operation so late output failures still reach finished.
	player.set_meta("speech_operation", operation)
	chats.add_child(player)
	var audio_devices: PluginAudioDevices = SingletonObject.plugin_audio_devices
	operation.finished.connect(func(completion: Dictionary) -> void:
		if audio_devices != null:
			audio_devices.report_failure(completion)
		if is_instance_valid(player):
			player.queue_free(), CONNECT_ONE_SHOT)
	var delivery: SpeechDelivery = SingletonObject.speech_delivery
	var prepared: Dictionary = {"success": true, "log_id": "", "device": "os:" + AudioServer.output_device}
	if delivery != null:
		prepared = delivery.prepare(operation, player, speech_cfg, text, {}, true, str(arguments.get("topic", "")), str(arguments.get("summary", "")))
	if not prepared.success:
		return prepared
	var outcome: Dictionary
	if delivery != null:
		outcome = delivery.start(str(prepared.log_id), text, speech_cfg, operation, player, str(prepared.device))
	else:
		outcome = await SingletonObject.get_voice_client().synthesize_auto_playback_result(text, speech_cfg, operation, player)
		if not outcome.success:
			operation.finish(outcome)
	if not outcome.success:
		return outcome
	var voice: String = speech_cfg.voice_name if not speech_cfg.voice_name.is_empty() else speech_cfg.voice_id
	outcome.merge({"message": "Speech delivery: " + str(outcome.get("delivery", "speaking")),
		"text_length": text.length(), "voice_id": voice, "backend": speech_cfg.tts_backend})
	return outcome


func _speech_directory(directory: String, approved: Array[String]) -> Dictionary:
	var target: Dictionary = PathResolver.resolve_canonical(directory)
	if not target.ok:
		return VoiceServiceClient.failure("invalid_directory", str(target.error))
	var roots: Array[String] = []
	for root: String in approved:
		var resolved: Dictionary = PathResolver.resolve_canonical(root)
		if resolved.ok:
			roots.append(str(resolved.path))
	if not CapabilityBroker.is_path_in_scope(str(target.path), roots):
		return VoiceServiceClient.failure("directory_not_allowed", "Choose user:// or a folder already approved for writes in this chat.")
	return {"success": true, "path": str(target.path)}


func _speak_to_file(arguments: Dictionary, cfg: VoiceConfig, client: VoiceServiceClient,
		approved: Array[String], context: ExecutionContext) -> Dictionary:
	if not arguments.get("text") is String or arguments["text"].is_empty():
		return VoiceServiceClient.failure("invalid_request", "text is required")
	for name: String in ["voice_name", "voice_id", "backend", "directory"]:
		if arguments.has(name) and not arguments[name] is String:
			return VoiceServiceClient.failure("invalid_request", "%s must be a string" % name)
	var directory: String = arguments.get("directory", "user://speech")
	var permitted: Dictionary = _speech_directory(directory, approved)
	if not permitted.success:
		return permitted # No synthesis or directory/file creation on refusal.
	var speech_cfg := _speech_config(arguments, cfg)
	var text: String = arguments["text"]
	var synthesized: Dictionary = await client.synthesize_auto_result(text, speech_cfg)
	if context.is_stopped():
		return VoiceServiceClient.failure("cancelled", "Speech file request cancelled.")
	if not synthesized.success:
		return synthesized
	var audio: PackedByteArray = synthesized.audio
	var stream: AudioStreamWAV = VoiceServiceClient.decode_audio(audio)
	if stream == null:
		return VoiceServiceClient.failure("invalid_audio", "Synthesis audio could not be decoded.")
	# Re-resolve after the network await so a changed link cannot reuse an old check.
	permitted = _speech_directory(directory, approved)
	if not permitted.success:
		return permitted
	var destination: String = str(permitted.path)
	if DirAccess.make_dir_recursive_absolute(destination) != OK:
		return VoiceServiceClient.failure("file_write_failed", "Speech directory could not be created.")
	var now: Dictionary = Time.get_datetime_dict_from_system()
	var stamp: String = "%04d%02d%02d-%02d%02d%02d" % [now.year, now.month, now.day, now.hour, now.minute, now.second]
	var path: String = ProjectSettings.globalize_path(destination.path_join("%s-%s.wav" % [stamp, UUIDGen.v7().right(12)]))
	if FileAccess.file_exists(path):
		return VoiceServiceClient.failure("file_write_failed", "Speech filename already exists; retry the call.")
	if audio.slice(0, 4).get_string_from_ascii() == "RIFF":
		var output: FileAccess = FileAccess.open(path, FileAccess.WRITE)
		if output == null:
			return VoiceServiceClient.failure("file_write_failed", "Speech WAV could not be opened for writing.")
		output.store_buffer(audio)
		output.flush()
		var error: Error = output.get_error()
		output.close()
		if error != OK:
			return VoiceServiceClient.failure("file_write_failed", "Speech WAV could not be written.")
	elif stream.save_to_wav(path) != OK:
		return VoiceServiceClient.failure("file_write_failed", "Speech PCM could not be saved as WAV.")
	var written: FileAccess = FileAccess.open(path, FileAccess.READ)
	if written == null:
		return VoiceServiceClient.failure("file_write_failed", "Speech WAV size could not be read.")
	var bytes: int = written.get_length()
	written.close()
	var voice: String = speech_cfg.voice_name if not speech_cfg.voice_name.is_empty() else speech_cfg.voice_id
	return {"success": true, "path": path, "bytes": bytes, "duration_s": stream.get_length(),
		"voice_id": voice, "backend": speech_cfg.tts_backend}


func _list_voices(arguments: Dictionary) -> Dictionary:
	var backend: String = arguments.get("backend", "")
	return await SingletonObject.get_voice_client().list_voices_result(backend)


## The hints and insights targeted at the calling chat's model for skill
## `record`'s domain: {status: "ok", items: [compact entries]} or {status:
## "error", message}. Components come from the skill's tags and the prefixes
## of its tool_deps; each is queried in the skill's project (at most 10 of
## each type). None, when the chat's model is unknown or the skill has no
## components, is a successful empty result. A failed Docket query is an error.
func _targeted_knowledge(record: Dictionary, caller_chat_id: String) -> Dictionary:
	var identity := ModelTargeting.identify_from_chat(caller_chat_id)
	if identity.is_empty():
		return {"status": "ok", "items": []}

	# Derive hint components from skill tags and tool_deps prefixes
	var components := PackedStringArray()
	for tag in record.tags:
		var t := str(tag).strip_edges().to_lower()
		if not t.is_empty() and t not in components:
			components.append(t)
	for dep in record.tool_deps:
		var prefix: String = str(dep).split("_")[0]
		if not prefix.is_empty() and prefix not in components:
			components.append(prefix)
	if components.is_empty():
		return {"status": "ok", "items": []}

	# Query hints and insights for each component
	var raw_items: Array[Dictionary] = []
	var host: DocketHost = SingletonObject.docket_host
	if host == null:
		return {"status": "error", "message": "no Docket owns Minerva's projects"}
	var read := await host.skill_knowledge(record.project_path, components)
	if read.status != "ok":
		return {"status": "error", "message": read.message}
	for item in read.items:
		if item is Dictionary and not str(item.get("target", "")).is_empty():
			raw_items.append(item)

	# Filter by model target
	var targeted := ModelTargeting.filter_items(raw_items, identity)

	# Build compact output for the LLM
	var result: Array = []
	for item in targeted:
		var entry := {
			"type": str(item.get("type", "")),
			"component": str(item.get("component", "")),
			"title": str(item.get("title", "")),
		}
		if item.get("type") == "hint":
			entry["value"] = str(item.get("value", ""))
		elif item.get("type") == "insight":
			entry["assumed"] = str(item.get("assumed", ""))
			entry["corrected"] = str(item.get("corrected", ""))
		result.append(entry)
	return {"status": "ok", "items": result}


## Apply optimization knobs from a skill's "optimization" dict and report any
## setting that could not be enforced.
func _apply_skill_optimization(optimization: Dictionary,
		context: ExecutionContext) -> Dictionary:
	var budget_server: MinervaMCPServer = server
	var applied := optimization.duplicate(true)
	var failures: Array[Dictionary] = []
	# Tool budget knobs
	if optimization.has("tool_budget"):
		var budget_history: ServiceHistory = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
		var budget_result: Dictionary = budget_server.set_tool_budget(
			int(optimization["tool_budget"]), budget_history)
		if not budget_result.get("applied", false):
			applied.erase("tool_budget")
			var failure := budget_result.duplicate(true)
			failure["setting"] = "tool_budget"
			failures.append(failure)
	if optimization.has("tool_idle_turns"):
		var idle_history: ServiceHistory = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
		budget_server.set_tool_idle_turns(int(optimization["tool_idle_turns"]), idle_history)

	# Round-cap knob (W10): a skill can raise the per-message tool-call ROUND
	# limit for its multi-step workflow without touching the global default.
	# Distinct from tool_budget (which is a TOKEN budget) — this is the
	# MaxToolCallRounds count enforced in ChatPane.handle_tool_calls.
	if optimization.has("max_tool_call_rounds"):
		var rounds_history = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
		if rounds_history and rounds_history is ChatHistory:
			rounds_history.MaxToolCallRounds = int(optimization["max_tool_call_rounds"])

	# ToolMemoryManager knobs (per-chat)
	if optimization.has("context_window") or optimization.has("summary_mode"):
		var history = MCPToolUtils.find_chat_by_id(context.caller_chat_id)
		if history and history is ChatHistory and history.tool_memory_manager:
			var tmm = history.tool_memory_manager
			if optimization.has("context_window"):
				tmm.dehydrate_after_n_rounds = int(optimization["context_window"])
			if optimization.has("summary_mode"):
				var mode: String = str(optimization["summary_mode"])
				if mode == "deterministic":
					# Disable LLM summary calls — use deterministic fallback only
					tmm.summary_call_fn = Callable()
					tmm.fallback_summary_call_fn = Callable()
	return {"applied": applied, "failures": failures}

#endregion

class_name ChatGPTModelManager
extends SelectedModelManager
## Discovers ChatGPT/Codex models available to the signed-in ChatGPT account.

const CHATGPT_MODELS_URL := "https://chatgpt.com/backend-api/codex/models"
# Used only if automatic version discovery has no valid cached result.
const DEFAULT_CLIENT_VERSION := CodexClientVersion.FALLBACK
const CHATGPT_MODEL_ID_BASE := 60000
## Browsing revalidates after five minutes. Manual refresh bypasses this window.
const FRESHNESS_SECONDS := 5 * 60

signal catalog_changed

class CatalogRefresh extends RefCounted:
	signal finished(result: Dictionary)
	var forced: bool = false

var _auth: ChatGPTAuth
var _tree: SceneTree
var _preferences: ConfigFile
var _refresh: CatalogRefresh
var _catalog_generation: int = -1
var _catalog: Dictionary = {}
var _updated_at: int = 0
var _updated_ticks: int = 0
var _last_error: String = ""
var version_resolver := CodexClientVersion.new()


func _init() -> void:
	super("user://chatgpt_models.json", CHATGPT_MODEL_ID_BASE)


func configure_catalog(auth: ChatGPTAuth, tree: SceneTree, preferences: ConfigFile) -> void:
	if _auth != null:
		return
	_auth = auth
	_tree = tree
	_preferences = preferences
	_auth.auth_status_changed.connect(_on_connection_changed)
	_on_connection_changed(_auth.is_authenticated())


func _on_connection_changed(connected: bool) -> void:
	_refresh = null
	_catalog.clear()
	_catalog_generation = _auth.connection_generation
	_updated_at = 0
	_updated_ticks = 0
	_last_error = ""
	catalog_changed.emit()
	if connected:
		refresh_catalog.call_deferred()


func catalog_snapshot() -> Dictionary:
	var connected := _auth != null and _auth.is_authenticated()
	var current := connected and _catalog_generation == _auth.connection_generation
	var snapshot := _catalog.duplicate(true) if current else {}
	var choices: Array = snapshot.get("models", [])
	var error := _last_error if current else ""
	if not connected:
		error = "Connect ChatGPT in Preferences to see available models."
	snapshot["success"] = current and _updated_at > 0 and error.is_empty()
	snapshot["connected"] = connected
	snapshot["models"] = choices
	snapshot["count"] = choices.size()
	snapshot["error"] = error
	snapshot["last_refreshed"] = _updated_at if current else 0
	snapshot["refreshing"] = current and _refresh != null
	snapshot["stale"] = current and _updated_at > 0 and (not error.is_empty() or _catalog_expired())
	return snapshot


func _catalog_expired() -> bool:
	return Time.get_ticks_msec() - _updated_ticks >= FRESHNESS_SECONDS * 1000


func refresh_catalog(force: bool = false) -> Dictionary:
	if _auth == null or not _auth.is_authenticated():
		return catalog_snapshot()
	if _catalog_generation != _auth.connection_generation:
		_on_connection_changed(false)
	var generation := _auth.connection_generation
	if _refresh != null:
		var in_progress := _refresh
		var shared: Dictionary = await in_progress.finished
		if not _is_current(generation):
			return _changed_connection_result()
		if force and not in_progress.forced and shared.get("version_source") == "cache":
			return await refresh_catalog(true)
		return shared.duplicate(true)
	if not force and _updated_at > 0 and _last_error.is_empty() and not _catalog_expired():
		return catalog_snapshot()

	var pending := CatalogRefresh.new()
	pending.forced = force
	_refresh = pending
	catalog_changed.emit()
	var result := await _fetch_catalog(generation, force)
	if not _is_current(generation):
		var discarded := _changed_connection_result()
		pending.finished.emit(discarded)
		return discarded

	_refresh = null
	_last_error = result.get("error", "")
	if _last_error.is_empty():
		_catalog = result
		_updated_at = int(Time.get_unix_time_from_system())
		_updated_ticks = Time.get_ticks_msec()
		var available: Array = _catalog.models
		refresh_selected(available)
	var snapshot := catalog_snapshot() if _is_current(generation) else _changed_connection_result()
	pending.finished.emit(snapshot)
	catalog_changed.emit()
	return snapshot


func _changed_connection_result() -> Dictionary:
	return {"success": false, "models": [], "count": 0, "last_refreshed": 0,
		"stale": false, "error": "ChatGPT connection changed during model discovery."}


func _is_current(generation: int) -> bool:
	return _auth.is_authenticated() and _auth.connection_generation == generation


func _fetch_catalog(generation: int, force: bool) -> Dictionary:
	# The existing backend filters its account catalog by Codex release.
	var override := str(_preferences.get_value("CHATGPT", "client_version", ""))
	var resolved := await version_resolver.resolve(_tree, override, -1, force)
	if not _is_current(generation):
		return {}
	var token_valid := await _auth.ensure_valid_token(_tree)
	if not _is_current(generation):
		return {}
	if not token_valid:
		return {"error": "ChatGPT session expired. Reconnect in Preferences."}

	var http := HTTPRequest.new()
	http.timeout = 15.0
	_tree.root.add_child(http)
	var url := "%s?client_version=%s" % [CHATGPT_MODELS_URL, str(resolved.version).uri_encode()]
	var headers: Array[String] = [
		"Authorization: Bearer %s" % _auth.access_token,
		"ChatGPT-Account-ID: %s" % _auth.account_id,
		"originator: codex_cli_rs",
	]

	var err := http.request(url, headers, HTTPClient.METHOD_GET)
	if err != OK:
		http.queue_free()
		return {"error": "Failed to start ChatGPT model discovery. Try Refresh."}

	var result: Array = await http.request_completed
	http.queue_free()

	var response_code: int = result[1]
	var body: PackedByteArray = result[3]
	var request_result: int = result[0]
	if request_result != HTTPRequest.RESULT_SUCCESS:
		return {"error": "Could not reach ChatGPT for model discovery. Try Refresh."}
	if response_code == 401 or response_code == 403:
		return {"error": "ChatGPT model access was denied (HTTP %d). Check your account or reconnect in Preferences." % response_code}
	if response_code < 200 or response_code > 299:
		return {"error": "ChatGPT model discovery failed (HTTP %d). Try Refresh." % response_code}

	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not parsed is Dictionary:
		return {"error": "ChatGPT returned an invalid model catalog. Try Refresh."}
	var data: Dictionary = parsed
	var entries: Variant = data.get("models")
	if not entries is Array:
		return {"error": "ChatGPT returned an invalid model catalog. Try Refresh."}

	var remote_models: Array = entries
	var normalized := _normalize_models(remote_models)
	if normalized.has("error"):
		return normalized
	normalized["client_version"] = resolved.version
	normalized["version_source"] = resolved.source
	return normalized


func refresh_from_account() -> Dictionary:
	var result := await refresh_catalog(true)
	var choices: Array[Dictionary] = []
	for config: Dictionary in result.models:
		var choice: Dictionary = {}
		for key: String in ["model_name", "display_name", "default_reasoning_level", "supported_reasoning_levels", "description"]:
			choice[key] = config.get(key)
		choices.append(choice)
	result["models"] = choices
	result["selected_count"] = models.size()
	if result.success:
		result.erase("error")
	return result


func add_model(config: Dictionary) -> int:
	if _auth != null and _is_current(_catalog_generation):
		for available: Dictionary in _catalog.get("models", []):
			if available.get("model_name") == config.get("model_name"):
				var selection := available.duplicate(true)
				selection.merge(config, true)
				return super.add_model(selection)
	return super.add_model(config)


func _normalize_models(remote_models: Array) -> Dictionary:
	var normalized: Array[Dictionary] = []
	var seen: Dictionary = {}
	for entry: Variant in remote_models:
		if not entry is Dictionary:
			return {"error": "ChatGPT returned an invalid model catalog entry. Try Refresh."}
		var item: Dictionary = entry
		var raw_visibility: Variant = item.get("visibility", "list")
		if not raw_visibility is String:
			return {"error": "ChatGPT returned an invalid model catalog entry. Try Refresh."}
		var visibility: String = raw_visibility
		if visibility != "list":
			continue
		var slug := _catalog_string(item, "slug" if item.has("slug") else "model", "")
		if slug.is_empty() or slug != slug.strip_edges():
			return {"error": "ChatGPT returned a model without a valid ID. Try Refresh."}
		if seen.has(slug):
			continue
		seen[slug] = true

		var display_name := _catalog_string(item, "display_name", slug)
		var default_reasoning := _catalog_string(item, "default_reasoning_level", "")
		var supported_reasoning := _catalog_array(item, "supported_reasoning_levels", [])
		var default_summary := _normalize_reasoning_summary(_catalog_string(item, "default_reasoning_summary", "auto"))
		var raw_priority: Variant = item.get("priority", 0)
		var priority: int = 0
		if raw_priority is int:
			priority = raw_priority
		elif raw_priority is float:
			var numeric_priority: float = raw_priority
			priority = int(numeric_priority)

		var base_config := {
			"model_name": slug,
			"display_name": display_name,
			"short_name": _generate_short_name(display_name),
			"input_token_cost": 0.0,
			"output_token_cost": 0.0,
			"is_reasoning_model": not supported_reasoning.is_empty() or not default_reasoning.is_empty(),
			"default_reasoning_level": default_reasoning,
			"supported_reasoning_levels": supported_reasoning,
			"description": _catalog_string(item, "description", ""),
			"supports_reasoning_summaries": _catalog_flag(item, "supports_reasoning_summaries"),
			"default_reasoning_summary": default_summary,
			"support_verbosity": _catalog_flag(item, "support_verbosity"),
			"default_verbosity": _catalog_string(item, "default_verbosity", ""),
			"additional_speed_tiers": _catalog_array(item, "additional_speed_tiers", []),
			"input_modalities": _catalog_array(item, "input_modalities", ["text", "image"]),
			"visibility": visibility,
			"supported_in_api": _catalog_flag(item, "supported_in_api"),
			"priority": priority,
			"context_window": _catalog_positive_number(item, "context_window"),
			"max_context_window": _catalog_positive_number(item, "max_context_window"),
			"auto_compact_token_limit": _catalog_positive_number(item, "auto_compact_token_limit"),
			"supports_parallel_tool_calls": _catalog_flag(item, "supports_parallel_tool_calls"),
			"supports_search_tool": _catalog_flag(item, "supports_search_tool"),
			"web_search_tool_type": _catalog_string(item, "web_search_tool_type", "text"),
			"apply_patch_tool_type": item.get("apply_patch_tool_type", null),
			"experimental_supported_tools": _catalog_array(item, "experimental_supported_tools", []),
			"raw_model_info": item,
		}
		base_config["catalog_key"] = slug
		normalized.append(base_config)
	return {"models": normalized}


static func _catalog_array(item: Dictionary, key: String, default: Array) -> Array:
	var value: Variant = item.get(key, default)
	return value if value is Array else default


static func _catalog_string(item: Dictionary, key: String, default: String) -> String:
	var value: Variant = item.get(key, default)
	return value if value is String else default


static func _catalog_flag(item: Dictionary, key: String) -> bool:
	var value: Variant = item.get(key)
	return value is bool and value


static func _catalog_positive_number(item: Dictionary, key: String) -> Variant:
	var value: Variant = item.get(key)
	if value is int and value >= 1:
		return value
	if value is float:
		var number: float = value
		if is_finite(number) and number >= 1.0:
			return int(number)
	return null


## Advertising image input does not grant the hosted image-generation tool.
static func supports_image_generation(config: Dictionary) -> bool:
	var raw: Dictionary = config.get("raw_model_info", {})
	for source: Dictionary in [config, raw]:
		if _catalog_flag(source, "supports_image_generation"):
			return true
		for key: String in ["experimental_supported_tools", "supported_tools", "tools"]:
			for tool: Variant in _catalog_array(source, key, []):
				var name: String = tool if tool is String else ""
				if tool is Dictionary:
					var tool_config: Dictionary = tool
					name = str(tool_config.get("type", tool_config.get("name", "")))
				if name.to_lower() == "image_generation":
					return true
	return false


func _generate_short_name(display_name: String) -> String:
	var short := ""
	var words := display_name.replace("-", " ").replace(".", " ").split(" ")
	for word in words:
		if not word.is_empty() and word[0].to_upper() != word[0].to_lower():
			short += word[0].to_upper()
		if short.length() >= 4:
			break
	if short.is_empty():
		short = "CG"
	return short.left(5)


func _normalize_reasoning_summary(summary: String) -> String:
	var normalized := summary.strip_edges().to_lower()
	if normalized in ["concise", "detailed", "auto"]:
		return normalized
	return ""

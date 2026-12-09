class_name ToolMemoryManager
extends RefCounted

## Centralized tool token lifecycle manager. One instance per ChatHistory.
## Owns: dehydration, floating summary, recovery index, compaction, retrieval dispatch.

# --- Master switch ---
var enabled: bool = false

# --- Analog dials (configurable thresholds) ---
var dehydrate_after_n_rounds: int = 1
var max_floating_summary_chars: int = 2000
var drop_refs_after_n_rounds: int = -1
var max_tool_schema_count: int = 0
# Retired; kept only so legacy fixtures parse. Remove with the obsolete fixture.
var context_budget_tokens: int:
	get: return 0
var max_index_entries: int = 50
## At most one complete result snapshot is retained beyond the recent rounds.
## Zero disables evidence retention independently of the master switch.
var max_evidence_chars: int = 8000

# --- Summary provider ---
var summary_prompt: String = ""
var summary_provider_factory: Callable

# --- Per-chat state (hydrated from ServiceHistory on init) ---
var floating_summary_note_id: String = ""
var tool_memory_state: Dictionary = {}
var telemetry: Dictionary = {}

# --- Chat provider (DI'd for format/estimate/cache) ---
var _chat_provider: BaseProvider

# --- Recovery index (code-maintained, never LLM-summarized) ---
var _recovery_index: Array[Dictionary] = []

# --- Injectable Callables (set by ChatPane) ---
## Signature: (history: ServiceHistory, note_id: String, title: String, content: String, enabled: bool) -> String
var note_upsert_fn: Callable
## Signature: (provider_spec: Dictionary, settings: Dictionary, prompt_text: String) -> Dictionary
## Returns {ok: bool, text: String, error: String, provider_label: String}
var summary_call_fn: Callable
## Same signature as summary_call_fn, for fallback provider. May be empty Callable.
var fallback_summary_call_fn: Callable
## Cached settings from preferences (set via apply_config or _configure)
var summary_settings: Dictionary = {}

# --- Constants ---
const TOOL_WINDOW_LENGTH: int = 4000
const FLOATING_SUMMARY_PROMPT_LENGTH: int = 1200


func _init(history: ServiceHistory = null) -> void:
	if history:
		_hydrate_from_history(history)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

## Project history for API submission, keeping retired tool results paired.
## When disabled, returns items unmodified.
func project(history: ServiceHistory, provider: BaseProvider) -> Array:
	if not enabled:
		return history.HistoryItemList
	_chat_provider = provider
	rebuild_recovery_index(history.HistoryItemList)
	return _project_history_for_prompt(history)


## Update floating summary after tool execution. Blocking per-chat.
## When disabled, skips summarization entirely (raw history preserved).
func fold_tool_result(history: ServiceHistory) -> void:
	if not enabled:
		return
	await _refresh_floating_tool_summary(history)


## Record telemetry update to both self.telemetry and history.AgentContextTelemetry.
func record_telemetry(history: ServiceHistory, update: Dictionary) -> void:
	_record_agent_context_telemetry(history, update)


## Build the recovery index from current history items.
## Code-maintained, lossless — never passes through LLM.
## Called by project() before building the memory header.
func rebuild_recovery_index(items: Array) -> void:
	_recovery_index.clear()
	var round_num := 0
	for item in items:
		if not (item is ChatHistoryItem):
			continue
		if item.IsToolCall:
			round_num += 1
		if item.Role == ChatHistoryItem.ChatRole.TOOL and not item.ToolArtifactNoteId.is_empty():
			_recovery_index.append({
				"note_id": item.ToolArtifactNoteId,
				"tool": item.ToolName,
				"round": round_num,
				"brief": item.ToolSummary.left(80) if not item.ToolSummary.is_empty() else item.ToolName,
			})
	# Enforce max_index_entries — oldest drop off
	if max_index_entries > 0 and _recovery_index.size() > max_index_entries:
		_recovery_index = _recovery_index.slice(-max_index_entries)


## Get the current recovery index (read-only view for memory header injection).
func get_recovery_index() -> Array[Dictionary]:
	return _recovery_index


## Handle retrieval tool call (dispatched from MCP).
## Two modes:
##   Search (no note_id): filter _recovery_index by query, return compact entries
##   Retrieve (note_id provided): return full agent note content
func handle_recall(query: Dictionary) -> Dictionary:
	var note_id: String = str(query.get("note_id", ""))
	if not note_id.is_empty():
		# Retrieve mode — return full agent note content
		var content := _get_agent_note_text(note_id)
		if not content.is_empty():
			return {"content": content, "note_id": note_id, "evidence_provenance": "archive"}
		return {"error": "note not found", "note_id": note_id}

	# Search mode — filter and return index entries
	var search_term: String = str(query.get("query", "")).to_lower()
	var limit: int = int(query.get("limit", 10))
	var results: Array[Dictionary] = []
	for entry in _recovery_index:
		if search_term.is_empty() or search_term in str(entry.get("tool", "")).to_lower() or search_term in str(entry.get("brief", "")).to_lower():
			results.append(entry)
		if results.size() >= limit:
			break
	return {"count": results.size(), "entries": results, "total_archived": _recovery_index.size()}


## Compact chat history when budget exceeded.
func compact(items: Array, keep_recent: int) -> Array:
	if not enabled:
		return items
	# TODO: Phase 2 — migrate from ChatPane compact logic
	if keep_recent >= items.size():
		return items
	return items.slice(-keep_recent)


## Get stats for telemetry/debugging.
func get_stats() -> Dictionary:
	return {
		"enabled": enabled,
		"floating_summary_chars": 0,
		"recovery_index_size": _recovery_index.size(),
		"telemetry": telemetry,
	}


## Apply configuration from Preferences UI.
func apply_config(config: Dictionary) -> void:
	enabled = config.get("enabled", false)
	dehydrate_after_n_rounds = config.get("dehydrate_after_n_rounds", 1)
	max_floating_summary_chars = config.get("max_floating_summary_chars", 2000)
	drop_refs_after_n_rounds = config.get("drop_refs_after_n_rounds", -1)
	max_tool_schema_count = config.get("max_tool_schema_count", 0)
	max_index_entries = config.get("max_index_entries", 50)
	var evidence_limit: int = config.get("max_evidence_chars", 8000)
	max_evidence_chars = maxi(0, evidence_limit)
	summary_prompt = config.get("summary_prompt", "")
	if config.has("summary_provider_factory"):
		summary_provider_factory = config["summary_provider_factory"]
	if config.has("summary_settings"):
		summary_settings = config["summary_settings"]


## Read existing state from a ServiceHistory instance.
func _hydrate_from_history(history: ServiceHistory) -> void:
	floating_summary_note_id = history.AgentFloatingSummaryNoteId
	tool_memory_state = history.AgentToolMemoryState
	telemetry = history.AgentContextTelemetry


## Write current state back to a ServiceHistory instance.
func persist_to_history(history: ServiceHistory) -> void:
	history.AgentFloatingSummaryNoteId = floating_summary_note_id
	history.AgentToolMemoryState = tool_memory_state
	history.AgentContextTelemetry = telemetry


# ---------------------------------------------------------------------------
# Pure helpers
# ---------------------------------------------------------------------------

static func build_tool_ref_message(tool_name: String, note_id: String, _folded_into_floating_summary: bool = false) -> String:
	var parts := PackedStringArray(["t:%s" % tool_name])
	if not note_id.is_empty():
		parts.append("n:%s" % note_id.left(8))
	return "[%s]" % " ".join(parts)


static func _hash_projection_fragment(text: String) -> String:
	if text.is_empty():
		return ""
	return text.sha256_text().left(12)


static func _set_prompt_item_fields(prompt_item: ChatHistoryItem, updates: Dictionary) -> void:
	prompt_item._suppress_save_state = true
	for key in updates.keys():
		prompt_item.set(key, updates[key])
	prompt_item._suppress_save_state = false


static func _trim_tool_memory_text(text: String, limit: int = 160) -> String:
	var trimmed := text.strip_edges().replace("\n", " ")
	if trimmed.length() <= limit:
		return trimmed
	return "%s..." % trimmed.left(limit - 3)


static func _provider_has_property(provider: Object, property_name: String) -> bool:
	for prop in provider.get_property_list():
		if str(prop.get("name", "")) == property_name:
			return true
	return false


func _get_tool_projection_message(item: ChatHistoryItem, floating_summary_active: bool) -> String:
	if floating_summary_active:
		return build_tool_ref_message(item.ToolName, item.ToolArtifactNoteId, true)
	if not item.ToolSummary.is_empty():
		return item.ToolSummary
	if not item.ToolArtifactNoteId.is_empty():
		return build_tool_ref_message(item.ToolName, item.ToolArtifactNoteId, false)
	return "[t:%s]" % item.ToolName


static func _build_collapsed_tool_use_message(tool_calls: Array[Dictionary]) -> String:
	var tool_names := PackedStringArray()
	for tool_call in tool_calls:
		var tool_name := str(tool_call.get("name", "tool"))
		if not tool_name.is_empty():
			tool_names.append(tool_name)
	if tool_names.is_empty():
		return "[tool-use summarized]"
	return "[tool-use summarized: %s]" % ", ".join(tool_names)


# ---------------------------------------------------------------------------
# Agent note text helper
# ---------------------------------------------------------------------------

func _get_agent_note_text(note_id: String) -> String:
	if note_id.is_empty():
		return ""
	# Late-bind SingletonObject to avoid compile-time dependency (it's an autoload).
	var singleton = Engine.get_singleton("SingletonObject") if Engine.has_singleton("SingletonObject") else null
	if not singleton:
		singleton = (Engine.get_main_loop() as SceneTree).root.get_node_or_null("SingletonObject") if Engine.get_main_loop() is SceneTree else null
	if not singleton or not singleton.has_method("get_registered_object"):
		return ""
	var note = singleton.get_registered_object(note_id)
	if not note or not (note is Note):
		return ""
	var controls = note.get_controls_container()
	if controls is NoteTextControls:
		return controls.content
	return ""


# ---------------------------------------------------------------------------
# Summary helpers
# ---------------------------------------------------------------------------

func _build_floating_summary_source(items: Array[ChatHistoryItem], retired_indices: Array[int]) -> String:
	var lines := PackedStringArray()
	for index: int in retired_indices:
		var item: ChatHistoryItem = items[index]
		var metadata := "%s: %s" % [item.ToolName, _trim_tool_memory_text(item.ToolSummary)]
		if not item.ToolArtifactNoteId.is_empty():
			metadata += " (artifact %s)" % item.ToolArtifactNoteId
		lines.append(metadata)
	return _build_deterministic_floating_summary("", "\n".join(lines))


## Saved notes from older versions have no provenance. Rebuild their projected
## content from eligible results, leaving the original note available to read.
func _current_floating_summary(history: ServiceHistory, source: String) -> String:
	if source.is_empty():
		return ""
	var state: Dictionary = history.AgentToolMemoryState.get("floating_summary_source", {})
	if state.get("hash") == source.sha256_text() and state.get("note_id") == history.AgentFloatingSummaryNoteId:
		return _get_agent_note_text(history.AgentFloatingSummaryNoteId)
	return ""


func _build_deterministic_floating_summary(existing_summary: String, source_text: String) -> String:
	var parts := PackedStringArray()
	if not existing_summary.is_empty():
		parts.append(existing_summary.strip_edges())
	if not source_text.is_empty():
		parts.append(source_text.strip_edges())
	var joined := "\n\n---\n\n".join(parts)
	if joined.length() <= TOOL_WINDOW_LENGTH:
		return joined
	return joined.substr(joined.length() - TOOL_WINDOW_LENGTH, TOOL_WINDOW_LENGTH)


# ---------------------------------------------------------------------------
# Telemetry
# ---------------------------------------------------------------------------

func _record_agent_context_telemetry(history: ServiceHistory, update: Dictionary) -> void:
	var telem := history.AgentContextTelemetry.duplicate(true)
	for key in update.keys():
		telem[key] = update[key]
	history.AgentContextTelemetry = telem
	# Mirror to local telemetry cache
	for key in update.keys():
		telemetry[key] = update[key]


# ---------------------------------------------------------------------------
# State builders
# ---------------------------------------------------------------------------

func _build_knowledge_injection_text(history: ServiceHistory) -> String:
	if history.AcquiredKnowledge.is_empty():
		return ""

	var entries: Array[Dictionary] = []
	entries.assign(history.AcquiredKnowledge)
	entries.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		var ak := "%s:%s" % [str(a.get("type", "")), str(a.get("id", ""))]
		var bk := "%s:%s" % [str(b.get("type", "")), str(b.get("id", ""))]
		return ak < bk
	)

	var sections := PackedStringArray()
	sections.append("Here is potentially useful knowledge for this chat. Confirm receipt implicitly and use it when relevant.")
	for entry in entries:
		var header := "[%s %s]" % [str(entry.get("type", "knowledge")).to_upper(), str(entry.get("id", ""))]
		var body := PackedStringArray()
		if not str(entry.get("title", "")).is_empty():
			body.append("Title: %s" % str(entry.get("title", "")))
		if not str(entry.get("description", "")).is_empty():
			body.append("Description: %s" % str(entry.get("description", "")))
		if not str(entry.get("content", "")).is_empty():
			body.append(str(entry.get("content", "")))
		sections.append("%s\n%s" % [header, "\n".join(body)])
	return "\n\n".join(sections)


static func _is_same_version_refusal(result: Dictionary, snapshot_version: Variant) -> bool:
	if result.get("success", true) != false or not (snapshot_version is int or snapshot_version is float):
		return false
	var refusal: Dictionary = result
	var wrapped_value: Variant = result.get("result")
	if wrapped_value is Dictionary:
		var wrapped: Dictionary = wrapped_value
		var error_value: Variant = wrapped.get("error")
		if error_value is Dictionary:
			refusal = error_value
	var code: String = str(refusal.get("code", refusal.get("error_code", "")))
	var got: Variant = refusal.get("got")
	return code == "version_mismatch" and (got is int or got is float) and got == snapshot_version


## A bounded exact-result snapshot, never a second prose summary. Calls with
## unknown effects invalidate it globally. Read-only calls and explicit
## precondition refusals at the observed version can preserve it. A new user
## exchange resets it because external edits between turns are unobservable.
## New substantive results supersede old ones, even when too large to retain.
static func select_result_evidence(items: Array[ChatHistoryItem], char_limit: int) -> Dictionary:
	var evidence := {"status": "none", "index": -1, "note_id": "", "tool": "", "call_id": ""}
	var calls := {}
	var unresolved: Dictionary = {}
	var snapshot_version: Variant = null
	for i in range(items.size()):
		var item := items[i]
		if item.Role == ChatHistoryItem.ChatRole.USER:
			evidence = {"status": "none", "index": -1, "note_id": "", "tool": "", "call_id": ""}
			calls.clear()
			unresolved.clear()
			snapshot_version = null
		if item.IsToolCall:
			for tool_call: Dictionary in item.ToolCalls:
				calls[str(tool_call.get("id", ""))] = tool_call.get("arguments", {})
		if item.Role != ChatHistoryItem.ChatRole.TOOL:
			continue
		var parser := JSON.new()
		var parse_error: Error = parser.parse(item.Message)
		var parsed: Variant = parser.data if parse_error == OK else null
		var result: Dictionary = parsed if parsed is Dictionary else {}
		# A refused argument schema executes nothing. A version guard can also
		# confirm a refusal at the snapshot's version before any edit ran.
		var schema_refusal: bool = result.get("success", true) == false \
			and str(result.get("error_code", "")) == "schema_mismatch"
		if not item.ToolReadOnly and not schema_refusal and evidence.status != "none" \
			and not _is_same_version_refusal(result, snapshot_version):
			if evidence.has("hash") and evidence.get("complete", false) and evidence.status != "invalidated":
				unresolved = evidence.duplicate(true)
			evidence["status"] = "invalidated"
			evidence["index"] = -1
		if not parsed is Dictionary:
			# A windowed/non-JSON result cannot be certified complete. Keep an
			# exact archive pointer instead of reusing an older result.
			evidence = {"status": "retrieve_required", "index": -1,
				"note_id": item.ToolArtifactNoteId, "tool": item.ToolName,
				"call_id": item.ToolCallId, "parse_error": parse_error}
			snapshot_version = null
			continue
		if result.is_empty() or result.has("error") or result.get("success", true) == false:
			continue
		if result.get("evidence_provenance") == "archive":
			continue  # Historical content cannot verify a live artifact.
		var substantive := false
		for key: String in ["data", "content", "text", "rows", "cells", "tables"]:
			var payload: Variant = result.get(key)
			if payload is String:
				var text: String = payload
				substantive = not text.is_empty()
			elif payload is Array:
				var payload_array: Array = payload
				substantive = not payload_array.is_empty()
			elif payload is Dictionary:
				var payload_object: Dictionary = payload
				substantive = not payload_object.is_empty()
			if substantive:
				break
		if not substantive:
			continue
		var source: Dictionary = calls.get(item.ToolCallId, {})
		var locator := {}
		for key: String in ["document_id", "view_id", "editor_name", "path", "range"]:
			if source.has(key):
				locator[key] = source[key]
		var truncated: bool = result.get("truncated", false)
		var text_truncated: bool = result.get("text_truncated", false)
		var complete: bool = not truncated and not text_truncated
		if complete:
			unresolved.clear()
		snapshot_version = result.get("version") if complete else null
		var fits: bool = char_limit > 0 and item.Message.length() <= char_limit and complete
		evidence = {"status": "retained_snapshot" if fits else "retrieve_required",
			"index": i if fits else -1, "note_id": item.ToolArtifactNoteId,
			"tool": item.ToolName, "call_id": item.ToolCallId,
			"source": locator, "chars": item.Message.length(),
			"hash": _hash_projection_fragment(item.Message), "complete": complete}
	evidence["unresolved_invalidation"] = unresolved
	return evidence


## Only an invalidated substantive snapshot in this user exchange needs recovery.
## A write without a preceding snapshot, or expected windowed text alone, does not.
func completion_recovery_note(history: ServiceHistory, recovering: bool = false) -> String:
	var evidence: Dictionary = select_result_evidence(history.HistoryItemList, max_evidence_chars)
	var fresh: bool = evidence.has("hash") and evidence.get("complete", false) and evidence.get("status") != "invalidated"
	var unresolved: Dictionary = evidence.get("unresolved_invalidation", {})
	if unresolved.is_empty() and not (recovering and not fresh):
		return ""
	var source: Dictionary = unresolved if not unresolved.is_empty() else evidence
	return ("Artifact verification from %s source=%s remains unresolved. "
		+ "Read the current artifact again before reporting its contents. "
		+ "An archived result or success receipt does not verify its current state.") % [
		str(source.get("tool", "")), JSON.stringify(source.get("source", {})).left(240)]


func _build_tool_memory_projection_state(history: ServiceHistory, floating_summary_text: String, evidence: Dictionary = {}) -> Dictionary:
	var latest_tool_idx := -1
	var total_tool_results := 0
	var first_user_message := ""

	for i in range(history.HistoryItemList.size()):
		var item := history.HistoryItemList[i]
		if first_user_message.is_empty() and item.Role == ChatHistoryItem.ChatRole.USER and not item.Message.strip_edges().is_empty():
			first_user_message = _trim_tool_memory_text(item.Message, 180)
		if item.Role != ChatHistoryItem.ChatRole.TOOL:
			continue
		total_tool_results += 1
		latest_tool_idx = i

	var latest_tool_call_ids := {}
	var latest_tool_name := ""
	var latest_tool_note_id := ""
	if latest_tool_idx >= 0:
		var latest_tool: ChatHistoryItem = history.HistoryItemList[latest_tool_idx]
		latest_tool_name = latest_tool.ToolName
		latest_tool_note_id = latest_tool.ToolArtifactNoteId
		if not latest_tool.ToolCallId.is_empty():
			latest_tool_call_ids[latest_tool.ToolCallId] = true

	var state := {
		"version": 4,
		"evidence": evidence,
		"active": {
			"task": first_user_message,
			"latest_tool": latest_tool_name,
			"latest_tool_note_id": latest_tool_note_id,
			"floating_summary_note_id": history.AgentFloatingSummaryNoteId,
		},
		"status": {
			"floating_summary_active": not floating_summary_text.is_empty(),
			"knowledge_items": history.AcquiredKnowledge.size(),
			"stale_tool_results": maxi(0, total_tool_results - 1),
			"tool_result_count": total_tool_results,
		},
	}
	if history.AgentToolMemoryState.has("floating_summary_source"):
		state["floating_summary_source"] = history.AgentToolMemoryState["floating_summary_source"]
	if history.AgentToolMemoryState.has("retired_batches"):
		state["retired_batches"] = history.AgentToolMemoryState["retired_batches"]
	if history.AgentToolMemoryState != state:
		history.AgentToolMemoryState = state

	return {
		"latest_tool_idx": latest_tool_idx,
		"latest_tool_call_ids": latest_tool_call_ids,
		"state": state,
	}


func _build_tool_memory_header_text(state: Dictionary) -> String:
	if state.is_empty():
		return ""

	var active: Dictionary = state.get("active", {})
	var status: Dictionary = state.get("status", {})
	var floating_summary_active := bool(status.get("floating_summary_active", false))
	var evidence: Dictionary = state.get("evidence", {})
	if not floating_summary_active and evidence.get("status", "none") == "none":
		return ""

	var lines := PackedStringArray(["[tm v4]"])
	var task := str(active.get("task", ""))
	if not task.is_empty():
		lines.append("task=%s" % task)
	var latest_tool := str(active.get("latest_tool", ""))
	if not latest_tool.is_empty():
		lines.append("latest=%s" % latest_tool)
	var floating_note_id := str(active.get("floating_summary_note_id", ""))
	if not floating_note_id.is_empty():
		lines.append("floating=%s" % floating_note_id.left(8))
	var latest_tool_note_id := str(active.get("latest_tool_note_id", ""))
	if not latest_tool_note_id.is_empty():
		lines.append("latest_note=%s" % latest_tool_note_id.left(8))
	if evidence.get("status", "none") != "none":
		lines.append("result_evidence=%s tool=%s call=%s note=%s" % [evidence.status,
			evidence.get("tool", ""), evidence.get("call_id", ""), evidence.get("note_id", "")])
		lines.append("source=%s" % JSON.stringify(evidence.get("source", {})).left(240))
		lines.append("Evidence is an exact tool-result snapshot, not a live document guarantee. After edits or formatting, read the finished artifact again before reporting its contents or calculations. An invalidated snapshot or recalled archive is historical; retrieve oversized results in pages and re-read after mutations. Receipts and floating summaries are not proof of artifact contents.")
	var archived_count := _recovery_index.size()
	if archived_count > 0:
		lines.append("archived=%d (use minerva_tool_memory_search to browse/retrieve)" % archived_count)
	lines.append("stats=tools:%d stale:%d knowledge:%d" % [
		int(status.get("tool_result_count", 0)),
		int(status.get("stale_tool_results", 0)),
		int(status.get("knowledge_items", 0)),
	])
	return "\n".join(lines)


class ToolBatch:
	var start: int
	var pending: Dictionary[String, bool] = {}
	var results: Array[int] = []
	var identified: bool = false

	func complete() -> bool:
		return identified and pending.is_empty() and not results.is_empty()

	func retirement_key(items: Array[ChatHistoryItem]) -> String:
		var result_keys := PackedStringArray()
		for index: int in results:
			var item: ChatHistoryItem = items[index]
			var artifact_key := item.ToolArtifactNoteId
			if artifact_key.is_empty():
				# A legacy result without an archive cannot be retrieved from a stub.
				return ""
			result_keys.append("%s:%s" % [item.ToolCallId, artifact_key])
		result_keys.sort()
		return JSON.stringify(result_keys).sha256_text()


class ToolChain:
	var batches: Array[ToolBatch] = []
	var unmatched_results: Array[int] = []


func _scan_tool_batches(items: Array[ChatHistoryItem]) -> ToolChain:
	var chain := ToolChain.new()
	var owner_by_call: Dictionary[String, int] = {}
	for i: int in range(items.size()):
		var item: ChatHistoryItem = items[i]
		if item.IsToolCall and item.Role in [ChatHistoryItem.ChatRole.ASSISTANT, ChatHistoryItem.ChatRole.MODEL]:
			var batch := ToolBatch.new()
			batch.start = i
			for tool_call: Dictionary in item.ToolCalls:
				var id := str(tool_call.get("id", ""))
				if not id.is_empty():
					batch.pending[id] = true
					owner_by_call[id] = chain.batches.size()
			batch.identified = batch.pending.size() == item.ToolCalls.size()
			chain.batches.append(batch)
		elif item.Role == ChatHistoryItem.ChatRole.TOOL:
			if not owner_by_call.has(item.ToolCallId):
				chain.unmatched_results.append(i)
				continue
			var batch: ToolBatch = chain.batches[owner_by_call[item.ToolCallId]]
			batch.results.append(i)
			batch.pending.erase(item.ToolCallId)
	return chain


func _get_latest_tool_chain_state(items: Array[ChatHistoryItem]) -> Dictionary:
	var chain := _scan_tool_batches(items)
	var batches := chain.batches
	var unmatched_results := chain.unmatched_results
	var retained_calls: Dictionary[int, bool] = {}
	var retained_results: Dictionary[int, bool] = {}
	var retired_results: Array[int] = []
	var first_recent := maxi(0, batches.size() - maxi(1, dehydrate_after_n_rounds))
	var latest_result := -1
	for i: int in range(batches.size()):
		var batch: ToolBatch = batches[i]
		if i >= first_recent or not batch.identified or not batch.pending.is_empty():
			retained_calls[batch.start] = true
			for result_index: int in batch.results:
				retained_results[result_index] = true
				latest_result = maxi(latest_result, result_index)
		else:
			retired_results.append_array(batch.results)

	# A legacy result with no identifiable call cannot contribute to a summary.
	if retained_results.is_empty() and not unmatched_results.is_empty():
		latest_result = unmatched_results.back()
		retained_results[latest_result] = true
	retired_results.sort()
	return {
		"latest_tool_call_message_idx": batches.back().start if not batches.is_empty() else -1,
		"retained_tool_result_indices": retained_results,
		"retained_tool_call_message_indices": retained_calls,
		"retired_tool_result_indices": retired_results,
		"latest_tool_idx": latest_result,
	}


# ---------------------------------------------------------------------------
# Main orchestrators
# ---------------------------------------------------------------------------

## The watermark records batch identities, so deleting a compacted prefix
## cannot move retirement onto newer tool results.
func retire_for_budget(history: ServiceHistory, provider: BaseProvider, input: int, target: int,
		predicate: Callable) -> bool:
	if not enabled or input <= target:
		return false
	var items := history.HistoryItemList
	if predicate.is_valid():
		var selected: Array[ChatHistoryItem] = []
		for item: ChatHistoryItem in items:
			var selection: Array = predicate.call(item)
			if selection[0]:
				selected.append(item)
			if not selection[1]:
				break
		items = selected
	var state := history.AgentToolMemoryState.duplicate()
	var previous: Dictionary = state.get("retired_batches", {})
	var retired := previous.duplicate()
	var evidence := select_result_evidence(items, max_evidence_chars)
	var evidence_index: int = -1 if predicate.is_valid() else evidence.get("index", -1)
	var estimated := input
	var batches := _scan_tool_batches(items).batches
	var newest_completed: ToolBatch
	for batch: ToolBatch in batches:
		if batch.complete():
			newest_completed = batch
	for batch: ToolBatch in batches:
		if estimated <= target or batch == newest_completed:
			break
		if not batch.complete():
			continue
		var key := batch.retirement_key(items)
		if key.is_empty() or retired.has(key):
			continue
		retired[key] = true
		for index: int in batch.results:
			var item: ChatHistoryItem = items[index]
			var stub_tokens := ContextTokenEstimate.tokens(provider.Format(_retired_tool_result(item)))
			if index == evidence_index:
				# The exact snapshot stays available at the prompt tail.
				estimated += stub_tokens
			else:
				estimated += stub_tokens - ContextTokenEstimate.tokens(provider.Format(item))
	if retired == previous:
		return false
	state["retired_batches"] = retired
	history.AgentToolMemoryState = state
	tool_memory_state = state
	return true


func _retired_tool_result(item: ChatHistoryItem) -> ChatHistoryItem:
	var summary := _get_tool_projection_message(item, false).replace("\n", " ")
	if not item.ToolArtifactNoteId.is_empty():
		summary += " [note_id=%s]" % item.ToolArtifactNoteId
	var stub := item.duplicate_for_prompt()
	_set_prompt_item_fields(stub, {"Message": summary})
	return stub


func _project_history_for_prompt(history: ServiceHistory) -> Array:
	var items := history.HistoryItemList
	var projected: Array[ChatHistoryItem] = items.duplicate()
	var retired: Dictionary = history.AgentToolMemoryState.get("retired_batches", {})
	var evidence := select_result_evidence(items, max_evidence_chars)
	var evidence_index: int = evidence.get("index", -1)
	var retired_results := 0
	var chars_removed := 0
	if not retired.is_empty():
		for batch: ToolBatch in _scan_tool_batches(items).batches:
			if not batch.complete() or not retired.has(batch.retirement_key(items)):
				continue
			for index: int in batch.results:
				var stub := _retired_tool_result(items[index])
				projected[index] = stub
				retired_results += 1
				chars_removed += maxi(0, items[index].Message.length() - stub.Message.length())
				if index == evidence_index:
					evidence["retired"] = true

	_build_tool_memory_projection_state(history, "", evidence)
	_record_agent_context_telemetry(history, {
		"result_evidence": evidence,
		"result_evidence_limit_chars": max_evidence_chars,
		"last_projection_items_dehydrated": retired_results,
		"last_projection_chars_removed": chars_removed,
		"knowledge_items": history.AcquiredKnowledge.size(),
		"floating_summary_active": false,
		"tool_memory_header_chars": 0,
		"tool_memory_hash": "",
		"floating_summary_hash": "",
		"floating_summary_prompt_chars": 0,
		"projection_prefix_hash": "",
		"collapsed_tool_use_items": 0,
		"collapsed_tool_result_items": retired_results,
	})
	return projected


## After the first retirement, growing knowledge and changing evidence belong after the newest message.
func prompt_context_tail(history: ServiceHistory, include_history_evidence: bool = true) -> String:
	if not enabled:
		return ""
	var state := history.AgentToolMemoryState
	var retired: Dictionary = state.get("retired_batches", {})
	if retired.is_empty():
		return ""
	var parts := PackedStringArray()
	var knowledge := _build_knowledge_injection_text(history)
	if not knowledge.is_empty():
		parts.append(knowledge)
	if not include_history_evidence:
		return "\n\n".join(parts)
	var guidance := _build_tool_memory_header_text(state)
	if not guidance.is_empty():
		parts.append(guidance)
	var evidence: Dictionary = state.get("evidence", {})
	if evidence.get("retired", false):
		var index: int = evidence["index"]
		var item: ChatHistoryItem = history.HistoryItemList[index]
		parts.append("[Exact result snapshot: %s call=%s]\n%s" % [item.ToolName, item.ToolCallId, item.Message])
	return "\n\n".join(parts)


func _refresh_floating_tool_summary(history: ServiceHistory) -> void:
	if not summary_call_fn.is_valid():
		_record_agent_context_telemetry(history, {"floating_summary_enabled": false})
		return

	var batch_state := _get_latest_tool_chain_state(history.HistoryItemList)
	var retired_indices: Array[int] = batch_state.retired_tool_result_indices
	var combined_source := _build_floating_summary_source(history.HistoryItemList, retired_indices)
	if combined_source.is_empty() or not _current_floating_summary(history, combined_source).is_empty():
		return

	var settings := summary_settings
	var configured_prompt: String = str(settings.get("summary_prompt", "")).strip_edges()
	if configured_prompt.is_empty():
		configured_prompt = "Create a compact rolling summary of prior tool activity for an agent chat. Preserve important IDs, failures, file paths, item IDs, note IDs, and decisions. Omit chatter. Keep it concise but information-dense."
	# Substitute {batch_size} placeholder if present
	if configured_prompt.contains("{batch_size}"):
		configured_prompt = configured_prompt.replace("{batch_size}", str(dehydrate_after_n_rounds))
	var prompt_text := "%s\n\nArchived tool metadata (%d results):\n%s" % [configured_prompt, retired_indices.size(), combined_source]
	var primary_result: Dictionary = await summary_call_fn.call(settings.get("primary_provider", {}), settings, prompt_text)
	var summary_text := str(primary_result.get("text", ""))
	var fallback_result: Dictionary = {}

	if summary_text.is_empty() and primary_result.get("error_code", "") != "model_not_available" and fallback_summary_call_fn.is_valid():
		fallback_result = await fallback_summary_call_fn.call(settings.get("fallback_provider", {}), settings, prompt_text)
		summary_text = str(fallback_result.get("text", ""))

	var used_deterministic_fallback := false
	if summary_text.is_empty():
		summary_text = combined_source
		used_deterministic_fallback = not summary_text.is_empty()
	if summary_text.is_empty():
		_record_agent_context_telemetry(history, {
			"floating_summary_enabled": true,
			"floating_summary_error": "summary_generation_failed",
			"floating_summary_primary_error": str(primary_result.get("error", "")),
			"floating_summary_primary_provider": str(primary_result.get("provider_label", "")),
			"floating_summary_fallback_error": str(fallback_result.get("error", "")),
			"floating_summary_fallback_provider": str(fallback_result.get("provider_label", "")),
		})
		return

	if note_upsert_fn.is_valid():
		var note_id: String = note_upsert_fn.call(history, history.AgentFloatingSummaryNoteId, "Floating Tool Summary", summary_text, false)
		if not note_id.is_empty():
			history.AgentFloatingSummaryNoteId = note_id
			var state: Dictionary = history.AgentToolMemoryState.duplicate()
			state["floating_summary_source"] = {"hash": combined_source.sha256_text(), "note_id": note_id}
			history.AgentToolMemoryState = state
	_record_agent_context_telemetry(history, {
		"floating_summary_enabled": true,
		"floating_summary_items": retired_indices.size(),
		"floating_summary_note_id": history.AgentFloatingSummaryNoteId,
		"floating_summary_primary_error": str(primary_result.get("error", "")),
		"floating_summary_primary_provider": str(primary_result.get("provider_label", "")),
		"floating_summary_fallback_error": str(fallback_result.get("error", "")),
		"floating_summary_fallback_provider": str(fallback_result.get("provider_label", "")),
		"floating_summary_mode": "deterministic" if used_deterministic_fallback else ("fallback" if not fallback_result.is_empty() and str(fallback_result.get("text", "")).length() > 0 else "primary"),
	})

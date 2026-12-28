class_name PolicyEngine
extends RefCounted
## Loads, compiles, and evaluates policy rules from the Docket.
##
## Usage:
##   var engine := PolicyEngine.new()
##   engine.reload()                         # clear cached rules
##   var result := await engine.admit("minerva_bash", {"command": "git push --force"})
##   if not result["allowed"]:
##       print(result["error"])
##
## Admission uses the most recent complete read of the current Docket source.
## A governed call proceeds unenforced when rules cannot be read. In-app agents
## require a reachable Docket endpoint. Policy queries report availability.

# ── Dependencies ───────────────────────────────────────────────────────────────

var _normalizer: ActionNormalizer
var _scope_state: RiskScopeState

# ── State ──────────────────────────────────────────────────────────────────────

## Compiled rules sorted by priority descending.
var _rules: Array[Dictionary] = []

## The plugin-read policy items the rules were compiled from (JSON), so
## unchanged items are not compiled again.
var _compiled_from := ""
var _reported_availability := ""
var _docket_unreachable := false

## Plugin policy reads started, and the latest of them whose items were taken
## (refresh()): a read that finishes after a later one was taken is older
## than the rules in force, so it is not taken.
var _reads_started := 0
var _read_taken := 0

## How many times refresh() reads again when a read overlapped a change to
## Docket or a newer read.
const READ_ATTEMPTS := 3
const REFRESH_ACTIVITY_MSEC := 60000

var cache_max_age_msec: int = 5000
var refresh_interval_seconds: float = 2.0
var _cache_source: Array = []
var _cache_read_started_msec := 0
var _last_admission_msec := 0
var _invalidation := 0
var _background_scheduled := false

## Rule IDs bypassed for the current session.
var _session_overrides: Dictionary = {}   # rule_id -> true

## In-memory observation buffer drained by the telemetry layer.
var _observation_log: Array[Dictionary] = []


func _init() -> void:
	_normalizer = ActionNormalizer.new()
	_scope_state = RiskScopeState.new()


# ── Public API ─────────────────────────────────────────────────────────────────

## Clear cached rules; the next admit/refresh reads the hosted owner.
func reload() -> void:
	_rules.clear()
	_compiled_from = ""
	_cache_source = []
	_invalidation += 1
	var host: Variant = _get_docket_host()
	if host is DocketHost:
		var docket_host: DocketHost = host
		docket_host.clear_skill_catalog()


## Brings the rules up to date with their owner: "" when they are, else why
## they could not be read. Hosted rules are read now (again when the read
## overlapped a change to Docket, or a newer read was taken first), and compiled again
## only when the items changed. Nothing is awaited between taking the items
## and returning, so the caller evaluates the rules just read.
func refresh() -> String:
	var result := await _refresh_rules()
	return str(result.error)


func _refresh_rules(background: bool = false) -> Dictionary:
	for attempt in READ_ATTEMPTS:
		var host: Variant = _get_docket_host()
		if host == null:
			return _report_availability(host, "no Docket owns Minerva's projects", true)
		var source := _read_source(host)
		var invalidation := _invalidation
		_reads_started += 1
		var started := _reads_started
		var read_started_msec := Time.get_ticks_msec()
		var read: Dictionary = await host.policy_items()
		if invalidation != _invalidation or host != _get_docket_host() or source != _read_source(host) \
				or read.get("changed", false) or started < _read_taken:
			if background:
				return {}
			continue
		if read.has("error"):
			return _report_availability(host, str(read.error), read.get("unreachable", false))
		_read_taken = started
		var fingerprint := JSON.stringify(read.items)
		if fingerprint != _compiled_from:
			_rules = _compile_all(read.items)
			_compiled_from = fingerprint
		# The read can decide the caller that awaited it even if it is too old to reuse.
		_cache_source = source
		_cache_read_started_msec = read_started_msec
		return _report_availability(host, "")
	return _report_availability(_get_docket_host(), "Docket kept changing while the policies were read")


static func _read_source(host: Variant) -> Array:
	if not is_instance_valid(host):
		return []
	var owner: Object = host
	return owner.call("policy_read_source") if owner.has_method("policy_read_source") else []


func _schedule_background_refresh(host: Variant, delay: float) -> void:
	if _background_scheduled or Time.get_ticks_msec() - _last_admission_msec >= REFRESH_ACTIVITY_MSEC \
			or not is_instance_valid(host) or not host is Node:
		return
	var owner: Node = host
	if not owner.is_inside_tree() or not owner.has_method("policy_read_source"):
		return
	_background_scheduled = true
	var tree := owner.get_tree()
	tree.create_timer(delay).timeout.connect(_refresh_while_active)


func _refresh_while_active() -> void:
	var started := Time.get_ticks_msec()
	if started - _last_admission_msec >= REFRESH_ACTIVITY_MSEC:
		_background_scheduled = false
		return
	await _refresh_rules(true)
	_background_scheduled = false
	var elapsed_seconds := (Time.get_ticks_msec() - started) / 1000.0
	_schedule_background_refresh(_get_docket_host(), maxf(0.0, refresh_interval_seconds - elapsed_seconds))


func _report_availability(host: Variant, reason: String, unreachable: bool = false) -> Dictionary:
	if not reason.is_empty():
		_cache_source = []
	_docket_unreachable = unreachable
	var notice := reason
	if unreachable:
		notice = "in-app calls refused, other governed calls proceed unenforced: " + reason
	elif not reason.is_empty():
		notice = "policy unenforced: " + reason
	if _reported_availability != notice:
		_reported_availability = notice
		print("[PolicyEngine] " + (notice if not notice.is_empty() else "policy enforcement resumed"))
	if host is Object:
		var owner: Object = host
		if owner.has_method("set_policy_unenforced_reason"):
			owner.call("set_policy_unenforced_reason", reason)
	return {"error": reason, "unreachable": unreachable}


## The policy decision for a governed call, taken on the rules as they stand
## now (see refresh()). Only the in-app agent needs a reachable endpoint.
func admit(tool_name: String, arguments: Dictionary, caller_id: String = "", origin: String = "module") -> Dictionary:
	var previously_active := _last_admission_msec
	_last_admission_msec = Time.get_ticks_msec()
	if _last_admission_msec - previously_active >= REFRESH_ACTIVITY_MSEC:
		_cache_source = []
		_invalidation += 1
	var host: Variant = _get_docket_host()
	_schedule_background_refresh(host, refresh_interval_seconds)
	if not _cache_source.is_empty() and _last_admission_msec - _cache_read_started_msec <= cache_max_age_msec \
			and _cache_source == _read_source(host):
		return evaluate(tool_name, arguments, caller_id)
	var availability := await _refresh_rules()
	var why: String = availability.error
	if not why.is_empty():
		if origin == "internal" and availability.unreachable:
			return docket_unreachable_result(why)
		return {"allowed": true}
	return evaluate(tool_name, arguments, caller_id)


static func docket_unreachable_result(why: String) -> Dictionary:
	return {"allowed": false, "effect": "unavailable", "reason": why, "allowed_next_actions": [],
		"success": false, "error": "Docket is unreachable: " + why,
		"error_code": "docket_unreachable", "retryable": true}


## Advisory check for an internal follow-up call using the preceding admission.
## It spends no scope actions and records no observations.
func blocks_next_internal_call(tool_name: String, arguments: Dictionary, caller_id: String) -> bool:
	if not _reported_availability.is_empty():
		return _docket_unreachable
	var facts: Dictionary = _normalizer.normalize(tool_name, arguments)
	for rule: Dictionary in _rules:
		if not _session_overrides.has(rule["rule_id"]) and _effective_effect(rule) == "block" \
				and _matches(rule, tool_name, arguments, facts, caller_id, _scope_state.is_active_after_tick):
			return true
	return false


## Explicit policy queries retain truthful availability and retry information.
func unavailable_result(why: String) -> Dictionary:
	var host = _get_docket_host()
	if host != null and host.has_method("stopped_by_user") and host.stopped_by_user():
		return host.stopped_result().merged({"allowed": false, "effect": "unavailable",
			"reason": why, "allowed_next_actions": [], "success": false})
	var retryable: bool = host != null and host.has_method("pickup_pending") and host.pickup_pending()
	return {
			"allowed": false,
			"effect": "unavailable",
			"reason": why,
			"allowed_next_actions": [],
			"success": false,
			"error": "Policy unavailable, so the call was not made: %s" % why,
			"error_code": "docket_not_ready" if retryable else "policy_unavailable",
			"retryable": retryable,
		}


## Evaluate a tool call against all loaded rules.
## Returns an allowed or blocked response Dictionary.
## caller_id: chat ID for per-chat scope isolation. Empty string = global scope (backward compat).
## The scopes an allowed call's rules activate are only staged, in the
## result's "scopes": commit_scopes() activates them once the call has
## succeeded (and its required knowledge was delivered), so a call that is
## refused, fails or is stopped activates none.
func evaluate(tool_name: String, arguments: Dictionary, caller_id: String = "") -> Dictionary:
	# Get normalized action facts.
	var facts: Dictionary = _normalizer.normalize(tool_name, arguments)

	# Age all scopes.
	_scope_state.tick()

	var matched_rule_ids: Array[String] = []
	var injections: Array[Dictionary] = []
	var scopes: Array[Dictionary] = []

	for rule in _rules:
		var rule_id: String = rule["rule_id"]

		# Skip overridden rules.
		if _session_overrides.has(rule_id):
			continue

		# Skip rules that do not match this call.
		if not _matches(rule, tool_name, arguments, facts, caller_id, _scope_state.is_active):
			continue

		matched_rule_ids.append(rule_id)

		match _effective_effect(rule):
			"block":
				return {
					"allowed": false,
					"effect": "block",
					"blocked_by_rule": rule_id,
					"reason": rule["title"],
					"knowledge_ref": rule["knowledge_ref"],
					"allowed_next_actions": rule["alternatives"].duplicate(),
					"success": false,
					"error": "Blocked by policy: %s" % rule["title"],
				}

			"scope":
				var scope_name: String = rule["activate_scope"] if rule["activate_scope"] != null else rule_id
				scopes.append({"key": _make_scope_key(scope_name, caller_id),
					"max_actions": rule["scope_max_actions"], "ttl_ms": rule["scope_ttl_ms"]})
				_record_observation(rule, tool_name, facts, "scope")

			"inject":
				if not rule["knowledge_ref"].is_empty():
					injections.append({
						"rule_id": rule_id,
						"knowledge_ref": rule["knowledge_ref"],
						"title": rule["title"],
					})
				# Optionally activate scope to prevent re-injection
				if rule["activate_scope"] != null:
					var inject_scope: String = rule["activate_scope"]
					scopes.append({"key": _make_scope_key(inject_scope, caller_id),
						"max_actions": rule["scope_max_actions"], "ttl_ms": rule["scope_ttl_ms"]})
				_record_observation(rule, tool_name, facts, "inject")

			"observe":
				_record_observation(rule, tool_name, facts, rule["effect"])

	# Drain pending observations into this response.
	var pending := _observation_log.duplicate()
	_observation_log.clear()

	var result := {
		"allowed": true,
		"effect": "clear",
		"matched_rules": matched_rule_ids,
		"observations": pending,
	}
	if not injections.is_empty():
		result["injections"] = injections
		result["effect"] = "inject"
	if not scopes.is_empty():
		result["scopes"] = scopes
	return result


## Activates the scopes an allowed call's evaluation staged (its "scopes"):
## called once the call has succeeded.
func commit_scopes(result: Dictionary) -> void:
	for scope in result.get("scopes", []):
		_scope_state.activate(scope.key, scope.max_actions, scope.ttl_ms)


## Return the number of currently compiled rules.
func rule_count() -> int:
	return _rules.size()


## Bypass a rule for the lifetime of this session.
func add_session_override(rule_id: String) -> void:
	_session_overrides[rule_id] = true


## Remove a previously added session override.
func remove_session_override(rule_id: String) -> void:
	_session_overrides.erase(rule_id)


## Return a copy of currently active session override rule IDs.
func get_session_overrides() -> Array[String]:
	var out: Array[String] = []
	for key in _session_overrides.keys():
		out.append(key as String)
	return out


## Return and clear the pending observation log.
## The telemetry layer calls this to drain buffered observations.
func get_observation_log() -> Array[Dictionary]:
	var copy := _observation_log.duplicate()
	_observation_log.clear()
	return copy


# ── Private: Rule compilation ──────────────────────────────────────────────────

## The rules compiled from policy `items`, highest priority first; items
## that do not compile are skipped.
func _compile_all(items: Array) -> Array[Dictionary]:
	var compiled: Array[Dictionary] = []
	for item in items:
		if not item is Dictionary:
			continue
		var rule: Dictionary = _compile_rule(item)
		if not rule.is_empty():
			compiled.append(rule)
	# Sort by priority descending (higher priority = evaluated first).
	compiled.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return a["priority"] > b["priority"]
	)
	return compiled


## Parse one Docket item into a compiled rule Dictionary.
## Returns an empty Dictionary on failure (rule is skipped).
func _compile_rule(item: Dictionary) -> Dictionary:
	var rule_id: String = str(item.get("id", ""))
	var title: String = str(item.get("title", ""))
	var status: String = str(item.get("status", ""))
	var description: String = str(item.get("description", ""))

	# Extract fenced JSON block.
	var json_text: String = _extract_fenced_json(description)
	if json_text.is_empty():
		push_warning("PolicyEngine: item '%s' ('%s') has no ---policy-rule--- block; skipping." % [rule_id, title])
		return {}

	var parsed = JSON.parse_string(json_text)
	if parsed == null or not parsed is Dictionary:
		push_warning("PolicyEngine: item '%s' ('%s') has invalid JSON in rule block; skipping." % [rule_id, title])
		return {}

	var data: Dictionary = parsed

	# Validate required fields.
	# "tool_pattern" OR "triggers" must be present; "effect" and "priority" are always required.
	for required_key in ["effect", "priority"]:
		if not data.has(required_key):
			push_warning(
				"PolicyEngine: item '%s' ('%s') missing required field '%s'; skipping."
				% [rule_id, title, required_key]
			)
			return {}
	if not data.has("tool_pattern") and not data.has("triggers"):
		push_warning(
			"PolicyEngine: item '%s' ('%s') missing required field 'tool_pattern' (or 'triggers'); skipping."
			% [rule_id, title]
		)
		return {}

	# Build a normalized triggers list. Each entry has "tool_pattern" and "arg_predicates".
	# If a "triggers" array is provided use it directly; otherwise wrap the legacy fields.
	var raw_triggers: Array = []
	if data.has("triggers") and data["triggers"] is Array:
		raw_triggers = data["triggers"]
	else:
		# Legacy single-trigger format — wrap into a one-element array.
		raw_triggers = [{
			"tool_pattern": data.get("tool_pattern", ""),
			"arg_predicates": data.get("arg_predicates", {}),
		}]

	# Compile each trigger into its own tool_regex + arg_regexes.
	var compiled_triggers: Array = []
	for trigger_data in raw_triggers:
		if not trigger_data is Dictionary:
			push_warning(
				"PolicyEngine: item '%s' ('%s') has a non-dict trigger entry; skipping rule."
				% [rule_id, title]
			)
			return {}

		var tool_pattern: String = str(trigger_data.get("tool_pattern", ""))
		var tool_regex: RegEx = null
		if not tool_pattern.is_empty():
			var re := RegEx.new()
			var err := re.compile(tool_pattern)
			if err != OK:
				push_warning(
					"PolicyEngine: item '%s' ('%s') has invalid tool_pattern regex '%s'; skipping."
					% [rule_id, title, tool_pattern]
				)
				return {}
			tool_regex = re

		var raw_arg_predicates = trigger_data.get("arg_predicates", {})
		var arg_predicates: Dictionary = {}
		var arg_regexes: Dictionary = {}
		if raw_arg_predicates is Dictionary:
			for arg_name in raw_arg_predicates.keys():
				var pattern: String = str(raw_arg_predicates[arg_name])
				arg_predicates[arg_name] = pattern
				var re := RegEx.new()
				var err := re.compile(pattern)
				if err != OK:
					push_warning(
						"PolicyEngine: item '%s' ('%s') has invalid arg_predicate regex for '%s'; skipping."
						% [rule_id, title, arg_name]
					)
					return {}
				arg_regexes[arg_name] = re

		compiled_triggers.append({
			"tool_pattern": tool_pattern,
			"tool_regex": tool_regex,
			"arg_predicates": arg_predicates,
			"arg_regexes": arg_regexes,
		})

	var context_preds = data.get("context_predicates", {})
	if not context_preds is Dictionary:
		context_preds = {}

	# Fact predicates: match against normalized action facts (domains, verbs, flags).
	# Each is an Array[String] of values that must ALL be present in the normalized facts.
	var domain_predicates: Array = _coerce_array(data.get("domain_predicates", []))
	var verb_predicates: Array = _coerce_array(data.get("verb_predicates", []))
	var flag_predicates: Array = _coerce_array(data.get("flag_predicates", []))

	return {
		"rule_id": rule_id,
		"title": title,
		"status": status,
		"effect": str(data.get("effect", "observe")),
		"triggers": compiled_triggers,
		"context_predicates": context_preds,
		"domain_predicates": domain_predicates,
		"verb_predicates": verb_predicates,
		"flag_predicates": flag_predicates,
		"activate_scope": data.get("activate_scope", null),
		"scope_max_actions": int(data.get("scope_max_actions", 10)),
		"scope_ttl_ms": int(data.get("scope_ttl_ms", 2147483647)),
		"priority": int(data.get("priority", 0)),
		"provenance": str(data.get("provenance", "user")),
		"knowledge_ref": str(data.get("knowledge_ref", "")),
		"alternatives": _coerce_array(data.get("alternatives", [])),
		"cooldown": data.get("cooldown", null),
	}


## Extract the text between ---policy-rule--- and ---end-rule--- markers.
## Returns an empty string if the markers are not found.
func _extract_fenced_json(description: String) -> String:
	var start_marker := "---policy-rule---"
	var end_marker := "---end-rule---"

	var start_idx := description.find(start_marker)
	if start_idx == -1:
		return ""

	var content_start := start_idx + start_marker.length()
	var end_idx := description.find(end_marker, content_start)
	if end_idx == -1:
		return ""

	return description.substr(content_start, end_idx - content_start).strip_edges()


# ── Private: Matching ──────────────────────────────────────────────────────────

## Return true if the rule matches the given tool call.
## Trigger matching uses OR semantics (any trigger fires the rule).
## Domain/verb/flag/context predicates are shared and use AND semantics.
func _matches(rule: Dictionary, tool_name: String, arguments: Dictionary,
		facts: Dictionary, caller_id: String, scope_is_active: Callable) -> bool:
	# At least one trigger must match (OR semantics across triggers).
	var triggers: Array = rule.get("triggers", [])
	var any_trigger_matched := false
	for trigger in triggers:
		if _trigger_matches(trigger, tool_name, arguments):
			any_trigger_matched = true
			break
	if not any_trigger_matched:
		return false

	# Fact predicates: check normalized domains, verbs, and flags.
	# Each predicate value must be present in the corresponding facts array (AND semantics).
	var fact_domains: Array = facts.get("domains", [])
	for required_domain in rule["domain_predicates"]:
		if str(required_domain) not in fact_domains:
			return false

	var fact_verbs: Array = facts.get("verbs", [])
	for required_verb in rule["verb_predicates"]:
		if str(required_verb) not in fact_verbs:
			return false

	var fact_flags: Array = facts.get("flags", [])
	for required_flag in rule["flag_predicates"]:
		if str(required_flag) not in fact_flags:
			return false

	# Context predicates.
	var context_preds: Dictionary = rule["context_predicates"]
	for pred_key in context_preds.keys():
		if pred_key == "scope_active":
			var scope_name: String = str(context_preds[pred_key])
			var scoped_key: String = _make_scope_key(scope_name, caller_id)
			if not scope_is_active.call(scoped_key):
				return false
		elif pred_key == "scope_not_active":
			var scope_name: String = str(context_preds[pred_key])
			var scoped_key: String = _make_scope_key(scope_name, caller_id)
			if scope_is_active.call(scoped_key):
				return false

	return true


## Proposed items are observation-only regardless of their effect field.
func _effective_effect(rule: Dictionary) -> String:
	return "observe" if rule["status"] == "proposed" else str(rule["effect"])


## Return true if a single compiled trigger matches the given tool call.
## tool_pattern: empty string = match everything.
## arg_predicates: each arg value (as string) must match its regex (AND semantics).
func _trigger_matches(trigger: Dictionary, tool_name: String, arguments: Dictionary) -> bool:
	var tool_pattern: String = trigger.get("tool_pattern", "")
	if not tool_pattern.is_empty():
		var tool_regex: RegEx = trigger.get("tool_regex", null)
		if tool_regex == null:
			return false
		if not tool_regex.search(tool_name):
			return false

	var arg_regexes: Dictionary = trigger.get("arg_regexes", {})
	for arg_name in arg_regexes.keys():
		var re: RegEx = arg_regexes[arg_name]
		var arg_value: String = str(arguments.get(arg_name, ""))
		if not re.search(arg_value):
			return false

	return true


# ── Private: Observation recording ────────────────────────────────────────────

func _record_observation(
	rule: Dictionary,
	tool_name: String,
	facts: Dictionary,
	would_have_effect: String
) -> void:
	_observation_log.append({
		"rule_id": rule["rule_id"],
		"tool_name": tool_name,
		"facts": facts.duplicate(true),
		"timestamp": Time.get_ticks_msec(),
		"would_have_effect": would_have_effect,
	})


# ── Private: Helpers ───────────────────────────────────────────────────────────

## Build a scope key that is unique per caller (chat).
## If caller_id is empty, falls back to a global scope for backwards compat.
func _make_scope_key(scope_name: String, caller_id: String) -> String:
	if caller_id.is_empty():
		return scope_name
	return scope_name + ":" + caller_id


func _get_docket_host() -> Variant:
	return _singleton_member("docket_host")


func _singleton_member(member: String) -> Variant:
	var root := Engine.get_main_loop()
	if root == null or not root is SceneTree:
		return null
	var singleton_node = (root as SceneTree).root.get_node_or_null("/root/SingletonObject")
	if singleton_node == null:
		return null
	return singleton_node.get(member)


## Coerce a value to a plain Array, returning an empty Array on failure.
func _coerce_array(value: Variant) -> Array:
	if value is Array:
		return value
	return []

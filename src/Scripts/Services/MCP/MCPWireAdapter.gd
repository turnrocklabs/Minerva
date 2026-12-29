class_name MCPWireAdapter
extends RefCounted
## Shared wire gate used before a transport exposes Godot-decoded JSON. The
## native helper rejects unsafe source numbers and supplies exact binary64 words
## for the adjacent-value rounding defect in Godot's decoder.

const ValidatorClient = preload("res://Scripts/Services/MCP/JSONSchemaValidatorClient.gd")
const MonotonicDeadline = preload("res://Scripts/Services/MCP/MCPMonotonicDeadline.gd")
const JsonSerialization = preload("res://Scripts/Services/MCP/MCPJsonSerialization.gd")
const LONG_TEXT_THRESHOLD := 65536
const MAX_SURROUNDING_SOURCE := 4096
const MAX_SHORTENABLE_BYTES := 8 * 1024 * 1024
const MAX_SHORTENING_DEPTH := 50

static var _non_printable_ascii := RegEx.create_from_string(r"[^ -~]")

static var _validator = null
static var _active_validations := 0
const MAX_ACTIVE_VALIDATIONS := 32

class Completion extends RefCounted:
	signal finished
	var done := false
	var result: Dictionary = {}
	func finish(value: Dictionary) -> void:
		if done:
			return
		done = true
		result = value
		finished.emit()


static func validate_for_application(wire_value, timeout_sec: float = 2.0) -> Dictionary:
	if wire_value == null:
		return {"ok": false, "error": {"code": "missing_wire_value",
			"message": "MCP response has no preserved wire representation"}}
	var validator = _shared_validator()
	if validator == null:
		return {"ok": false, "error": {"code": "validator_unavailable",
			"message": "MCP numeric compatibility validator is unavailable"}}
	if _active_validations >= MAX_ACTIVE_VALIDATIONS:
		return {"ok": false, "error": {"code": "queue_full",
			"message": "MCP raw-value validation queue is full"}}
	_active_validations += 1
	var completion := Completion.new()
	var deadline = MonotonicDeadline.new()
	var on_timeout := completion.finish.bind({"ok": false, "error": {
		"code": "deadline_exceeded", "message": "MCP numeric validation timed out"}})
	if timeout_sec > 0.0:
		deadline.expired.connect(on_timeout)
		if not deadline.start(timeout_sec):
			completion.finish({"ok": false, "error": {"code": "deadline_unavailable",
				"message": "MCP numeric validation deadline is unavailable"}})
	_complete_validation(validator, wire_value, completion)
	if not completion.done:
		await completion.finished
	deadline.cancel()
	if deadline.expired.is_connected(on_timeout):
		deadline.expired.disconnect(on_timeout)
	return completion.result


static func _complete_validation(validator, wire_value, completion: Completion) -> void:
	var source: String = wire_value.raw_utf8
	var shortened := _short_validation_pair(source, wire_value.parsed)
	var result: Dictionary = await validator.prepare_application_numbers(
		shortened.get("source", source), shortened.get("value", wire_value.parsed))
	_active_validations -= 1
	if completion.done:
		return
	if not result.get("ok", false):
		completion.finish(result)
		return
	var applied := _apply_numeric_corrections(wire_value.parsed,
		result.get("corrections"))
	if not applied.get("ok", false):
		completion.finish({"ok": false, "error": {
			"code": "invalid_numeric_correction",
			"message": "MCP numeric compatibility validator returned an invalid correction"}})
		return
	wire_value.parsed = applied.value
	completion.finish({"ok": true})


## The helper still decides numeric compatibility. Only a separately proved
## printable string value may be replaced, and only for the helper's request.
static func _short_validation_pair(source: String, value: Variant) -> Dictionary:
	if source.length() < LONG_TEXT_THRESHOLD or source.length() > MAX_SHORTENABLE_BYTES:
		return {}
	var found := {"field_count": 0, "remaining": MAX_SURROUNDING_SOURCE}
	if not _find_long_text(value, [], found, 0) or not found.has("text"):
		return {}
	var long_text: String = found["text"]
	if _non_printable_ascii.search(long_text) != null:
		return {}
	var spelling := JSON.stringify(long_text)
	var rest_length := source.length() - spelling.length()
	if rest_length < 0 or rest_length > MAX_SURROUNDING_SOURCE:
		return {}
	var offset := source.find(spelling)
	if offset < 0 or source.rfind(spelling) != offset:
		return {}
	var prefix := source.left(offset)
	var suffix := source.substr(offset + spelling.length())
	var left := prefix.strip_edges()
	var right := suffix.strip_edges()
	if not left.is_empty() and not left[-1] in [":", "[", ","]:
		return {}
	if not right.is_empty() and not right[0] in [",", "}", "]"]:
		return {}
	# The printable string's spelling occupies one byte per character.
	if prefix.to_utf8_buffer().size() + spelling.length() + suffix.to_utf8_buffer().size() > MAX_SHORTENABLE_BYTES:
		return {}
	var shortened_source := prefix + JSON.stringify("") + suffix
	# Every parsed object field needs a colon. Extra colons, including ones
	# in short strings, make the original source the conservative choice.
	if shortened_source.count(":") != found["field_count"]:
		return {}
	var path: Array = found["path"]
	var shortened_value: Variant = ""
	if not path.is_empty():
		if value is Dictionary:
			var object: Dictionary = value
			shortened_value = object.duplicate(true)
		else:
			var items: Array = value
			shortened_value = items.duplicate(true)
		var parent: Variant = shortened_value
		for index in path.size() - 1:
			parent = parent[path[index]]
		parent[path[-1]] = ""
	var parser := JSON.new()
	if parser.parse(shortened_source) != OK or parser.data != shortened_value:
		return {}
	var serialized := JsonSerialization.encode(shortened_value)
	if not serialized.ok:
		return {}
	var serialized_text: String = serialized.raw
	if serialized_text.to_utf8_buffer().size() + spelling.length() > MAX_SHORTENABLE_BYTES:
		return {}
	return {"source": shortened_source, "value": shortened_value}


static func _find_long_text(value: Variant, path: Array, found: Dictionary, depth: int) -> bool:
	# Stay below Godot's recursion limits for deep copy and equality.
	if depth > MAX_SHORTENING_DEPTH or found["remaining"] == 0:
		return false
	found["remaining"] -= 1
	if value is String:
		var candidate: String = value
		if candidate.length() >= LONG_TEXT_THRESHOLD:
			if found.has("text"):
				return false
			found["text"] = candidate
			found["path"] = path.duplicate()
		return true
	var keys: Variant
	if value is Dictionary:
		var object: Dictionary = value
		found["field_count"] += object.size()
		keys = object
	elif value is Array:
		var items: Array = value
		keys = items.size()
	else:
		return true
	for key: Variant in keys:
		path.push_back(key)
		var valid := _find_long_text(value[key], path, found, depth + 1)
		path.pop_back()
		if not valid:
			return false
	return true


static func _apply_numeric_corrections(value: Variant, correction: Variant) -> Dictionary:
	if correction == null:
		return {"ok": true, "value": value}
	if value is float or value is int:
		if not correction is Array or correction.size() != 2 \
				or not correction[0] is String or not correction[1] is String:
			return {"ok": false}
		var low_text: String = correction[0]
		var high_text: String = correction[1]
		if not low_text.is_valid_int() or not high_text.is_valid_int():
			return {"ok": false}
		var low := low_text.to_int()
		var high := high_text.to_int()
		if low < 0 or low > 0xffffffff or high < 0 or high > 0xffffffff:
			return {"ok": false}
		var bytes := PackedByteArray()
		bytes.resize(8)
		bytes.encode_u32(0, low)
		bytes.encode_u32(4, high)
		var decoded := bytes.decode_double(0)
		return {"ok": is_finite(decoded), "value": decoded}
	if value is Array:
		if not correction is Array or correction.size() != value.size():
			return {"ok": false}
		for index in value.size():
			var child := _apply_numeric_corrections(value[index], correction[index])
			if not child.get("ok", false):
				return child
			value[index] = child.value
		return {"ok": true, "value": value}
	if value is Dictionary:
		if not correction is Dictionary:
			return {"ok": false}
		for key: Variant in correction:
			if not key is String or not value.has(key):
				return {"ok": false}
			var child := _apply_numeric_corrections(value[key], correction[key])
			if not child.get("ok", false):
				return child
			value[key] = child.value
		return {"ok": true, "value": value}
	return {"ok": false}


static func _shared_validator():
	if _validator != null and is_instance_valid(_validator):
		return _validator
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null or tree.root == null:
		return null
	_validator = ValidatorClient.new()
	_validator.name = "MCPWireNumericValidator"
	tree.root.add_child(_validator)
	return _validator


static func validator_client():
	return _shared_validator()

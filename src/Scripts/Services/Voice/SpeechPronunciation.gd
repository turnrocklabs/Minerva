class_name SpeechPronunciation
extends RefCounted
## The whole-word name rules from Chalkatoon's MsWaterSayAs, applied only to speech requests.

static var _word: RegEx = RegEx.create_from_string(r"(*UCP)\w+(?:[-'’]\w+)*")
var problem: String = ""
var _respellings: Dictionary[String, String] = {}
var _pattern: RegEx


static func from_account(first: String, first_hint: String, last: String, last_hint: String) -> SpeechPronunciation:
	var policy := SpeechPronunciation.new()
	policy._add(first, first_hint, "First Name")
	if policy.problem.is_empty():
		policy._add(last, last_hint, "Last Name")
	return policy


func _add(written: String, hint: String, field: String) -> void:
	hint = hint.strip_edges()
	if hint.is_empty():
		return
	written = written.strip_edges()
	if not valid_name_pair(written, hint):
		problem = "%s and its pronunciation need the same number of whole words." % field
		return
	var key := written.to_lower()
	if _respellings.has(key) and _respellings[key] != hint:
		problem = "Identical names need the same pronunciation."
		return
	_respellings[key] = hint


static func valid_name_pair(word: String, respelling: String) -> bool:
	var parts := word.split(" ")
	var sounds := respelling.split(" ")
	if parts.size() != sounds.size() or word.length() > 80 or respelling.length() > 80:
		return false
	for index: int in parts.size():
		var written := _word.search(parts[index])
		var spoken_word := _word.search(sounds[index])
		if written == null or written.get_string() != parts[index] or spoken_word == null or spoken_word.get_string() != sounds[index]:
			return false
	return true


func spoken(text: String) -> String:
	if _respellings.is_empty() or not problem.is_empty():
		return text
	if _pattern == null:
		var keys: Array[String] = []
		keys.assign(_respellings.keys())
		keys.sort_custom(func(a: String, b: String) -> bool: return a.length() > b.length())
		_pattern = RegEx.create_from_string(r"(*UCP)(?i)(?<!\w)(?<!\w[-'’])(?:" + "|".join(keys) + r")(?!\w|[-'’]\w)")
	var parts: PackedStringArray = []
	var start := 0
	for found: RegExMatch in _pattern.search_all(text):
		parts.append(text.substr(start, found.get_start() - start))
		var replacement: String = _respellings.get(found.get_string().to_lower(), found.get_string())
		parts.append(replacement)
		start = found.get_end()
	parts.append(text.substr(start))
	return "".join(parts)

class_name VoiceSelection
extends RefCounted
## Stable voice names take precedence over ephemeral server IDs; no first-row fallback.

static func resolve(voices: Array, name: String, id: String, backend: String) -> Dictionary:
	var matches: Array[Dictionary] = []
	for value: Variant in voices:
		if not value is Dictionary:
			continue
		if (not name.is_empty() and value.get("name") == name) or (name.is_empty() and not id.is_empty() and value.get("id") == id):
			matches.append(value)
	if matches.size() != 1:
		var reason := "voice_ambiguous" if matches.size() > 1 else "voice_unavailable"
		return {"success": false, "error_code": reason, "error_message": "Saved voice is ambiguous." if matches.size() > 1 else "Saved voice is unavailable in this inventory."}
	var selected: Dictionary = matches[0]
	if selected.has("available_backends"):
		if not selected.available_backends is Array:
			return {"success": false, "error_code": "invalid_voice_metadata", "error_message": "Voice backend metadata is malformed."}
		if not backend.is_empty() and backend not in selected.available_backends:
			return {"success": false, "error_code": "voice_backend_unavailable", "error_message": "Selected voice does not advertise backend '%s'." % backend}
	return {"success": true, "voice": selected, "metadata_mode": "advertised" if selected.has("available_backends") else "legacy"}

## An explicit choice can change the backend. Saved and explicit synthesis requests still use resolve().
static func resolve_choice(voices: Array, name: String, id: String, backend: String) -> Dictionary:
	var selection := resolve(voices, name, id, "")
	if not selection.success:
		return selection
	var voice: Dictionary = selection.voice
	var advertised: Array = voice.get("available_backends", [])
	var chosen_backend := backend
	if voice.has("available_backends") and backend not in advertised:
		var preferred: Variant = voice.get("default_backend")
		if preferred not in advertised and advertised.size() == 1:
			preferred = advertised[0]
		if preferred is String and preferred != "" and preferred in advertised:
			chosen_backend = preferred
		elif not backend.is_empty():
			return {"success": false, "error_code": "voice_backend_unavailable", "error_message": "This voice has no usable default backend. Select one of its advertised backends first."}
	selection["backend"] = chosen_backend
	return selection

static func populate_backends(selector: OptionButton, voices: Array, saved: String) -> void:
	var discovered: Dictionary[String, bool] = {}
	for voice: Dictionary in voices:
		for backend: Variant in _listed_backends(voice):
			if backend is String and backend != "":
				discovered[backend] = true
	var backends := PackedStringArray(discovered.keys())
	backends.sort()
	selector.clear()
	selector.add_item("All")
	selector.set_item_metadata(0, "")
	var known := {"": 0}
	for backend: String in backends:
		var index := selector.item_count
		selector.add_item(backend)
		selector.set_item_metadata(index, backend)
		known[backend] = index
	show_saved_option(selector, saved, known)

static func _listed_backends(voice: Dictionary) -> Array:
	if voice.has("available_backends"):
		var advertised: Variant = voice["available_backends"]
		return advertised if advertised is Array else []
	var family: Variant = voice.get("backend_family")
	return [family] if family is String and family != "" else []

static func describe(voice: Dictionary) -> String:
	var details: Array[String] = []
	for key in ["backend_family", "voice_type", "latency_class", "quality_class", "available_backends", "capabilities"]:
		if voice.has(key):
			details.append("%s: %s" % [key, str(voice[key])])
	return "\n".join(details) if not details.is_empty() else "Legacy voice metadata; the configured backend is retained."

static func populate(selector: OptionButton, voices: Array, config: VoiceConfig) -> Dictionary:
	selector.clear()
	var selection := resolve(voices, config.voice_name, config.voice_id, config.tts_backend)
	var selected := -1
	for voice: Dictionary in voices:
		if not _offers_backend(voice, config.tts_backend):
			continue
		var label: String = voice.get("name", voice.get("id", "unknown"))
		if not str(voice.get("backend_family", "")).is_empty():
			label += " (%s)" % str(voice.backend_family)
		selector.add_item(label)
		var index := selector.item_count - 1
		selector.set_item_metadata(index, voice)
		selector.set_item_tooltip(index, describe(voice))
		var usable := resolve_choice(voices, str(voice.get("name", "")), str(voice.get("id", "")), config.tts_backend)
		if not usable.success:
			selector.set_item_disabled(index, true)
			selector.set_item_tooltip(index, usable.error_message)
		if selection.success and selection.voice == voice:
			selected = index
	selector.disabled = selector.item_count == 0
	if selected < 0:
		if selection.success:
			selection = {"success": false, "error_code": "voice_backend_unavailable", "error_message": "The saved voice is not listed for this backend."}
		var saved := config.voice_name if not config.voice_name.is_empty() else config.voice_id
		selector.add_item("Unavailable: %s" % saved if not saved.is_empty() else "Select a voice")
		selected = selector.item_count - 1
		selector.set_item_disabled(selected, true)
		selector.set_item_tooltip(selected, selection.error_message)
	selector.select(selected)
	return selection

static func _offers_backend(voice: Dictionary, backend: String) -> bool:
	var listed := _listed_backends(voice)
	# Legacy identities without backend data still use the configured backend.
	return backend.is_empty() or backend in listed or (listed.is_empty() and not voice.has("available_backends"))

static func show_saved_option(selector: OptionButton, value: String, known: Dictionary) -> void:
	while selector.item_count > known.size():
		selector.remove_item(selector.item_count - 1)
	if known.has(value):
		selector.select(known[value])
	else:
		selector.add_item("%s (saved legacy choice)" % value)
		selector.set_item_disabled(selector.item_count - 1, true)
		selector.select(selector.item_count - 1)

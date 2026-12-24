extends RefCounted
## Compatibility boundary for retired type 6; Sheets owns snapshot interpretation.

static func is_sheet(entry: Dictionary) -> bool:
	return entry.get("type") == Editor.Type.PLUGIN_SCENE and entry.get("plugin_id") == "sheets" and entry.get("panel_name") == "sheets_panel"

static func convert_entries(entries: Array) -> Array:
	var converted: Array = []
	for entry: Dictionary in entries:
		var value: Dictionary = entry.duplicate(true)
		if value.get("type") == Editor.LEGACY_SPREADSHEET_TYPE:
			value["type"] = Editor.Type.PLUGIN_SCENE
			value["plugin_id"] = "sheets"
			value["panel_name"] = "sheets_panel"
			value["plugin_state"] = {"version": 1, "payload": {"__panel_state": value.get("content")}}
			value.erase("content")
		converted.append(value)
	return converted

static func state(entry: Dictionary) -> Dictionary:
	var value: Variant = entry.get("plugin_state")
	return value if value is Dictionary else {}

static func payload(entry: Dictionary) -> Dictionary:
	var value: Variant = state(entry).get("payload")
	return value if value is Dictionary else {}

extends RefCounted
## Document authority for one host-bound HTML view. No target comes from IPC.

const VersionGuard := preload("res://Scripts/Services/Documents/DocVersionGuard.gd")

var buffer: DocumentBuffer
var _source: Control
var _history: Callable


func _init(source_editor: Control, document_buffer: DocumentBuffer, apply_history: Callable) -> void:
	_source = source_editor
	buffer = document_buffer
	_history = apply_history


func source() -> Control:
	return _source if is_instance_valid(_source) and _source.is_inside_tree() else null


func snapshot() -> Dictionary:
	return {
		"document_id": buffer.document_id,
		"path": "" if DocumentRegistry.is_unbacked_path(buffer.file_path) else buffer.file_path,
		"text": buffer.text,
		"version": buffer.version,
	}


func edit(payload: Dictionary, plugin_id: String) -> Dictionary:
	var text: Variant = payload.get("text")
	var version: Variant = payload.get("version")
	if not text is String or not (version is int or version is float):
		return PluginErrors.schema_validation_failed(plugin_id, "A page edit requires text and its base version.")
	var numeric_version: float = version
	if not is_finite(numeric_version) or numeric_version < 0.0 \
			or numeric_version > 9007199254740991.0 or floorf(numeric_version) != numeric_version:
		return PluginErrors.schema_validation_failed(plugin_id, "The base version must be a non-negative safe integer.")
	var conflict := VersionGuard.check({"if_match_version": int(numeric_version)}, buffer.version)
	if not conflict.is_empty():
		return PluginErrors.version_conflict(plugin_id, buffer.document_id, int(numeric_version), buffer.version)
	var new_text: String = text
	buffer.apply_edit(new_text)
	return PluginErrors.success({"version": buffer.version})


func history(payload: Dictionary, plugin_id: String) -> Dictionary:
	var redo: Variant = payload.get("redo")
	if not redo is bool:
		return PluginErrors.schema_validation_failed(plugin_id, "Page history requires a redo flag.")
	_history.call(redo)
	return PluginErrors.success({"version": buffer.version})

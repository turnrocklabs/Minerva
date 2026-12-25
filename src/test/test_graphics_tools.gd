extends Node
## Public MCP create and export in MainScene with Graphics installed.
## Launch graphics_tools_e2e.tscn with MINERVA_TEST_PROFILE_ROOT in an isolated profile.


func _ready() -> void:
	_run.call_deferred()


func _run() -> void:
	var tree := get_tree()
	await tree.process_frame
	var passed := await _create_and_export()
	print("Graphics tools create/export: %s" % ("PASS" if passed else "FAIL"))
	tree.quit(0 if passed else 1)


func _create_and_export() -> bool:
	var profile := OS.get_environment("MINERVA_TEST_PROFILE_ROOT").simplify_path().trim_suffix("/")
	if not _check(profile.is_absolute_path() and OS.get_user_data_dir().simplify_path().begins_with(profile + "/"),
			"use an isolated Minerva profile"):
		return false
	if not _check(SingletonObject.graphics_installed(), "install Graphics in the test profile"):
		return false

	var source := Image.create_empty(17, 11, false, Image.FORMAT_RGBA8)
	source.fill(Color(0.2, 0.5, 0.7, 0.8))
	source.fill_rect(Rect2i(4, 2, 7, 5), Color.ORANGE)
	var source_path := ProjectSettings.globalize_path("user://graphics-tool-input.png")
	var output_path := ProjectSettings.globalize_path("user://graphics-tool-output.png")
	if not _check(source.save_png(source_path) == OK, "write the PNG fixture"):
		return false

	var created := await _call_tool(1, "minerva_create_plugin_editor", {
		"plugin_id": "graphics", "editor_item_id": "new_graphics",
		"file_path": source_path, "tab_title": "Graphics tool fixture",
	})
	if created.is_empty():
		return false
	var view_id: String = created.get("view_id", "")
	if not _check(not view_id.is_empty(), "create the Graphics tab with a view ID"):
		return false
	var exported := await _call_tool(2, "minerva_graphics_export_png", {
		"view_id": view_id, "file_path": output_path,
	})
	if exported.is_empty():
		return false

	var output := Image.new()
	if not _check(output.load(output_path) == OK, "read the exported PNG"):
		return false
	output.convert(Image.FORMAT_RGBA8)
	return _check(output.get_size() == source.get_size() and output.get_data() == source.get_data(),
		"export the source dimensions and pixels")


func _call_tool(id: int, tool: String, arguments: Dictionary) -> Dictionary:
	var request := HTTPRequest.new()
	request.timeout = 30
	add_child(request)
	var body := JSON.stringify({
		"jsonrpc": "2.0", "id": id, "method": "tools/call",
		"params": {"name": tool, "arguments": arguments},
	})
	var status := request.request("http://127.0.0.1:%d/mcp" % SingletonObject.mcp_http_server_port,
		PackedStringArray(["Content-Type: application/json", "Accept: application/json, text/event-stream"]),
		HTTPClient.METHOD_POST, body)
	if not _check(status == OK, "%s HTTP request starts (%s)" % [tool, error_string(status)]):
		request.queue_free()
		return {}
	var response: Array = await request.request_completed
	request.queue_free()
	if not _check(response[0] == HTTPRequest.RESULT_SUCCESS and response[1] == 200,
			"%s HTTP result %s, status %s" % [tool, response[0], response[1]]):
		return {}
	var bytes: PackedByteArray = response[3]
	var raw := bytes.get_string_from_utf8()
	for line: String in raw.split("\n", false):
		if line.begins_with("data: "):
			raw = line.trim_prefix("data: ")
			break
	var envelope: Variant = JSON.parse_string(raw)
	if not _check(envelope is Dictionary and envelope.has("result"), "%s JSON-RPC reply: %s" % [tool, raw]):
		return {}
	var result: Dictionary = envelope["result"]
	var content: Array = result.get("content", [])
	if not _check(not content.is_empty(), "%s returns a tool payload" % tool):
		return {}
	var payload: Variant = JSON.parse_string(content[0].get("text", ""))
	if not _check(not result.get("isError", false) and payload is Dictionary and payload.get("success") == true,
			"%s tool reply: %s" % [tool, content[0].get("text", "")]):
		return {}
	return payload


func _check(condition: bool, description: String) -> bool:
	if not condition:
		printerr("FAIL: " + description)
	return condition

class_name MCPEditorTools
extends MCPToolModule
## MCP tools for editor creation, navigation, and review.

func get_tool_names() -> Array[String]:
	return [
		"minerva_create_text_editor",
		"minerva_editor_review_diff",
		"minerva_editor_exit_review_diff",
		"minerva_editor_next_change",
		"minerva_editor_prev_change",
		"minerva_editor_review_journal",
		"minerva_editor_review_content",
		"minerva_close_editor",
		"minerva_list_editors",
		"minerva_rename_editor",
	]


func register_tools() -> void:
	server._register_tool("minerva_create_text_editor",
		"Create a new text/code editor tab, optionally bound to file_path. Read and write with minerva_doc_read / minerva_doc_write using editor_name (scratchpad) or path (file-backed). Save with minerva_doc_save; pass path for save-as.",
		{
			"type": "object",
			"properties": {
				"name": {
					"type": "string",
					"description": "Name for the editor tab"
				},
				"content": {
					"type": "string",
					"description": "Optional initial content"
				},
				"file_path": {
					"type": "string",
					"description": "Optional file path to associate with the editor"
				}
			},
			"required": ["name"]
		}
	, "editor")

	server._register_tool("minerva_close_editor",
		"Close an editor tab. Requires editor_name from minerva_list_editors.",
		{
			"type": "object",
			"properties": {
				"editor_name": {
					"type": "string",
					"description": "The name/title of the editor tab to close"
				},
				"force": {
					"type": "boolean",
					"description": "If true, close without prompting for unsaved changes"
				}
			},
			"required": ["editor_name"]
		}
	, "editor")

	server._register_tool("minerva_list_editors",
		"List all open editor tabs with live document/view identity and supported document operations. Structured plugin documents advertise write_guidance; follow it.",
		{
			"type": "object",
			"properties": {},
			"required": []
		}
	, "editor")

	server._register_tool("minerva_rename_editor",
		"Rename an editor tab (text, graphics, or spreadsheet).",
		{
			"type": "object",
			"properties": {
				"editor_name": {
					"type": "string",
					"description": "Current name/title of the editor tab"
				},
				"new_name": {
					"type": "string",
					"description": "New name for the editor tab"
				}
			},
			"required": ["editor_name", "new_name"]
		}
	, "editor")

	server._register_tool("minerva_editor_review_diff",
		"Show a READ-ONLY review diff (colored additions/deletions, non-editable buffer) in an open text editor tab — the codetools panel double-click handoff (DCR 019e9f602391 P5). Open the file first with minerva_open_file, then call this with the file's unified diff. Leave with minerva_editor_exit_review_diff.",
		{
			"type": "object",
			"properties": {
				"editor_name": {"type": "string", "description": "Editor tab name (from minerva_open_file / minerva_list_editors)."},
				"diff": {"type": "string", "description": "Unified diff to render as a read-only review preview."},
			},
			"required": ["editor_name", "diff"]
		}
	, "editor")

	server._register_tool("minerva_editor_exit_review_diff",
		"Leave review-diff mode in a text editor: drop the colored preview and restore the editable buffer (DCR 019e9f602391 P5).",
		{
			"type": "object",
			"properties": {
				"editor_name": {"type": "string", "description": "Editor tab name."},
			},
			"required": ["editor_name"]
		}
	, "editor")

	server._register_tool("minerva_editor_next_change",
		"Jump to the NEXT change hunk in a review-diff editor (wraps); scrolls + parks the caret at the hunk. Returns {hunk, total}. (DCR 019e9f602391 P5.)",
		{
			"type": "object",
			"properties": {"editor_name": {"type": "string", "description": "Editor tab name in review mode."}},
			"required": ["editor_name"]
		}
	, "editor")

	server._register_tool("minerva_editor_prev_change",
		"Jump to the PREVIOUS change hunk in a review-diff editor (wraps). Returns {hunk, total}. (DCR 019e9f602391 P5.)",
		{
			"type": "object",
			"properties": {"editor_name": {"type": "string", "description": "Editor tab name in review mode."}},
			"required": ["editor_name"]
		}
	, "editor")

	server._register_tool("minerva_editor_review_journal",
		"Open a Beyond Compare-style side-by-side review of a file's CHANGE-JOURNAL diff (baseline vs current) in a new editor tab. Left=before, right=after, aligned + tinted, synced scroll. The file must have changes in the current changeset (see minerva_journal_changes). Returns {editor_name, rows, changed}. (work item 019ea06a1413.)",
		{
			"type": "object",
			"properties": {"path": {"type": "string", "description": "Absolute file path of a changed file."}},
			"required": ["path"]
		}
	, "editor")

	server._register_tool("minerva_editor_review_content",
		"Open a Beyond Compare-style side-by-side review of arbitrary before/after content in a new editor tab (left=before, right=after, aligned + tinted + word-focus, synced scroll, hunk nav). The codetools code-graph panel calls this on a changeset file double-click, passing the file's get_diff before_content/after_content — wiring changeset → native diff. Returns {editor_name, rows, changed}. (work item 019ea06a1413.)",
		{
			"type": "object",
			"properties": {
				"path": {"type": "string", "description": "File path (used for the tab title)."},
				"before": {"type": "string", "description": "Before/baseline content."},
				"after": {"type": "string", "description": "After/current content."},
			},
			"required": ["path", "before", "after"]
		}
	, "editor")


func handle_with_context(tool_name: String, arguments: Dictionary, context: MCPExecutionContext) -> Dictionary:
	if tool_name == "minerva_create_text_editor":
		return await _create_text_editor(arguments, context)
	return await handle(tool_name, arguments)

func handle(tool_name: String, arguments: Dictionary) -> Dictionary:
	match tool_name:
		"minerva_create_text_editor":
			return await _create_text_editor(arguments)
		"minerva_editor_review_diff":
			return _review_diff(arguments)
		"minerva_editor_exit_review_diff":
			return _exit_review_diff(arguments)
		"minerva_editor_next_change":
			return _hunk_nav(arguments, 1)
		"minerva_editor_prev_change":
			return _hunk_nav(arguments, -1)
		"minerva_editor_review_journal":
			return _review_journal(arguments)
		"minerva_editor_review_content":
			return _review_content(arguments)
		"minerva_close_editor":
			return _close_editor(arguments)
		"minerva_list_editors":
			return _list_editors(arguments)
		"minerva_rename_editor":
			return _rename_editor(arguments)
	return MCPToolUtils.error("Tool '%s' not implemented in MCPEditorTools" % tool_name)


#region Handler Functions

func _create_text_editor(args: Dictionary, context: MCPExecutionContext = null) -> Dictionary:
	var name_: String = args.get("name", "Untitled")
	var requested_name: String = args.get("name", "")
	var content: String = args.get("content", "")
	var file_path: String = args.get("file_path", "")

	var editor_pane = SingletonObject.editor_pane
	if not editor_pane:
		return MCPToolUtils.error("Editor pane not available")

	var opened: Dictionary = await MCPToolUtils.open_claimed_file(file_path,
		SingletonObject.plugin_editor_registry, SingletonObject.open_file_when_ready, context, content, requested_name)
	if not opened.is_empty():
		return opened


	# Before creating, check if resource with same name exists
	# If it does, return it with already_existed: true
	if not name_.is_empty():
		var existing_editor = MCPToolUtils.find_editor_by_name(name_)
		if existing_editor:
			return {"success": true, "already_existed": true, "editor_name": existing_editor.tab_title}

	# Check if file exists when file_path is provided
	if not file_path.is_empty() and not FileAccess.file_exists(file_path):
		return MCPToolUtils.error("File not found: %s" % file_path)


	# Create the editor
	var EditorGDScript = load("res://Scripts/UI/Controls/Editor.gd")
	var file_arg: Variant = null
	if not file_path.is_empty():
		file_arg = file_path
	var editor = editor_pane.add(EditorGDScript.Type.TEXT, file_arg, name_, null)

	# Set content if provided
	if not content.is_empty() and editor.code_edit:
		editor.code_edit.text = content

	return {
		"success": true,
		"editor_name": editor.tab_title
	}


func _review_diff(args: Dictionary) -> Dictionary:
	var editor_name: String = args.get("editor_name", "")
	var diff: String = args.get("diff", "")
	if editor_name.is_empty():
		return MCPToolUtils.error("editor_name is required")
	if diff.is_empty():
		return MCPToolUtils.error("diff is required")
	var editor = MCPToolUtils.find_editor_by_name(editor_name)
	if not editor:
		return MCPToolUtils.error("Editor not found: %s" % editor_name)
	var EditorGDScript = load("res://Scripts/UI/Controls/Editor.gd")
	if editor.type != EditorGDScript.Type.TEXT:
		return MCPToolUtils.error("Not a text editor")
	if not editor.code_edit or not editor.code_edit.has_method("preview_review_diff"):
		return MCPToolUtils.error("Editor has no review-diff capable code_edit")
	editor.code_edit.preview_review_diff(diff)
	return {"success": true, "editor_name": editor_name, "review": true}


func _exit_review_diff(args: Dictionary) -> Dictionary:
	var editor_name: String = args.get("editor_name", "")
	if editor_name.is_empty():
		return MCPToolUtils.error("editor_name is required")
	var editor = MCPToolUtils.find_editor_by_name(editor_name)
	if not editor:
		return MCPToolUtils.error("Editor not found: %s" % editor_name)
	if editor.code_edit and editor.code_edit.has_method("exit_review_diff"):
		editor.code_edit.exit_review_diff()
	return {"success": true, "editor_name": editor_name, "review": false}


func _hunk_nav(args: Dictionary, dir: int) -> Dictionary:
	var editor_name: String = args.get("editor_name", "")
	if editor_name.is_empty():
		return MCPToolUtils.error("editor_name is required")
	var editor = MCPToolUtils.find_editor_by_name(editor_name)
	if not editor:
		return MCPToolUtils.error("Editor not found: %s" % editor_name)
	if not editor.code_edit or not editor.code_edit.has_method("next_change"):
		return MCPToolUtils.error("Editor has no review-diff capable code_edit")
	var hunk: int = editor.code_edit.next_change() if dir > 0 else editor.code_edit.prev_change()
	return {"success": true, "editor_name": editor_name, "hunk": hunk, "total": editor.code_edit.review_change_count()}


func _review_journal(args: Dictionary) -> Dictionary:
	var path: String = str(args.get("path", "")).strip_edges()
	if path.is_empty():
		return MCPToolUtils.error("path is required")
	if SingletonObject == null or SingletonObject.change_journal == null:
		return MCPToolUtils.error("change journal unavailable")
	var rows: Array = SingletonObject.change_journal.aligned_rows_for(path)
	if not _rows_changed(rows):
		return MCPToolUtils.error("no journaled changes for %s (run minerva_journal_changes to see changed files)" % path)
	return _open_review_widget(path, rows, SingletonObject.change_journal.current_text(path))


func _review_content(args: Dictionary) -> Dictionary:
	# Generic native side-by-side review from arbitrary before/after content — the
	# codetools panel feeds this its get_diff before_content/after_content per file,
	# wiring the changeset → native-diff loop (work item 019ea06a1413, task #11).
	var path: String = str(args.get("path", "")).strip_edges()
	if path.is_empty():
		return MCPToolUtils.error("path is required")
	if not args.has("before") or not args.has("after"):
		return MCPToolUtils.error("before and after are required")
	var rows: Array = TextLineDiff.aligned_rows(str(args["before"]), str(args["after"]))
	if not _rows_changed(rows):
		return MCPToolUtils.error("before and after are identical for %s" % path)
	return _open_review_widget(path, rows, str(args["after"]))


func _rows_changed(rows: Array) -> bool:
	for r in rows:
		if str((r as Dictionary).get("op", "equal")) != "equal":
			return true
	return false


func _open_review_widget(path: String, rows: Array, after_text: String) -> Dictionary:
	if SingletonObject == null or SingletonObject.editor_pane == null:
		return MCPToolUtils.error("editor pane unavailable")
	var widget := SideBySideDiff.new()
	var title := "Review: " + path.get_file()
	SingletonObject.editor_pane.Tabs.add_child(widget)
	var idx: int = SingletonObject.editor_pane.Tabs.get_tab_idx_from_control(widget)
	SingletonObject.editor_pane.Tabs.set_tab_title(idx, title)
	SingletonObject.editor_pane.Tabs.current_tab = idx
	widget.set_review_context(path, after_text)   # enables review comments → C<n>
	widget.render_rows(rows)
	return {"success": true, "editor_name": title, "rows": rows.size(), "changed": true}


func _close_editor(args: Dictionary) -> Dictionary:
	var editor_name: String = args.get("editor_name", "")
	var force: bool = args.get("force", false)

	if editor_name.is_empty():
		return MCPToolUtils.error("editor_name is required")

	var editor_pane = SingletonObject.editor_pane
	if not editor_pane:
		return MCPToolUtils.error("Editor pane not available")

	var editor = MCPToolUtils.find_editor_by_name(editor_name)
	if not editor:
		return MCPToolUtils.error("Editor not found: %s" % editor_name)

	var tab_idx = editor_pane.Tabs.get_tab_idx_from_control(editor)
	if tab_idx == -1:
		return MCPToolUtils.error("Editor not in tab container")

	# Check for unsaved content
	if not force and not editor.is_content_saved():
		return {
			"error": "Editor has unsaved content. Use force=true to close anyway.",
			"success": false,
			"has_unsaved_content": true
		}

	# Close the tab
	editor_pane.Tabs.remove_child(editor)

	return {"success": true, "message": "Editor closed"}


func _list_editors(_args: Dictionary) -> Dictionary:
	var editor_pane = SingletonObject.editor_pane
	if not editor_pane:
		return MCPToolUtils.error("Editor pane not available")

	var EditorGDScript = load("res://Scripts/UI/Controls/Editor.gd")
	var editors: Array[Dictionary] = []
	var open_editors: Array = editor_pane.get_open_editors()

	for i in range(editor_pane.Tabs.get_tab_count()):
		var editor = editor_pane.Tabs.get_tab_control(i)
		var tab_title = editor_pane.Tabs.get_tab_title(i)

		var editor_type: String = "unknown"
		if editor.has_method("get") and "type" in editor:
			match editor.type:
				EditorGDScript.Type.TEXT:
					editor_type = "text"
				EditorGDScript.Type.GRAPHICS:
					editor_type = "graphics"
				EditorGDScript.Type.IMAGE_VIEWER:
					editor_type = "image"
		var editor_info: Dictionary = {
			"name": tab_title,
			"type": editor_type,
			"index": i
		}

		editor_info.merge(DocumentIdentity.describe(editor, SingletonObject.plugin_scene_panel_broker))
		editor_info.merge(DocumentIdentity.operation_profile(editor,
			SingletonObject.plugin_scene_panel_broker, open_editors))

		# Add file path if available
		if "file" in editor and editor.file:
			editor_info["file_path"] = editor.file

		# Add saved status if available
		if editor.has_method("is_content_saved"):
			editor_info["saved"] = editor.is_content_saved()

		editors.append(editor_info)

	return {
		"success": true,
		"count": editors.size(),
		"editors": editors
	}


func _rename_editor(args: Dictionary) -> Dictionary:
	var editor_name: String = args.get("editor_name", "")
	var new_name: String = args.get("new_name", "")

	if editor_name.is_empty():
		return MCPToolUtils.error("editor_name is required")

	if new_name.is_empty():
		return MCPToolUtils.error("new_name is required")

	var editor_pane = SingletonObject.editor_pane
	if not editor_pane:
		return MCPToolUtils.error("Editor pane not available")

	# Find the editor by name
	for i in range(editor_pane.Tabs.get_tab_count()):
		var tab_title = editor_pane.Tabs.get_tab_title(i)
		if tab_title == editor_name:
			editor_pane.Tabs.set_tab_title(i, new_name)
			# Also update the editor's tab_title property
			var editor_control = editor_pane.Tabs.get_tab_control(i)
			if editor_control and editor_control is Editor:
				editor_control.tab_title = new_name
			return {
				"success": true,
				"old_name": editor_name,
				"new_name": new_name,
				"message": "Editor renamed from '%s' to '%s'" % [editor_name, new_name]
			}

	return MCPToolUtils.error("Editor not found: %s" % editor_name)


#endregion

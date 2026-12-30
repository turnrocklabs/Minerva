class_name CefWebViewEditor
extends PanelContainer
## CEF-backed web document editor used by plugin panels and HTML views.

signal content_changed
signal bridge_probe_completed(success: bool)

class PanelViewportContainer extends SubViewportContainer:
	var can_route_key: Callable

	func _propagate_input_event(event: InputEvent) -> bool:
		return not event is InputEventKey or can_route_key.call() == true


const PairedDocument := preload("res://Scripts/UI/Controls/WebViewEditor/PairedWebDocument.gd")
const DOCUMENT_SNAPSHOT := "minerva.document.snapshot"
const DOCUMENT_EDIT := "minerva.document.edit"
const DOCUMENT_HISTORY := "minerva.document.history"
const CLIPBOARD_SELECTION := "minerva.clipboard.selection"
const PANEL_TOOL_CATALOG := "minerva.panelTool.catalog"
const DICTATION_GESTURE_MSEC: int = 1000
const PANEL_TOOL_TIMEOUT_SECONDS := 5.0
const MAX_PANEL_TOOL_CALLS := 128

var html_source: String = ""
var _last_saved_html: String = ""
var editor_id: String = ""
var plugin_panel_name: String = ""
var plugin_id: String = ""

var _cef: Control = null
var _svc: SubViewportContainer = null
var _sv: SubViewport = null
var _fallback_label: Label = null
var _tmp_html_path: String = ""
var _document = null
var _document_generation := 0
var _document_plugin_id := ""
var _document_panel_name := ""
var _pending_ipc: Dictionary = {}
var _plugin_html_source := ""
var _panel_tool_definition: PluginDefinition
var _panel_tool_ready := false
var _panel_tool_catalog_revision := 0
var _registered_panel_tools := PackedStringArray()
var _pending_panel_tools: Dictionary[String, MCPExecutionContext.Completion] = {}
static var _input_trace_sequence: int = 0
static var _active_copy_panel: WeakRef
static var _last_host_focus: WeakRef
var _last_panel_focus: WeakRef
var _panel_broker: PluginWebviewBroker = null
var _paired_document: PairedDocument
var _paired_delivery_generation := -1
var _history_context: MCPExecutionContext = null
var _history_requests: Array[bool] = []
var _copy_request_id := ""
var _copy_request_expires := 0
var _copy_request_at := Vector2i.ZERO
var _copy_from_menu := false
var _copy_menu: PopupMenu
var _copy_menu_text := ""
var _dictation_owner: MCPExecutionContext
var _dictation_gesture_at: int = -DICTATION_GESTURE_MSEC - 1


func configure_plugin_panel(owner_plugin_id: String, panel_name: String, broker: PluginWebviewBroker) -> void:
	plugin_id = owner_plugin_id
	plugin_panel_name = panel_name
	_panel_broker = broker


func bind_paired_source(source: Control, buffer: DocumentBuffer, history: Callable) -> void:
	_paired_document = PairedDocument.new(source, buffer, history)
	buffer.text_changed.connect(_on_paired_text_changed)
	buffer.saved.connect(_publish_paired_snapshot)


func is_paired_document() -> bool:
	return _paired_document != null


func paired_source() -> Control:
	return _paired_document.source() if _paired_document != null else null


func paired_buffer() -> DocumentBuffer:
	return _paired_document.buffer if _paired_document != null else null


func has_loaded_document() -> bool:
	return _document != null and is_instance_valid(_cef)


func supports_undo() -> bool:
	if plugin_id.is_empty():
		return true
	return _panel_broker != null and _panel_broker.supports_panel_undo(plugin_id, plugin_panel_name)


## One ribbon operation per panel at a time; the backend owns its history journal.
func request_history(redo: bool) -> void:
	if plugin_id.is_empty() or not supports_undo():
		return
	_history_requests.append(redo)
	if _history_context != null:
		return
	while not _history_requests.is_empty():
		var next_redo: bool = _history_requests.pop_front()
		await _apply_history(next_redo)


func _apply_history(redo: bool) -> void:
	if not supports_undo():
		_history_requests.clear()
		return
	var generation: int = _document_generation
	var context := MCPExecutionContext.create("panel-history", "", "", 5.0)
	_history_context = context
	var reply: Dictionary = await _panel_broker.request_panel_history(
		plugin_id, plugin_panel_name, redo, context)
	_history_context = null
	if context.is_stopped() or generation != _document_generation or not is_inside_tree():
		_history_requests.clear()
		if context.is_stopped():
			push_warning("[PluginWebview] Panel history request stopped: %s" % context.lifetime.reason)
		return
	if reply.get("success", false) != true:
		_history_requests.clear()
		push_warning("[PluginWebview] Panel history request failed: %s" % reply)
		return
	var result: Variant = reply.get("result", {})
	if not result is Dictionary:
		_history_requests.clear()
		push_warning("[PluginWebview] Panel history reply requires {applied: bool}")
		return
	var application: Dictionary = result
	if not application.get("applied") is bool:
		_history_requests.clear()
		push_warning("[PluginWebview] Panel history reply requires {applied: bool}")
		return
	if application.get("applied") == true:
		push_plugin_event("panel.history_changed", {"panel_name": plugin_panel_name})


func _ready() -> void:
	editor_id = str(randi() % 1000000).pad_zeros(6)
	size_flags_horizontal = SIZE_EXPAND_FILL
	size_flags_vertical = SIZE_EXPAND_FILL
	clip_contents = true
	_apply_editor_style()
	_build_ui()
	get_viewport().gui_focus_changed.connect(_on_host_focus_changed)
	var host_focus := get_viewport().gui_get_focus_owner()
	if host_focus != null:
		_last_host_focus = weakref(host_focus)
	get_window().focus_exited.connect(_cancel_copy_request)
	visibility_changed.connect(_on_panel_visibility_changed)
	if _input_trace_enabled():
		get_viewport().gui_focus_changed.connect(_trace_main_focus_changed)
	SingletonObject.theme_changed.connect(_on_theme_changed)
	# Reapply HiDPI oversampling whenever the pane is resized (also fires when
	# the UI scale changes, since that reflows control sizes).
	resized.connect(_apply_oversampling)


func _input(event: InputEvent) -> void:
	if _svc == null or _sv == null or not is_visible_in_tree():
		return
	var key := event as InputEventKey
	if key != null and key.pressed and key.keycode in [KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT] \
			and _has_copy_focus():
		# Host GUI focus navigation runs before the container forwards unhandled keys.
		_sv.push_input(key)
		get_viewport().set_input_as_handled()
		return
	if key != null and key.pressed and not key.echo and key.keycode in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE] \
			and _is_active_copy_panel() and _sv.gui_get_focus_owner() != null and _supports_dictation():
		_dictation_gesture_at = Time.get_ticks_msec()
	if OS.get_name() == "Linux" and key != null and key.pressed \
			and key.keycode == KEY_C and key.ctrl_pressed and not key.alt_pressed \
			and not key.shift_pressed and not key.meta_pressed \
			and _has_copy_focus():
		get_viewport().set_input_as_handled()
		if not key.echo:
			_request_copy_selection(false, Vector2i.ZERO)
	if not _input_trace_enabled():
		return
	if key != null:
		_trace_key_route(key)
	var button := event as InputEventMouseButton
	if button != null:
		_trace_route("host_mouse_down" if button.pressed else "host_mouse_up")


func _trace_main_focus_changed(_control: Control) -> void:
	_trace_route("main_focus_changed")


func _trace_sub_focus_changed(_control: Control) -> void:
	_trace_route("sub_focus_changed")


func _trace_route(stage: String) -> void:
	if not _input_trace_enabled() or _sv == null or _svc == null or _cef == null:
		return
	var main_focus: Control = get_viewport().gui_get_focus_owner()
	var sub_focus: Control = _sv.gui_get_focus_owner()
	var main_class: String = main_focus.get_class() if main_focus != null else "none"
	var sub_class: String = sub_focus.get_class() if sub_focus != null else "none"
	_input_trace_sequence += 1
	print("[MinervaCefTrace] stream=host seq=%d stage=%s editor=%s instance=%d main_focus=%s container_focus=%s sub_focus=%s" % [
		_input_trace_sequence, stage, editor_id, _cef.get_instance_id(),
		main_class, _svc.has_focus(), sub_class])


func _input_trace_enabled() -> bool:
	return OS.get_environment("MINERVA_CEF_INPUT_TRACE") == "1"


func _trace_key_route(event: InputEventKey) -> void:
	var main_focus: Control = get_viewport().gui_get_focus_owner()
	var sub_focus: Control = _sv.gui_get_focus_owner()
	var main_class: String = main_focus.get_class() if main_focus != null else "none"
	var sub_class: String = sub_focus.get_class() if sub_focus != null else "none"
	var kind: String = "other"
	match event.keycode:
		KEY_CTRL: kind = "control"
		KEY_META: kind = "command"
		KEY_SHIFT: kind = "shift"
		KEY_ALT: kind = "alt"
	var paste: bool = event.keycode == KEY_V and (event.ctrl_pressed or event.meta_pressed)
	_input_trace_sequence += 1
	print("[MinervaCefTrace] stream=host seq=%d stage=host_key editor=%s main_focus=%s container_focus=%s sub_focus=%s kind=%s down=%s echo=%s ctrl=%s cmd=%s shift=%s alt=%s paste=%s" % [
		_input_trace_sequence, editor_id, main_class, _svc.has_focus(), sub_class, kind, event.pressed,
		event.echo, event.ctrl_pressed, event.meta_pressed, event.shift_pressed,
		event.alt_pressed, paste])


func _exit_tree() -> void:
	_clear_panel_choice()
	_revoke_document(true)
	if _paired_document != null:
		_paired_document.buffer.text_changed.disconnect(_on_paired_text_changed)
		_paired_document.buffer.saved.disconnect(_publish_paired_snapshot)
		_paired_document = null


func _revoke_document(closing: bool = false) -> void:
	_last_panel_focus = null
	_document_generation += 1
	_panel_tool_ready = false
	_panel_tool_catalog_revision = 0
	_registered_panel_tools.clear()
	var retired := _pending_panel_tools.values()
	_pending_panel_tools.clear()
	for request: MCPExecutionContext.Completion in retired:
		request.finish(retired_panel_tool(closing))
	_dictation_gesture_at = -DICTATION_GESTURE_MSEC - 1
	if _dictation_owner != null:
		var previous_dictation_owner := _dictation_owner
		_dictation_owner = null
		previous_dictation_owner.cancel()
	_copy_request_id = ""
	_copy_menu_text = ""
	if is_instance_valid(_copy_menu):
		_copy_menu.hide()
	_history_requests.clear()
	if _history_context != null:
		_history_context.cancel()
	for entry: Dictionary in _pending_ipc.values():
		entry.context.cancel()
	_pending_ipc.clear()
	if _svc != null:
		remove_child(_svc)
		_svc.queue_free()
		_svc = null
		_sv = null
		_cef = null
	if _document != null:
		_document = null
		# The locked native CEF client owns exact-file cleanup through
		# OnBeforeClose (and its lock Drop path if browser creation failed).
	_document_plugin_id = ""
	_document_panel_name = ""


func _apply_editor_style() -> void:
	var ref := CodeEdit.new()
	var src: StyleBox = ref.get_theme_stylebox("normal")
	ref.free()
	if src is StyleBoxFlat:
		var style := src.duplicate()
		style.set_content_margin_all(2)
		add_theme_stylebox_override("panel", style)
	else:
		var style := StyleBoxFlat.new()
		style.bg_color = Color(0.1451, 0.1686, 0.2039, 1.0)
		style.border_color = Color(0.8, 0.8, 0.8, 1.0)
		style.set_border_width_all(1)
		style.set_corner_radius_all(5)
		style.set_content_margin_all(2)
		add_theme_stylebox_override("panel", style)


func _build_ui() -> void:
	if not SingletonObject.web_panel_startup_error.is_empty():
		_show_fallback(SingletonObject.web_panel_startup_error)


func setup() -> void:
	pass


## Sets the HTML content and reloads the CEF browser to show it.
func set_html(source: String) -> void:
	html_source = source
	_revoke_document()

	if not SingletonObject.web_panel_startup_error.is_empty():
		return

	# Write bridge-injected HTML to user:// temp file. CefTexture loads URLs,
	# not inline HTML, so we materialize to disk and hand it a file:// path.
	var Document = load("res://Scripts/UI/Controls/WebViewEditor/WebDocumentLifetime.gd")
	_document = Document.create(_inject_bridge(source), _document_generation)
	if _document == null:
		push_error("[CefWebViewEditor:%s] Failed to materialize document" % editor_id)
		return
	_document_plugin_id = plugin_id
	_document_panel_name = plugin_panel_name

	var cef: Control = ClassDB.instantiate("CefTexture")
	if cef == null:
		push_error("[CefWebViewEditor:%s] ClassDB.instantiate(CefTexture) returned null" % editor_id)
		_document.dispose()
		_document = null
		return
	if not cef.has_method("lock_initial_document"):
		push_error("[CefWebViewEditor] Native CEF lacks document navigation lock")
		_document.dispose()
		_document = null
		cef.free()
		return
	if not cef.lock_initial_document(_document.file_url,
			ProjectSettings.globalize_path(_document.file_path)):
		push_error("[CefWebViewEditor] Native document lock rejected configuration")
		_document.dispose()
		_document = null
		cef.free()
		return
	if cef.has_signal("ipc_message"):
		cef.ipc_message.connect(_on_ipc_message.bind(_document_generation))
	if cef.has_signal("ipc_data_message"):
		cef.connect("ipc_data_message", _on_ipc_data_message.bind(_document_generation))
	if cef.has_signal("load_finished") and not _plugin_html_source.is_empty() and source == _plugin_html_source:
		cef.connect("load_finished", _on_panel_tool_document_loaded.bind(_document_generation))
	cef.set("url", _document.file_url)

	# Force software OSR: Vulkan DMA-BUF accelerated path is broken on our
	# NVIDIA/mutter stack (silent black). Software is slower but correct for
	# form-style plugin panels. Tracked under DCR 019dac8d.
	if cef.has_method("set_enable_accelerated_osr"):
		cef.set("enable_accelerated_osr", false)

	# Wrap CefTexture in a SubViewport so its Node-level _input hook is scoped
	# to that subviewport's event graph. Without this, CefTexture eats every
	# InputEvent in the main viewport — killing tabs, menus, buttons globally
	# (not just inside the panel). Only the visible panel chosen by the person
	# receives keys, and pointer events keep their normal container routing.
	var svc := PanelViewportContainer.new()
	svc.can_route_key = func() -> bool:
		return _is_active_copy_panel() and _sv.gui_get_focus_owner() != null
	svc.stretch = true
	# Focus remains in the SubViewport; a main-viewport grab would blur CEF.
	svc.focus_mode = Control.FOCUS_NONE
	svc.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	svc.size_flags_horizontal = SIZE_EXPAND_FILL
	svc.size_flags_vertical = SIZE_EXPAND_FILL
	svc.custom_minimum_size = Vector2.ZERO
	svc.mouse_filter = Control.MOUSE_FILTER_STOP

	var sv := SubViewport.new()
	sv.handle_input_locally = true
	sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	sv.transparent_bg = true
	svc.add_child(sv)
	_sv = sv

	sv.add_child(cef)
	cef.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	cef.size_flags_horizontal = SIZE_EXPAND_FILL
	cef.size_flags_vertical = SIZE_EXPAND_FILL
	cef.set("expand_mode", 1)  # TextureRect.EXPAND_IGNORE_SIZE if applicable
	cef.set("custom_minimum_size", Vector2.ZERO)

	_cef = cef
	_svc = svc
	svc.gui_input.connect(_on_webview_gui_input)
	sv.gui_focus_changed.connect(_on_webview_focus_changed)
	if _input_trace_enabled():
		cef.console_message.connect(_trace_console_message)
		cef.focus_entered.connect(_trace_route.bind("texture_focus_enter"))
		cef.focus_exited.connect(_trace_route.bind("texture_focus_exit"))
		svc.focus_entered.connect(_trace_route.bind("container_focus_enter"))
		svc.focus_exited.connect(_trace_route.bind("container_focus_exit"))
		sv.gui_focus_changed.connect(_trace_sub_focus_changed)
	add_child(svc)
	if _input_trace_enabled():
		for child: Node in cef.get_children():
			if child is LineEdit:
				child.focus_entered.connect(_trace_route.bind("proxy_focus_enter"))
				child.focus_exited.connect(_trace_route.bind("proxy_focus_exit"))
	_apply_oversampling()
	content_changed.emit()


## Render the CEF panel at physical pixel density so it stays crisp at any UI
## zoom / display DPI instead of being bitmap-upscaled by the SubViewportContainer.
##
## The SubViewport's render target is otherwise sized in *logical* pixels, so the
## CEF page renders at logical size and gets stretched up by the host's UI scale
## (content_scale_factor) and the display's HiDPI backing — magnified + soft.
## Enabling oversampling at the full logical->physical ratio makes the target
## physical-res; the patched godot-cef binding reads this oversampling factor and
## renders the OSR buffer + reports CEF's device scale to match, so the page lays
## out at its logical size and is sampled 1:1. The apparent size is correct even
## if the factor is imperfect (it only governs sharpness, not layout).
func _apply_oversampling() -> void:
	if _sv == null:
		return
	var oversampling := _effective_scale()
	_sv.set_use_oversampling(true)
	_sv.set_oversampling_override(oversampling)


## Logical->physical pixel ratio for this surface: the host UI zoom
## (content_scale_factor) times the display's HiDPI scale. Mirrors the per-OS
## logic in godot-cef's utils::get_display_scale_factor (screen_get_scale is
## 1.0 on Windows, so derive from DPI there).
func _effective_scale() -> float:
	var ui_scale: float = get_tree().root.content_scale_factor
	var screen: int = DisplayServer.window_get_current_screen()
	var display_scale := 1.0
	if OS.get_name() == "Windows":
		var dpi: int = DisplayServer.screen_get_dpi(screen)
		display_scale = maxf(1.0, float(dpi) / 96.0) if dpi > 0 else 1.0
	else:
		display_scale = DisplayServer.screen_get_scale(screen)
	if display_scale <= 0.0:
		display_scale = 1.0
	return maxf(1.0, ui_scale * display_scale)


func get_html() -> String:
	return html_source


func is_saved() -> bool:
	return html_source == _last_saved_html


func mark_saved() -> void:
	_last_saved_html = html_source


# ---------------------------------------------------------------------------
# Private helpers
# ---------------------------------------------------------------------------

func _show_fallback(message: String) -> void:
	_fallback_label = Label.new()
	_fallback_label.text = message
	_fallback_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_fallback_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_fallback_label.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_fallback_label.size_flags_horizontal = SIZE_EXPAND_FILL
	_fallback_label.size_flags_vertical = SIZE_EXPAND_FILL
	add_child(_fallback_label)


func _on_webview_gui_input(event: InputEvent) -> void:
	var button := event as InputEventMouseButton
	if button == null:
		return
	if button.pressed and button.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_MIDDLE]:
		_activate_copy_panel()
	elif button.button_index == MOUSE_BUTTON_LEFT and _is_active_copy_panel() and _supports_dictation():
		_dictation_gesture_at = Time.get_ticks_msec()
	elif button.button_index == MOUSE_BUTTON_RIGHT and _is_active_copy_panel():
		_request_copy_selection(true, Vector2i(_svc.get_screen_transform() * button.position))


func _supports_dictation() -> bool:
	return _panel_broker != null and _panel_broker.supports_panel_dictation(plugin_id, plugin_panel_name)


func _consume_dictation_gesture() -> bool:
	var age := Time.get_ticks_msec() - _dictation_gesture_at
	_dictation_gesture_at = -DICTATION_GESTURE_MSEC - 1
	return age <= DICTATION_GESTURE_MSEC and _is_active_copy_panel()


func _on_webview_focus_changed(control: Control) -> void:
	if control == null:
		return
	# Finish dispatching a click before judging any focus it caused.
	_restore_chosen_focus.call_deferred()


func _restore_chosen_focus() -> void:
	if _sv == null:
		return
	var focus := _sv.gui_get_focus_owner()
	if focus == null:
		return
	var chosen := _active_copy_panel.get_ref() as CefWebViewEditor if _active_copy_panel != null else null
	if chosen == self and is_visible_in_tree():
		_last_panel_focus = weakref(focus)
		return
	focus.release_focus()
	var target_ref := chosen._last_panel_focus if chosen != null and chosen.is_visible_in_tree() else _last_host_focus
	var target := target_ref.get_ref() as Control if target_ref != null else null
	if target != null and target.is_visible_in_tree():
		target.grab_focus()


func _on_host_focus_changed(control: Control) -> void:
	if control != null:
		_cancel_copy_request()
		_active_copy_panel = null
		_last_host_focus = weakref(control)


func _on_panel_visibility_changed() -> void:
	_cancel_copy_request()
	if not is_visible_in_tree():
		_clear_panel_choice()


func _clear_panel_choice() -> void:
	if _active_copy_panel != null and _active_copy_panel.get_ref() == self:
		_active_copy_panel = null


func _cancel_copy_request() -> void:
	_copy_request_id = ""


func _activate_copy_panel() -> void:
	if _active_copy_panel != null:
		var previous: CefWebViewEditor = _active_copy_panel.get_ref()
		if previous == self:
			return
		if previous != null:
			previous._cancel_copy_request()
	_active_copy_panel = weakref(self)
	_last_host_focus = null


func _is_active_copy_panel() -> bool:
	return _active_copy_panel != null and _active_copy_panel.get_ref() == self \
		and is_visible_in_tree() and get_window().has_focus()


func _has_copy_focus() -> bool:
	return _is_active_copy_panel() and _sv.gui_get_focus_owner() != null \
		and get_viewport().gui_get_focus_owner() == null


## The page can return a selection only in response to a fresh host input event.
func _request_copy_selection(from_menu: bool, at: Vector2i) -> void:
	_copy_request_id = Crypto.new().generate_random_bytes(16).hex_encode()
	_copy_request_expires = Time.get_ticks_msec() + 2000
	_copy_from_menu = from_menu
	_copy_request_at = at
	_defer_eval("window.minerva._selectionForCopy('%s')" % _copy_request_id)


func _receive_copy_selection(payload: Dictionary) -> void:
	if _copy_request_id.is_empty() or payload.get("request_id") != _copy_request_id:
		return
	_copy_request_id = ""
	if Time.get_ticks_msec() > _copy_request_expires or not _is_active_copy_panel():
		return
	var text_value: Variant = payload.get("text")
	if not text_value is String:
		return
	var selection: String = str(text_value)
	if selection.is_empty():
		return
	if not _copy_from_menu:
		if _has_copy_focus():
			DisplayServer.clipboard_set(selection)
		return
	if not is_instance_valid(_copy_menu):
		_copy_menu = PopupMenu.new()
		_copy_menu.initial_position = Window.WINDOW_INITIAL_POSITION_ABSOLUTE
		_copy_menu.add_item(tr("Copy"))
		_copy_menu.id_pressed.connect(_copy_menu_selected)
		_copy_menu.popup_hide.connect(_clear_copy_menu_text, CONNECT_DEFERRED)
		add_child(_copy_menu)
	_copy_menu_text = selection
	_copy_menu.reset_size()
	_copy_menu.position = _copy_request_at
	_copy_menu.popup()


func _copy_menu_selected(_id: int) -> void:
	if not _copy_menu_text.is_empty():
		DisplayServer.clipboard_set(_copy_menu_text)


func _clear_copy_menu_text() -> void:
	if not _copy_menu.visible:
		_copy_menu_text = ""


func _inject_bridge(source: String) -> String:
	var markup: String = _panel_context_js() + CefBridge.BRIDGE_JS + _input_trace_js()
	if not plugin_id.is_empty() and not plugin_panel_name.is_empty():
		markup += "<style id=\"%s\">%s</style>" % [CefBridge.THEME_STYLE_ID,
			CefBridge.plugin_theme_css(get_parent_control())]
	return source.insert(15, markup) \
		if source.left(15).to_lower() == "<!doctype html>" else markup + source


func _on_theme_changed(_theme_id: int) -> void:
	_apply_editor_style()
	if not _document_panel_name.is_empty():
		var css := _encode_json(CefBridge.plugin_theme_css(get_parent_control()))
		_defer_eval("document.getElementById('%s')?.replaceChildren(%s)" % [CefBridge.THEME_STYLE_ID, css])


func _trace_console_message(_level: int, message: String, _source: String, _line: int) -> void:
	if not _input_trace_enabled():
		return
	var parts: PackedStringArray = message.split(" ", false)
	if parts.size() != 5 or parts[0] != "[MinervaCefTrace]":
		return
	if parts[1] not in ["stage=dom_ready", "stage=dom_focusin", "stage=dom_focusout", "stage=dom_input"]:
		return
	if parts[2] not in ["kind=password", "kind=text", "kind=other"]:
		return
	if not parts[3].begins_with("input_count="):
		return
	var count_text: String = parts[3].trim_prefix("input_count=")
	if count_text.length() > 9 or not count_text.is_valid_int():
		return
	var count: int = count_text.to_int()
	if count < 0 or parts[4] not in ["document_focus=true", "document_focus=false"]:
		return
	_input_trace_sequence += 1
	print("[MinervaCefTrace] stream=host seq=%d editor=%s %s %s input_count=%d %s" % [
		_input_trace_sequence, editor_id, parts[1], parts[2], count, parts[4]])


## Opt-in counts only: neither input data nor clipboard/field values cross the console.
func _input_trace_js() -> String:
	if not _input_trace_enabled():
		return ""
	return """
<script>
(function() {
	let count = 0;
	function kind(target) {
		if (target instanceof HTMLInputElement) {
			return target.type === 'password' ? 'password' : target.type === 'text' ? 'text' : 'other';
		}
		return target instanceof HTMLTextAreaElement ? 'text' : 'other';
	}
	function record(stage, target) {
		console.info('[MinervaCefTrace] stage=' + stage + ' kind=' + kind(target) +
			' input_count=' + count + ' document_focus=' + document.hasFocus());
	}
	record('dom_ready', null);
	document.addEventListener('focusin', function(event) {
		record('dom_focusin', event.target);
	}, true);
	document.addEventListener('focusout', function(event) {
		record('dom_focusout', event.target);
	}, true);
	document.addEventListener('input', function(event) {
		count += 1;
		record('dom_input', event.target);
	}, true);
})();
</script>
"""


## Inject `window.__MINERVA_PANEL` so a plugin html panel can learn its own
## context (plugin id, panel name, OS-absolute data_directory) at load time,
## without a host→page handshake. The page derives its db/file paths from this.
func _panel_context_js() -> String:
	if plugin_id.is_empty():
		return ""
	var data_dir: String = ""
	var sing = Engine.get_main_loop().root.get_node_or_null("SingletonObject")
	if sing != null and sing.get("plugin_manager") != null:
		var def = sing.plugin_manager.get_db().get_by_id(plugin_id)
		if def != null:
			# Globalize: side-load data_directory is OS-absolute already;
			# marketplace is "user://plugins/<id>" → resolve to an OS path the
			# worker subprocess can open.
			data_dir = ProjectSettings.globalize_path(def.data_directory)
	var ctx := {
		"plugin_id": plugin_id,
		"panel_name": plugin_panel_name,
		"data_directory": data_dir,
		"paired_document": is_paired_document(),
	}
	if is_paired_document():
		ctx["bulk_payload_bytes"] = PluginPayloadLimits.CEF_BULK_FRAME_BYTES
	return "<script>window.__MINERVA_PANEL = %s;</script>" % _encode_json(ctx)


func _encode_json(value: Variant) -> String:
	var encoded: Dictionary = load(
		"res://Scripts/UI/Controls/WebViewEditor/WebDocumentLifetime.gd").encode_json(value)
	if not encoded.get("ok", false):
		push_warning("[CefWebViewEditor] Bridge value is not JSON-safe")
		return ""
	return encoded.raw


## Only the plugin editor's open path registers its manifest HTML as a tool
## surface. A generic webview update may reload the same source.
func set_plugin_html(source: String) -> void:
	_plugin_html_source = source
	_panel_tool_definition = _panel_broker.html_panel_definition(plugin_id, plugin_panel_name) \
		if _panel_broker != null else null
	set_html(source)


func _on_panel_tool_document_loaded(url: String, _status: int, generation: int) -> void:
	if _document != null and generation == _document_generation and url == str(_document.file_url):
		_panel_tool_ready = true


func panel_tool_generation(plugin_owner: String) -> int:
	if _panel_tool_ready and is_inside_tree() and has_loaded_document() \
			and plugin_owner == _document_plugin_id and _panel_broker != null \
			and _panel_tool_definition != null \
			and _panel_broker.html_panel_definition(plugin_owner, _document_panel_name) == _panel_tool_definition:
		return _document_generation
	return -1


func can_target_panel_tool(plugin_owner: String, tool: String) -> bool:
	if plugin_owner != plugin_id or _panel_broker == null:
		return false
	# A page with an unknown catalog could handle the call.
	return _panel_tool_catalog_revision == 0 or _registered_panel_tools.has(tool)


func _receive_panel_tool_catalog(payload: Dictionary) -> void:
	var revision: Variant = payload.get("revision")
	var tools: Variant = payload.get("tools")
	if _document_plugin_id.is_empty() or not (revision is int or revision is float) or not tools is Array:
		return
	var revision_number: float = revision
	var catalog_revision := int(revision_number)
	if catalog_revision <= _panel_tool_catalog_revision:
		return
	var names := PackedStringArray()
	for tool: Variant in tools:
		if not tool is String:
			return
		var tool_name: String = tool
		names.append(tool_name)
	_panel_tool_catalog_revision = catalog_revision
	_registered_panel_tools = names


func panel_tool_view_error(plugin_owner: String, generation: int) -> Dictionary:
	if not is_inside_tree() or is_queued_for_deletion():
		return retired_panel_tool(true)
	if generation != _document_generation:
		return retired_panel_tool(false)
	if generation != panel_tool_generation(plugin_owner):
		return _panel_tool_error("panel_tool_unavailable", "The HTML panel is no longer available. Close and reopen it.")
	return {}


func request_panel_tool(plugin_owner: String, tool: String, args: Dictionary, generation: int,
		context: MCPExecutionContext) -> Dictionary:
	if context.is_stopped():
		return context.stopped_result()
	var error := panel_tool_view_error(plugin_owner, generation)
	if not error.is_empty():
		return error
	# One MCP context can dispatch several panel calls before it completes.
	var request_id := Crypto.new().generate_random_bytes(16).hex_encode()
	var message := {"id": request_id, "tool": tool, "args": args}
	var encoded := _encode_json(message)
	if encoded.is_empty():
		return PluginErrors.schema_validation_failed(plugin_owner, "Panel tool arguments must be JSON-safe.")
	var encoded_bytes := encoded.to_utf8_buffer().size()
	if encoded_bytes > PluginPayloadLimits.CONTROL_BYTES:
		return PluginErrors.payload_too_large(plugin_owner, PluginPayloadLimits.CONTROL_BYTES, encoded_bytes)
	if _pending_panel_tools.size() >= MAX_PANEL_TOOL_CALLS or _pending_panel_tools.has(request_id):
		return _panel_tool_error("panel_tool_busy", "The HTML panel has too many pending tool calls.")
	var request := MCPExecutionContext.Completion.new()
	_pending_panel_tools[request_id] = request
	var cancel := func() -> void: _finish_panel_tool(request_id, context.stopped_result())
	var expire := func() -> void:
		_finish_panel_tool(request_id,
			_panel_tool_error("panel_tool_timeout", "The HTML panel did not answer within 5 seconds."))
	var timer := get_tree().create_timer(context.remaining_seconds(PANEL_TOOL_TIMEOUT_SECONDS), true, false, true)
	context.lifetime.cancelled.connect(cancel)
	timer.timeout.connect(expire)
	_defer_eval("window.minerva?._dispatchPanelTool(JSON.parse(%s))" % _encode_json(encoded), generation)
	await request.finished
	context.lifetime.cancelled.disconnect(cancel)
	timer.timeout.disconnect(expire)
	return request.result


func _finish_panel_tool(id: String, result: Dictionary) -> void:
	var request: MCPExecutionContext.Completion = _pending_panel_tools.get(id)
	if request != null:
		_pending_panel_tools.erase(id)
		request.finish(result)


static func _panel_tool_error(code: String, message: String) -> Dictionary:
	return {"success": false, "error_code": code, "error_message": message}


static func retired_panel_tool(closing: bool) -> Dictionary:
	if closing:
		return _panel_tool_error("panel_tool_closed", "The HTML panel closed.")
	return _panel_tool_error("panel_tool_reloaded", "The HTML panel reloaded.")


func _receive_panel_tool_reply(id: String, payload: Dictionary, generation: int) -> void:
	if not _pending_panel_tools.has(id):
		return
	var error := panel_tool_view_error(_document_plugin_id, generation)
	if not error.is_empty():
		_finish_panel_tool(id, error)
		return
	match payload.get("status", ""):
		"ok":
			var result: Variant = payload.get("result")
			if result is Dictionary:
				var reply: Dictionary = result
				_finish_panel_tool(id, PluginPayloadLimits.bound_reply(reply, _document_plugin_id))
			else:
				_finish_panel_tool(id, _panel_tool_error("panel_tool_failed", "The HTML panel handler must return an object."))
		"missing":
			_finish_panel_tool(id, _panel_tool_error("panel_tool_no_handler", "The HTML panel has no handler for this tool."))
		"oversize":
			var value: Variant = payload.get("size")
			var bytes: float = value if value is float or value is int else 0.0
			var actual := int(clampf(bytes, float(PluginPayloadLimits.CONTROL_BYTES + 1), 2147483647.0))
			_finish_panel_tool(id, PluginErrors.payload_too_large(_document_plugin_id, PluginPayloadLimits.CONTROL_BYTES, actual))
		_:
			_finish_panel_tool(id, _panel_tool_error("panel_tool_failed", "The HTML panel handler did not return a JSON object."))


func _on_ipc_message(msg: String, generation: int) -> void:
	_validate_and_dispatch_ipc(msg, generation)


func _on_ipc_data_message(data: Variant, generation: int) -> void:
	if data is String and paired_source() != null:
		var frame: String = data
		_validate_and_dispatch_ipc(frame, generation, true)


func _validate_and_dispatch_ipc(msg: String, generation: int, bulk_transport: bool = false) -> void:
	if _document == null or generation != _document_generation:
		return
	var frame_size := msg.to_utf8_buffer().size()
	var paired := paired_source() != null
	var frame_limit := PluginPayloadLimits.CEF_BULK_FRAME_BYTES if bulk_transport else PluginPayloadLimits.CONTROL_BYTES
	if frame_size > frame_limit:
		return
	var captured_document = _document

	var json := JSON.new()
	if json.parse(msg) != OK or not json.data is Dictionary:
		push_warning("[CefWebViewEditor:%s] Invalid IPC JSON" % editor_id)
		return
	var data: Dictionary = json.data
	if data.get("capability") != _document.capability:
		return
	var ipc_id_value: Variant = data.get("id", "")
	if not ipc_id_value is String:
		return
	var ipc_id: String = ipc_id_value
	var message_value: Variant = data.get("type")
	if not message_value is String:
		return
	var message_type: String = message_value
	var route_error := PluginPayloadLimits.check({"id": ipc_id, "type": message_type}, plugin_id, PluginPayloadLimits.ROUTING_BYTES)
	if not route_error.is_empty():
		_send_ipc_reply(ipc_id, route_error, generation)
		return
	var bulk_requested: Variant = data.get("bulk")
	var bulk: bool = bulk_transport and bulk_requested is bool and bulk_requested and paired and (message_type == DOCUMENT_EDIT \
		or (not _document_panel_name.is_empty() and PluginWebviewBroker.is_page_backend_message(message_type)))
	if bulk_transport and not bulk:
		_send_ipc_reply(ipc_id, PluginErrors.permission_denied(plugin_id,
			"Only a paired document edit or backend message may use bulk page IPC."), generation)
		return
	var wire = load("res://Scripts/Services/MCP/MCPWireValue.gd").create(msg, data)
	var validation: Dictionary = await load(
		"res://Scripts/Services/MCP/MCPWireAdapter.gd").validate_for_application(wire)
	if not validation.get("ok", false) or captured_document != _document \
			or generation != _document_generation:
		return
	var validated_data: Dictionary = wire.parsed
	var payload_value: Variant = validated_data.get("payload", {})
	if not payload_value is Dictionary:
		_send_ipc_reply(ipc_id, {"success": false, "error_message": "IPC payload must be an object"}, generation)
		return
	var payload: Dictionary = payload_value
	if message_type == PANEL_TOOL_CATALOG:
		_receive_panel_tool_catalog(payload)
		return
	if message_type == PluginWebviewBroker.PANEL_TOOL_REPLY:
		_receive_panel_tool_reply(ipc_id, payload, generation)
		return
	if message_type == "bridge.probe.ack":
		bridge_probe_completed.emit(payload.get("success", false))
		return

	if message_type in [DOCUMENT_SNAPSHOT, DOCUMENT_EDIT, DOCUMENT_HISTORY]:
		_handle_paired_document_ipc(ipc_id, message_type, payload, generation)
		return
	if message_type == CLIPBOARD_SELECTION:
		_receive_copy_selection(payload)
		_send_ipc_reply(ipc_id, {"success": true}, generation)
		return

	if message_type == "minerva.call" or message_type == PluginWebviewBroker.FOLDER_PICKER_MESSAGE \
			or message_type == PluginWebviewBroker.DICTATION_MESSAGE or not _document_panel_name.is_empty():
		if _pending_ipc.has(ipc_id):
			return
		var dialog: bool = message_type == PluginWebviewBroker.FOLDER_PICKER_MESSAGE
		var transcribing: bool = message_type == PluginWebviewBroker.DICTATION_MESSAGE and payload.get("action") == "finish"
		var timeout_seconds := 0.0 if dialog or transcribing else 15.0
		var context: MCPExecutionContext = _begin_ipc(ipc_id, generation, timeout_seconds)
		if context == null:
			_send_ipc_reply(ipc_id, {"success": false,
				"error_message": "Bridge request admission rejected"}, generation)
			return
		if message_type == "minerva.call":
			_handle_minerva_call(ipc_id, payload, generation, context)
		else:
			_handle_plugin_ipc(ipc_id, message_type, payload, generation, context, bulk)
	else:
		print("[CefWebViewEditor:%s] Non-plugin IPC type=%s" % [editor_id, message_type])


func _begin_ipc(ipc_id: String, generation: int, timeout_seconds: float = 15.0) -> MCPExecutionContext:
	if ipc_id.is_empty() or _pending_ipc.has(ipc_id) \
			or _pending_ipc.size() >= 128:
		return null
	var context := MCPExecutionContext.create(
		"webview", "", "", timeout_seconds)
	_pending_ipc[ipc_id] = {"generation": generation, "context": context}
	return context


func _handle_plugin_ipc(ipc_id: String, message_type: String, payload: Dictionary,
		generation: int, context: MCPExecutionContext, bulk: bool = false) -> void:
	if message_type == PluginWebviewBroker.DICTATION_MESSAGE:
		if _panel_broker == null or _document_panel_name.is_empty():
			_send_ipc_reply(ipc_id, {"success": false, "error_message": "Plugin panel required"}, generation)
			return
		if _dictation_owner == null:
			_dictation_owner = MCPExecutionContext.create("webview-dictation")
		var gesture: bool = payload.get("action") == "start" and _consume_dictation_gesture()
		var result: Dictionary = await _panel_broker.request_panel_dictation(
			_document_plugin_id, _document_panel_name, payload, _dictation_owner, gesture)
		_send_ipc_reply(ipc_id, result, generation)
		return
	if message_type == PluginWebviewBroker.FOLDER_PICKER_MESSAGE:
		if _panel_broker == null:
			_send_ipc_reply(ipc_id, {"success": false, "error_message": "Plugin panel required"}, generation)
			return
		var parent_window: Window = get_window()
		var parent_window_id: int = parent_window.get_window_id() \
			if is_instance_valid(parent_window) else DisplayServer.INVALID_WINDOW_ID
		var folder_result: Dictionary = await _panel_broker.pick_folder(_document_plugin_id,
			_document_panel_name, payload, context, parent_window_id)
		_send_ipc_reply(ipc_id, folder_result, generation)
		return
	var broker: PluginWebviewBroker = _get_webview_broker()
	if broker == null:
		_send_ipc_reply(ipc_id, {"success": false, "error_message": "Webview broker not available"})
		return

	var reply := await broker.handle_page_ipc_message(
		_document_panel_name, message_type, payload, context, _document_plugin_id,
		_paired_document if paired_source() != null else null, bulk)
	_send_ipc_reply(ipc_id, reply.payload, generation, reply.limit)


func _handle_minerva_call(ipc_id: String, payload: Dictionary, generation: int, context: MCPExecutionContext) -> void:
	var tool: Variant = payload.get("tool")
	var arguments: Variant = payload.get("arguments", {})
	if not tool is String or tool.is_empty() or not arguments is Dictionary:
		_send_ipc_reply(ipc_id, {"success": false, "error_message": "Invalid tool call"}, generation)
		return
	if not _document_panel_name.is_empty():
		_handle_plugin_ipc(ipc_id, "mcp.proxy:" + tool, arguments, generation, context)
		return
	var singleton = Engine.get_main_loop().root.get_node_or_null("SingletonObject")
	if singleton == null or singleton.get_mcp_manager().minerva_server == null:
		_send_ipc_reply(ipc_id, {"success": false, "error_message": "MCP unavailable"}, generation)
		return
	var result: Dictionary = await singleton.get_mcp_manager().minerva_server.execute_tool(
		tool, arguments, "", context)
	var adapted: Dictionary = load(
		"res://Scripts/Services/MCP/MCPNativeWireAdapter.gd").adapt(result)
	if not adapted.get("ok", false):
		_send_ipc_reply(ipc_id, {"success": false,
			"error_message": adapted.get("error", "Tool result is not bridge-safe")}, generation)
		return
	result = adapted.value
	var succeeded: bool = result.get("success", result.get("allowed",
		not (result.has("error") or result.has("error_code")
		or not str(result.get("error_message", "")).is_empty()))) == true
	_send_ipc_reply(ipc_id, {"success": succeeded, "result": result,
		"error_message": result.get("error_message", result.get("error", "")),
		"error_code": result.get("error_code", "")}, generation)


func _handle_paired_document_ipc(ipc_id: String, message_type: String, payload: Dictionary,
		generation: int) -> void:
	if paired_source() == null:
		_send_ipc_reply(ipc_id, PluginErrors.refused_by_host(plugin_id,
			PluginErrors.MISSING_PANEL_DOCUMENT), generation)
		return
	match message_type:
		DOCUMENT_SNAPSHOT:
			_paired_delivery_generation = generation
			_send_ipc_reply(ipc_id, PluginErrors.success(_paired_document.snapshot()), generation,
				PluginPayloadLimits.BULK_BYTES)
		DOCUMENT_EDIT:
			_send_ipc_reply(ipc_id, _paired_document.edit(payload, plugin_id), generation)
		DOCUMENT_HISTORY:
			_send_ipc_reply(ipc_id, _paired_document.history(payload, plugin_id), generation)


func _on_paired_text_changed(_text: String, _version: int) -> void:
	_publish_paired_snapshot()


func _publish_paired_snapshot() -> void:
	if _paired_delivery_generation != _document_generation or paired_source() == null:
		return
	var snapshot := _paired_document.snapshot()
	var error := PluginPayloadLimits.check(snapshot, plugin_id, PluginPayloadLimits.BULK_BYTES)
	if not error.is_empty():
		_defer_eval("window.minerva._dispatchIPCError(%s)" % _encode_json(error))
		return
	_defer_eval("window.minerva._dispatchDocumentChanged(%s)" % _encode_json(snapshot))


func _send_ipc_reply(ipc_id: String, result: Dictionary, generation: int = -1,
		limit: int = PluginPayloadLimits.CONTROL_BYTES) -> void:
	if generation < 0:
		generation = _document_generation
	var pending: Dictionary = _pending_ipc.get(ipc_id, {})
	if pending.get("generation") == generation:
		_pending_ipc.erase(ipc_id)
	if _cef == null or _document == null or generation != _document_generation:
		return
	var adapted: Dictionary = load(
		"res://Scripts/Services/MCP/MCPNativeWireAdapter.gd").adapt(result)
	if not adapted.get("ok", false):
		adapted = {"ok": true, "value": {"success": false,
			"error_message": adapted.get("error", "Bridge result is not JSON-safe")}}
	var reply := PluginPayloadLimits.bound_reply(adapted.value, plugin_id, limit).duplicate()
	# Correlation/framing has its own small budget, outside the result dictionary.
	var routing := {"id": ipc_id}
	var route_error := PluginPayloadLimits.check(routing, "", PluginPayloadLimits.ROUTING_BYTES)
	if not route_error.is_empty():
		_defer_eval("window.minerva._dispatchIPCError(%s)" % _encode_json(route_error), generation)
		return
	reply["id"] = ipc_id
	var reply_json := _encode_json(reply)
	if reply_json.is_empty():
		return
	_defer_eval("window.minerva._ipcReply(%s)" % reply_json, generation)


func _defer_eval(script: String, generation: int = -1) -> void:
	if generation < 0:
		generation = _document_generation
	var target = _cef
	(func() -> void:
		if target == _cef and is_instance_valid(target) \
				and _document != null and generation == _document_generation:
			target.eval(script)
	).call_deferred()


func _get_webview_broker() -> PluginWebviewBroker:
	var tree: SceneTree = get_tree()
	if tree == null:
		return null
	var singleton: Node = tree.root.get_node_or_null("SingletonObject")
	if singleton != null:
		var broker: PluginWebviewBroker = singleton.get("plugin_webview_broker")
		return broker
	return null


## Push a plugin event to the webview JS.
func push_plugin_event(event_name: String, payload: Dictionary) -> void:
	var size_error := PluginPayloadLimits.check({"event_name": event_name}, plugin_id, PluginPayloadLimits.ROUTING_BYTES)
	if size_error.is_empty():
		size_error = PluginPayloadLimits.check(payload, plugin_id)
	if not size_error.is_empty():
		push_warning("[PluginWebview] %s" % size_error.error_message)
		if _cef != null:
			_defer_eval("window.minerva._dispatchIPCError(%s)" % _encode_json(size_error))
		return
	if _cef == null:
		return
	var js := "window.minerva._dispatchPluginEvent.apply(null,%s)" % \
		_encode_json([event_name, payload])
	_defer_eval(js)


## Push a plugin state update to the webview JS.
func push_plugin_state(state: Dictionary) -> void:
	var size_error := PluginPayloadLimits.check(state, plugin_id)
	if not size_error.is_empty():
		push_warning("[PluginWebview] %s" % size_error.error_message)
		if _cef != null:
			_defer_eval("window.minerva._dispatchIPCError(%s)" % _encode_json(size_error))
		return
	if _cef == null:
		return
	var js := "window.minerva._dispatchPluginState(%s)" % _encode_json(state)
	_defer_eval(js)

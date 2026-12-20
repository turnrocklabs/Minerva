class_name PluginWebviewDictation
extends RefCounted
## Owns one request for a host-authorized HTML document until delivery or revocation.

const CAPTURE_SECONDS: float = 300.0
const TRANSCRIPTION_SECONDS: float = 150.0

class Session extends RefCounted:
	var id: String
	var plugin_id: String
	var panel_name: String
	var owner: MCPExecutionContext
	var completion := MCPExecutionContext.Completion.new()
	var finishing: bool = false
	var on_close: Callable
	var timer: SceneTreeTimer
	var on_timeout: Callable

var _audio: AudioToTexts
var _tree: SceneTree
var _gateway: Callable
var _session: Session
var _sessions: Dictionary[MCPExecutionContext, Session] = {}
var _sequence: int = 0


func _init(audio: AudioToTexts, tree: SceneTree, gateway: Callable) -> void:
	_audio = audio
	_tree = tree
	_gateway = gateway


func request(plugin_id: String, panel_name: String, action: String, request_id: String,
		owner: MCPExecutionContext, gesture: bool) -> Dictionary:
	if owner == null or owner.is_stopped():
		return _failure("dictation_closed", "The dictation panel is no longer open.")
	if action == "start":
		if not gesture:
			return _failure("dictation_gesture_required", "Press Dictate in the panel to start recording.")
		return _start(plugin_id, panel_name, owner)
	var session: Session = _sessions.get(owner)
	if session == null or session.id != request_id or session.plugin_id != plugin_id or session.panel_name != panel_name:
		return _failure("dictation_unknown_request", "This dictation request has ended.")
	match action:
		"status":
			var state := "transcribing" if session.finishing else "recording"
			if session.completion.done:
				var result: Dictionary = session.completion.result.get("result", {})
				state = str(result.get("state", "failed"))
			return PluginErrors.success({"request_id": session.id, "state": state})
		"finish":
			return await _finish(session)
		"cancel":
			_cancel(session, "dictation_cancelled", "Dictation cancelled.")
			return PluginErrors.success({"request_id": request_id, "state": "cancelled"})
	return _failure("dictation_invalid_action", "Unknown dictation action.")


func _start(plugin_id: String, panel_name: String, owner: MCPExecutionContext) -> Dictionary:
	if _session != null:
		return _failure("dictation_busy", "Another dictation is active.")
	var previous: Session = _sessions.get(owner)
	if previous != null:
		_retire(previous)
	_sequence += 1
	var session := Session.new()
	session.id = str(_sequence)
	session.plugin_id = plugin_id
	session.panel_name = panel_name
	session.owner = owner
	session.on_close = _cancel.bind(session, "dictation_closed", "The dictation panel was closed.")
	_session = session
	_sessions[owner] = session
	owner.lifetime.cancelled.connect(session.on_close)
	_arm(session, CAPTURE_SECONDS, "Recording timed out.")
	var gateway: VoiceGatewayClient = _gateway.call() if _gateway.is_valid() else null
	var result := _audio.start_web_ptt(_on_audio_completed.bind(session), gateway)
	if result != OK:
		var failure: Dictionary = session.completion.result
		if session == _session:
			_session = null
			_disarm(session)
		_retire(session)
		if not failure.is_empty():
			return failure
		if result == ERR_BUSY:
			return _failure("dictation_busy", "The microphone is already in use.")
		return _failure("dictation_unavailable", "Could not start microphone capture.")
	return PluginErrors.success({"request_id": session.id, "state": "recording"})


func _finish(session: Session) -> Dictionary:
	if session.finishing:
		return _failure("dictation_busy", "This recording is already being transcribed.")
	session.finishing = true
	if not session.completion.done:
		_arm(session, TRANSCRIPTION_SECONDS, "Transcription timed out.")
		var result := _audio.finish_web_ptt()
		if result != OK and not session.completion.done:
			_cancel(session, "dictation_failed", "Could not finish microphone capture.")
	if not session.completion.done:
		await session.completion.finished
	_retire(session)
	return session.completion.result


func _on_audio_completed(text: String, error_message: String, session: Session) -> void:
	if session != _session:
		return
	_session = null
	_disarm(session)
	if not error_message.is_empty() or text.strip_edges().is_empty():
		var message := error_message if not error_message.is_empty() else "No text was captured."
		session.completion.finish(_failure("dictation_failed", message))
	else:
		session.completion.finish(PluginErrors.success({
			"request_id": session.id, "state": "delivered", "text": text}))


func revoke_panel(plugin_id: String, panel_name: String) -> void:
	for session: Session in _sessions.values():
		if session.plugin_id == plugin_id and (panel_name.is_empty() or session.panel_name == panel_name):
			_cancel(session, "dictation_closed", "The dictation panel is no longer authorized.")


func _arm(session: Session, seconds: float, message: String) -> void:
	_disarm(session)
	session.timer = _tree.create_timer(seconds, true, false, true)
	session.on_timeout = _expire.bind(session, message)
	session.timer.timeout.connect(session.on_timeout, CONNECT_ONE_SHOT)


func _disarm(session: Session) -> void:
	if session.timer != null and session.timer.timeout.is_connected(session.on_timeout):
		session.timer.timeout.disconnect(session.on_timeout)
	session.timer = null
	session.on_timeout = Callable()


func _retire(session: Session) -> void:
	if _sessions.get(session.owner) != session:
		return
	_sessions.erase(session.owner)
	if session.owner.lifetime.cancelled.is_connected(session.on_close):
		session.owner.lifetime.cancelled.disconnect(session.on_close)
	session.on_close = Callable()


func _expire(session: Session, message: String) -> void:
	if session != _session:
		return
	_session = null
	_disarm(session)
	_audio.cancel_web_ptt()
	session.completion.finish(_failure("dictation_timeout", message))


func _cancel(session: Session, code: String, message: String) -> void:
	_retire(session)
	if session == _session:
		_session = null
		_disarm(session)
		_audio.cancel_web_ptt()
	session.completion.finish(_failure(code, message))


static func _failure(code: String, message: String) -> Dictionary:
	return {"success": false, "error_code": code, "error_message": message, "state": "failed"}

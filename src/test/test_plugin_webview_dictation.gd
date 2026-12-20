extends SceneTree
## Lifecycle of one webview dictation across competing panels and native PTT.

var _passed := 0
var _failed := 0


func _initialize() -> void:
	create_timer(45.0).timeout.connect(func() -> void:
		printerr("FAIL: web dictation lifecycle did not finish")
		quit(1))
	_run.call_deferred()


func _run() -> void:
	await process_frame
	# Load app scripts at runtime so the runner can resolve their autoload dependencies.
	var audio = load("res://test/fixtures/panel_dictation_audio.gd").new()
	root.add_child(audio)
	var gateway = load("res://test/fixtures/voice_gateway_lifecycle.gd").new()
	root.add_child(gateway)
	var feature: GDScript = load("res://Scripts/Services/Voice/VoiceFeatureControl.gd")
	var originally_enabled: bool = feature.is_enabled()
	feature.set_enabled(true)
	gateway.start()
	gateway.detector.emit_connected()
	var broker = load("res://Scripts/Services/Plugins/PluginWebviewDictation.gd").new(
		audio, self, func(): return gateway)
	var context: GDScript = load("res://Scripts/Services/MCP/MCPExecutionContext.gd")
	var owner = context.create("test.panel")
	var other = context.create("test.other-panel")
	var native := LineEdit.new()
	root.add_child(native)
	native.text = "Keep"
	var native_deliveries: Array[String] = []
	# Match ChatPane's native completion wiring, which releases the gateway in the signal.
	audio.transcription_completed.connect(func(value: String) -> void:
		audio.stop_ptt()
		native_deliveries.append(value)
	)

	_check("start needs a host gesture", broker.request("test", "panel", "start", "", owner, false).error_code == "dictation_gesture_required")
	gateway._recording = true
	_check("web start refuses to interrupt hands-free recording",
		broker.request("test", "panel", "start", "", owner, true).error_code == "dictation_busy")
	gateway._recording = false
	var id: String = broker.request("test", "panel", "start", "", owner, true).result.request_id
	var frames := PackedVector2Array()
	frames.resize(512)
	gateway.detector.emit_disconnected()
	gateway.detector.emit_connected()
	gateway.detector.emit_event({"type": "wake_word", "confidence": 1.0})
	gateway.detector.emit_event({"type": "vad_start"})
	gateway._process_captured_frames(frames, 48_000, 0)
	_check("reconnect does not feed panel audio to the detector or hands-free recorder",
		not gateway._recording and gateway.detector.audio.is_empty())
	_check("another panel cannot start while recording", broker.request("test", "other", "start", "", other, true).error_code == "dictation_busy")
	_check("another document cannot finish this recording", broker.request("test", "panel", "finish", id, other, false).error_code == "dictation_unknown_request")
	_check("another panel name cannot finish this recording", broker.request("test", "other", "finish", id, owner, false).error_code == "dictation_unknown_request")
	var audio_class: GDScript = load("res://Scripts/Models/AudioToText.gd")
	var req = audio_class.PTTRequest.new()
	req.target = native
	_check("native PTT cannot replace web recording", audio.start_ptt(req) == ERR_BUSY)

	var delivered: Dictionary = {}
	_finish(broker, owner, id, delivered)
	_check("finish enters transcribing", broker.request("test", "panel", "status", id, owner, false).result.state == "transcribing")
	_check("only one finish can wait for delivery", broker.request("test", "panel", "finish", id, owner, false).error_code == "dictation_busy")
	audio._finish_transcription("blue balloon")
	_check("finish returns transcript and originating identity", delivered.get("result") == {
		"success": true, "result": {"request_id": id, "state": "delivered", "text": "blue balloon"}})
	_check("web delivery has no native insertion or completion signal", native.text == "Keep" and native_deliveries.is_empty())
	_check("consumed request cannot deliver twice", broker.request("test", "panel", "finish", id, owner, false).error_code == "dictation_unknown_request")
	gateway._process_captured_frames(frames, 48_000, 0)
	_check("web completion restores detector audio", not gateway.detector.audio.is_empty())

	id = broker.request("test", "panel", "start", "", owner, true).result.request_id
	var late_delivery: Callable = audio._web_ptt_completion
	var closed: Dictionary = {}
	_finish(broker, owner, id, closed)
	owner.cancel()
	_check("document close cancels an outstanding finish", closed.get("result", {}).get("error_code") == "dictation_closed")
	_check("document close releases the shared capture", audio.ptt_state == audio_class.PTTState.READY)

	id = broker.request("test", "panel", "start", "", other, true).result.request_id
	var expired: Dictionary = {}
	_finish(broker, other, id, expired)
	late_delivery.call("stale", "")
	_check("callback from a retired document cannot deliver into the new one", expired.is_empty())
	broker._session.timer.timeout.emit()
	_check("transcription deadline settles the active finish", expired.get("result", {}).get("error_code") == "dictation_timeout")
	_check("timer expiry releases the shared capture", audio.ptt_state == audio_class.PTTState.READY)
	var recording_id: String = broker.request("test", "panel", "start", "", other, true).result.request_id
	broker._session.timer.timeout.emit()
	_check("capture deadline releases the shared capture", audio.ptt_state == audio_class.PTTState.READY)
	var replacement_owner = context.create("test.replacement")
	var replacement_id: String = broker.request("test", "next", "start", "", replacement_owner, true).result.request_id
	_check("a second panel cannot retrieve the expired recording outcome",
		broker.request("test", "panel", "finish", recording_id, replacement_owner, false).error_code == "dictation_unknown_request")
	_check("origin can retrieve capture timeout after another panel starts",
		broker.request("test", "panel", "finish", recording_id, other, false).error_code == "dictation_timeout")
	_check("capture timeout is returned once",
		broker.request("test", "panel", "finish", recording_id, other, false).error_code == "dictation_unknown_request")
	broker.request("test", "next", "cancel", replacement_id, replacement_owner, false)

	id = broker.request("test", "panel", "start", "", other, true).result.request_id
	_check("cancel returns cancelled", broker.request("test", "panel", "cancel", id, other, false).result.state == "cancelled")
	req.voice_gateway = gateway
	_check("cancel makes the microphone available for native dictation", audio.start_ptt(req) == OK)
	_check("native dictation holds the connected detector", gateway.is_detector_connected() and gateway._ptt_active)
	audio._StopConverting()
	_check("native stop releases the detector", not gateway._ptt_active)
	var after_native: Dictionary = broker.request("test", "panel", "start", "", other, true)
	_check("native stop makes the microphone available for web dictation", after_native.success)
	broker.request("test", "panel", "cancel", after_native.result.request_id, other, false)
	_check("native dictation can restart after web cancellation", audio.start_ptt(req) == OK)
	audio._finish_transcription("native")
	_check("native dictation still inserts and emits completion", native.text == "Keep native" and native_deliveries == ["native"])

	id = broker.request("test", "panel", "start", "", other, true).result.request_id
	audio.overflow_on_finish = true
	var overflow: Dictionary = await broker.request("test", "panel", "finish", id, other, false)
	_check("final stream drain abort returns one visible failure without accessing a cleared recording",
		overflow.get("error_code") == "dictation_failed" and "overflowed" in overflow.get("error_message", ""))
	_check("final stream drain abort releases the detector", not gateway._web_ptt_reserved)
	feature.set_enabled(originally_enabled)
	native.queue_free()
	audio.queue_free()
	gateway.queue_free()
	print("=== Results: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed else 0)


func _finish(broker, owner, id: String, output: Dictionary) -> void:
	output.result = await broker.request("test", "panel", "finish", id, owner, false)


func _check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: " + label)
	else:
		_failed += 1
		printerr("FAIL: " + label)

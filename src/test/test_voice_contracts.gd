extends SceneTree
## Adapter outcomes, actual speech controller cancellation and durable voice selection.
var _passed := 0
var _failed := 0
var _completed := false

class DockerAdmissionProbe extends RefCounted:
	var calls := 0
	func is_available() -> bool:
		calls += 1
		return true
	func get_definitions() -> Array:
		calls += 1
		return []
	func is_running(_definition) -> bool:
		calls += 1
		return false
	func is_image_built(_definition) -> bool:
		calls += 1
		return false

func _init() -> void:
	await process_frame
	await process_frame
	await _run()
	check("whole voice scenario completed", _completed)
	print("=== Results: %d passed, %d failed ===" % [_passed, _failed])
	quit(1 if _failed else 0)

func check(label: String, condition: bool) -> void:
	if condition:
		_passed += 1
		print("PASS: " + label)
	else:
		_failed += 1
		printerr("FAIL: " + label)

func _capture(client, method: String, args: Array, output: Dictionary) -> void:
	output.result = await client.callv(method, args)

func _last_id(client) -> String:
	return client.sent.back().params.request_id


func _left_view_named_speech(so, transport, config) -> void:
	var view = load("res://Scenes/chat.gd").new()
	var raw_timings := {"duration_ms": 300, "sample_rate": 24000, "words_available": true,
		"raw_prompt": "Private hint", "cues": [{"start_ms": 0, "end_ms": 300,
			"text": "Private hint", "style": "neutral", "words": [
				{"w": "Private hint", "s": 20, "e": 240}, {"s": "Private hint", "e": 300}]}]}
	var panel_timings: Dictionary = view._left_view_timings(raw_timings)
	var panel_error: Dictionary = view._left_view_speech_outcome(
		{"success": false, "error_code": "engine_failure", "error_message": "Could not read Private hint."})
	check("left-view voice exposes numeric timings and safe errors only",
		panel_timings == {"duration_ms": 300, "sample_rate": 24000, "words_available": true,
			"cues": [{"start_ms": 0, "end_ms": 300, "words": [{"s": 20, "e": 240}]}]}
		and panel_error == {"kind": "speech_ended", "cancelled": false,
			"error": "Check the voice service and audio output."})
	var pane = load("res://test/fixtures/voice_speech_pane.gd").new()
	root.add_child(pane)
	var player := AudioStreamPlayer.new()
	pane.add_child(player)
	pane._tts_player = player
	var history = load("res://Scripts/Models/ChatHistory.gd").new(null)
	var operation_script: GDScript = load("res://Scripts/Services/Voice/SpeechOperation.gd")
	var operation = operation_script.new()
	var ordinary_voice: String = config.voice_name
	var original_mode: int = config.speak_mode
	config.speak_mode = config.SpeakMode.SUMMARIZE
	var before: int = transport.sent.size()
	view._play_left_view_speech(history, pane, operation, history.request_turn_token,
		"Speak the entire answer.", "Fixture Voice", "voxcpm2")
	if transport.sent.size() == before + 1:
		transport.reply(_last_id(transport), {"voices": [
			{"id": "fixture-named", "name": "Fixture Voice", "available_backends": ["voxcpm2"]},
		]})
	if transport.sent.size() == before + 2:
		var sent: Dictionary = transport.sent.back().params.data
		check("left-view speech uses the exact named voice, full text and word timing",
			sent == {"text": "Speak the entire answer.", "voice_id": "fixture-named", "backend": "voxcpm2", "timings": "word"})
		_deliver_binary(transport, _last_id(transport), FileAccess.get_file_as_bytes("res://assets/Audio/notification-pcm.wav"))
	else:
		check("left-view speech used the discovered voice", false)
	check("left-view playback starts independently of the saved voice and summary mode",
		operation.playback_started and config.voice_name == ordinary_voice and config.speak_mode == config.SpeakMode.SUMMARIZE)
	var previous_chat = so.chat
	so.chat = view
	view._left_voice = operation
	pane.cancel_tts()
	check("the shared speech cancellation stops left-view playback before microphone capture",
		operation.done and not player.playing)
	var pending = operation_script.new()
	view._left_voice = pending
	var gateway_script: GDScript = load("res://Scripts/Services/Voice/VoiceGatewayClient.gd")
	pane._on_gateway_feedback_changed(gateway_script.FeedbackState.RECORDING)
	check("admitted hands-free recording cancels pending linked speech", pending.done)
	var interrupted = operation_script.new()
	view._left_voice = interrupted
	pane._on_gateway_wake_word(1.0)
	check("the hands-free wake word interrupts linked speech", interrupted.done)
	so.chat = previous_chat
	var unknown = operation_script.new()
	before = transport.sent.size()
	view._play_left_view_speech(history, pane, unknown, history.request_turn_token,
		"No alternate voice.", "Missing voice", "voxcpm2")
	if transport.sent.size() == before + 1:
		transport.reply(_last_id(transport), {"voices": [
			{"id": "fixture-named", "name": "Fixture Voice", "available_backends": ["voxcpm2"]},
		]})
	check("an unknown left-view voice never starts synthesis", unknown.done
		and unknown.completion_outcome.get("error_code") == "voice_unavailable" and transport.sent.size() == before + 1)
	config.speak_mode = original_mode
	pane.free()
	view.free()

func _no_builtin_voice_container(so) -> void:
	var previous = so.docker_manager
	so.docker_manager = null
	# The functional runner supplies a fresh profile, with no custom containers.
	# Exercise the production factory so a retired built-in cannot trigger probes.
	check("fresh Docker manager has no automatic voice container", so.get_docker_manager().get_definitions().is_empty())
	so.docker_manager = previous

## Render seam only: real detector/capture transitions, STT and host playback.
## Runtime-loaded source classes stay untyped for --script autoload readiness.
func _voice_indicator_sequence(so, transport, config, feature: GDScript) -> void:
	var previous := {"capture": so.AtT, "chats": so.Chats, "speak": config.speak_mode, "transport": config.stt_transport, "auto_send": config.auto_send_transcription, "listening": config.always_listening}
	config.stt_transport = config.STTTransport.BUFFERED
	config.speak_mode = config.SpeakMode.FULL
	config.auto_send_transcription = false
	var pane = load("res://test/fixtures/voice_speech_pane.gd").new()
	root.add_child(pane)
	so.Chats = pane
	var label := Label.new()
	pane.add_child(label)
	pane._engagement_state_label = label
	var capture = load("res://test/fixtures/voice_ptt.gd").new()
	root.add_child(capture)
	so.AtT = capture
	capture.transcription_completed.connect(pane._on_voice_transcription_completed)
	var gateway = load("res://test/fixtures/voice_gateway_lifecycle.gd").new()
	pane.add_child(gateway)
	pane._voice_gateway = gateway
	gateway.engagement_changed.connect(pane._on_engagement_changed)
	gateway.connected_to_gateway.connect(pane._on_gateway_connected)
	gateway.disconnected_from_gateway.connect(pane._on_gateway_disconnected)
	gateway.transcription_ready.connect(pane._on_gateway_transcription_ready)
	# The baseline lacks this presentation binding. Its existing signals still
	# drive the label below, so missing states fail as outcomes, not compile errors.
	if pane.has_method("_bind_voice_feedback_sources"):
		pane._bind_voice_feedback_sources(capture, gateway)
	pane.start_voice_gateway()
	gateway.detector.emit_connected()
	var hands_free: Array[String] = [label.text]
	gateway.detector.emit_event({"type": "wake_word", "confidence": 0.99})
	hands_free.append(label.text)
	gateway.detector.emit_event({"type": "vad_start"})
	hands_free.append(label.text)
	gateway.detector.emit_event({"type": "wake_word", "confidence": 0.99})
	check("repeated wake word preserves active recording feedback", label.text == "Recording")
	var pcm := PackedByteArray()
	pcm.resize(16800)
	for index in range(pcm.size() >> 1):
		pcm.encode_s16(index * 2, 1000)
	gateway._audio_buffer = pcm
	gateway.detector.emit_event({"type": "vad_end"})
	hands_free.append(label.text)
	transport.reply(_last_id(transport), {"text": "indicator utterance"})
	hands_free.append(label.text)
	check("hands-free transcript reaches the named Chat composer", pane.get_node("txtMainUserInput").text == "indicator utterance" and pane.sent_utterances == ["indicator utterance"])
	var player := AudioStreamPlayer.new()
	pane.add_child(player)
	pane._tts_player = player
	pane._voice_speak_response("indicator reply")
	_deliver_binary(transport, _last_id(transport), gateway._pcm_to_wav(pcm))
	hands_free.append(label.text)
	check("existing indicator follows standby, wake, recording, transcribing, delivery and speaking", hands_free == ["STANDBY", "Wake word heard", "Recording", "Transcribing", "Transcript delivered to Chat composer", "Speaking"])
	pane.cancel_tts()
	pane.stop_voice_gateway()
	check("existing indicator shows off when voice mode stops", label.text == "Voice Off")
	config.always_listening = true
	config.save()
	pane.start_voice_gateway()
	gateway.detector.emit_connected()
	check("voice restart resumes standby, never listening or recording", gateway.engagement_state == "STANDBY" and not gateway._recording and label.text == "STANDBY")
	gateway.detector.emit_event({"type": "wake_word", "confidence": 0.99})
	gateway.detector.emit_event({"type": "vad_start"})
	gateway._audio_buffer = pcm
	gateway.detector.emit_event({"type": "vad_end"})
	transport.reply(_last_id(transport), {"text": ""})
	check("successful empty hands-free transcript restores listening", label.text == "Listening" and not gateway._recording)
	gateway.detector.emit_event({"type": "vad_start"})
	pane._on_audio_stop_1_pressed()
	check("Stop during recording restores listening", label.text == "Listening" and not gateway._recording)
	gateway.detector.emit_event({"type": "vad_start"})
	gateway._audio_buffer = pcm
	gateway.detector.emit_event({"type": "vad_end"})
	var stopped_request := _last_id(transport)
	pane._on_audio_stop_1_pressed()
	transport.reply(stopped_request, {"text": "late cancelled text"})
	check("Stop during transcription restores listening and rejects late delivery", label.text == "Listening" and pane.sent_utterances == ["indicator utterance"])
	pane.stop_voice_gateway()
	feature.set_enabled(false)
	capture._field_for_filling = pane.get_node("txtMainUserInput")
	# HELD and ERROR are checked below through public capture/release routes.
	var manual: Array[String] = []
	capture._start_voice_service_stt(gateway._pcm_to_wav(pcm), config)
	manual.append(label.text)
	transport.reply(_last_id(transport), {"text": "manual indicator"})
	manual.append(label.text)
	check("existing indicator follows transcribing and delivered PTT with voice mode off", manual == ["PTT transcribing", "PTT delivered to Chat composer"])
	# Real editor scenes retain their tab-title and CodeEdit destination; only
	# unrelated document startup is replaced by the render fixture.
	var prior_editor_pane = so.editor_pane
	var editor_pane = load("res://Scripts/UI/Views/EditorPane.gd").new()
	var tabs := TabContainer.new()
	editor_pane.Tabs = tabs
	so.editor_pane = editor_pane
	for title: String in ["Draft one", "Draft two"]:
		var editor = load("res://Scenes/Editor.tscn").instantiate()
		editor.set_script(load("res://test/fixtures/voice_editor_composer.gd"))
		pane.add_child(editor)
		editor.tab_title = title
		var target: CodeEdit = editor.code_edit
		capture._field_for_filling = target
		capture._start_voice_service_stt(gateway._pcm_to_wav(pcm), config)
		transport.reply(_last_id(transport), {"text": "editor indicator"})
		check("PTT names actual editor destination " + title, target.text == "editor indicator" and label.text == "PTT delivered to %s composer" % title)
		editor.free()
	so.editor_pane = prior_editor_pane
	tabs.free()
	editor_pane.free()
	capture._field_for_filling = pane.get_node("txtMainUserInput")
	feature.set_enabled(true)
	so.AtT = previous.capture
	so.Chats = previous.chats
	config.speak_mode = previous.speak
	config.stt_transport = previous.transport
	config.auto_send_transcription = previous.auto_send
	config.always_listening = previous.listening
	capture.free()
	pane.free()

## Production keyboard/Stream Deck handlers and recording conversion; the
## existing capture fixture supplies PCM without opening the host microphone.
## Runtime-loaded collaborators stay untyped: typing their script classes in a
## --script runner compiles them before the Core/SingletonObject autoloads exist.
func _manual_ptt_without_detector(so, voice, transport, config, feature: GDScript) -> void:
	var old_capture = so.AtT
	var old_chat = so.Chats
	var old_histories = so.ChatList
	var old_transport: int = config.stt_transport
	config.stt_transport = config.STTTransport.BUFFERED
	var capture = load("res://test/fixtures/voice_audio_capture.gd").new()
	root.add_child(capture)
	capture.file_path = "user://manual-ptt-without-detector.wav"
	var recording := AudioStreamWAV.new()
	recording.format = AudioStreamWAV.FORMAT_16_BITS
	recording.mix_rate = int(AudioServer.get_mix_rate())
	recording.stereo = true
	recording.data = PackedByteArray([0, 1, 0, 1])
	capture.effect = capture.CaptureEffect.new(recording)
	capture._normalization_capture = capture.NormalizationCapture.new()
	so.AtT = capture
	var pane = load("res://test/fixtures/voice_speech_pane.gd").new()
	var mic := Button.new()
	mic.name = "btnMicrophone"
	pane.add_child(mic)
	mic.owner = pane
	mic.unique_name_in_owner = true
	root.add_child(pane)
	so.Chats = pane
	so.ChatList = old_histories.duplicate()
	so.ChatList.clear()
	so.ChatList.append(load("res://Scripts/Models/ChatHistory.gd").new(so.API_MODEL_PROVIDER_SCRIPTS[0].new()))
	pane.current_tab = 0
	var label := Label.new()
	pane.add_child(label)
	pane._engagement_state_label = label
	pane._bind_voice_feedback_sources(capture, null)
	check("manual PTT has no gateway or running detector", pane._voice_gateway == null and so.plugin_manager.get_connection("voice") == null and not feature.is_enabled())
	var deck = load("res://Scripts/Services/StreamDeck/StreamDeckServer.gd").new()
	root.add_child(deck)
	for keyboard: bool in [true, false]:
		capture.submitted.clear()
		if keyboard:
			pane._on_btn_microphone_pressed()
		else:
			deck._handle_ptt_down(1)
		check("manual PTT records while Voice Support is off (%s)" % keyboard, capture.effect.is_recording_active())
		check("public PTT entry reports held on the existing indicator (%s)" % keyboard, label.text == "PTT held")
		pane._on_gateway_disconnected()
		check("background voice state cannot overwrite public held PTT (%s)" % keyboard, label.text == "PTT held")
		feature.cancel_active()
		capture.deactivate_turnrock_voice()
		check("Voice Support deactivation leaves manual capture running (%s)" % keyboard, capture.effect.is_recording_active())
		var frames := PackedVector2Array()
		frames.resize(1200)
		frames.fill(Vector2(0.25, 0.25))
		capture._normalization_capture.frames = frames
		if keyboard:
			pane._on_btn_microphone_pressed()
		else:
			deck._handle_ptt_up(1)
		check("manual PTT hands a normalized recording to the saved engine (%s)" % keyboard, capture.submitted.size() > 44 and not capture.effect.is_recording_active())
	var req = capture.PTTRequest.new()
	req.target = pane.get_node("txtMainUserInput")
	check("public PTT starts for empty recording check", capture.start_ptt(req) == OK)
	capture.effect.recording = null
	check("public PTT release reports no-audio error on the same indicator", capture.start_ptt(req) == ERR_INVALID_DATA and label.text == "PTT error: No audio captured")
	capture.effect.recording = recording
	# Use fresh in-memory preferences, never the owner's keys, and the real error
	# window contract so this missing-key public release cannot abort headlessly.
	var previous_ui := {"preferences": so.preferences_popup, "popup": so.errorPopup, "title": so.errorTitle, "text": so.errorText}
	var preferences = load("res://Scripts/UI/Views/PreferencesPopup.gd").new()
	var error_popup = load("res://Scripts/UI/Controls/PersistentWindow.gd").new()
	root.add_child(error_popup)
	var error_title := Label.new()
	var error_text := Label.new()
	error_popup.add_child(error_title)
	error_popup.add_child(error_text)
	so.preferences_popup = preferences
	so.errorPopup = error_popup
	so.errorTitle = error_title
	so.errorText = error_text
	var previous_provider: int = config.stt_provider
	config.stt_provider = config.STTProvider.OPENAI_WHISPER
	capture.start_ptt(req)
	var whisper_frames := PackedVector2Array()
	whisper_frames.resize(1200)
	whisper_frames.fill(Vector2(0.25, 0.25))
	capture._normalization_capture.frames = whisper_frames
	capture.start_ptt(req)
	check("public PTT missing Whisper key clears held state with a visible error", capture.ptt_state == capture.PTTState.ERROR and label.text == "PTT error: Missing OpenAI API key for Whisper service" and error_title.text == "No API Key" and capture.http_request == null)
	config.stt_provider = previous_provider
	so.preferences_popup = previous_ui.preferences
	so.errorPopup = previous_ui.popup
	so.errorTitle = previous_ui.title
	so.errorText = previous_ui.text
	preferences.free()
	error_popup.free()
	await create_timer(capture.ERROR_AUTO_CLEAR_SECONDS + 0.1).timeout
	# This fixture inherits the production buffered STT dispatch; unlike the
	# capture fixture it does not override _start_voice_service_stt or tag a scope.
	var production_ptt = load("res://test/fixtures/voice_ptt.gd").new()
	root.add_child(production_ptt)
	var target := LineEdit.new()
	production_ptt.add_child(target)
	production_ptt._field_for_filling = target
	var sends_before_ptt: int = transport.sent.size()
	production_ptt._start_voice_service_stt(capture.submitted, config)
	var generated_operation = production_ptt._voice_operation
	feature.cancel_active()
	check("buffered AudioToText PTT tags a manual operation admitted by STT while Voice Support is off", generated_operation != null and generated_operation.voice_owner == feature.MANUAL_PTT_OWNER and not generated_operation.cancelled and transport.sent.size() == sends_before_ptt + 1)
	if transport.sent.size() == sends_before_ptt + 1:
		transport.reply(_last_id(transport), {"text": "owned manual transcript"})
	check("AudioToText's admitted manual operation completes its correlated transcript", target.text == "owned manual transcript" and production_ptt._voice_operation == null)
	production_ptt.free()
	var scope = load("res://Scripts/Services/Voice/VoiceOperation.gd").new()
	scope.voice_owner = "ptt"
	var output := {}
	var before: int = transport.sent.size()
	_capture(voice, "transcribe_auto_result", [PackedByteArray([0, 1]), config, scope], output)
	feature.cancel_active()
	check("manual engine request survives feature-off cancellation", not scope.cancelled and transport.sent.size() == before + 1)
	if transport.sent.size() == before + 1:
		transport.reply(_last_id(transport), {"text": "manual transcript"})
	check("saved Core engine transcribes manual PTT while feature is off", output.get("result", {}).get("text", "") == "manual transcript")
	so.AtT = old_capture
	so.Chats = old_chat
	so.ChatList = old_histories
	config.stt_transport = old_transport
	deck.free()
	pane.free()
	capture.free()

func _deliver_binary(client, request_id: String, audio: PackedByteArray) -> void:
	var stream := PackedByteArray()
	stream.resize(16)
	stream.encode_u32(0, 777)
	var json := JSON.stringify({"cmd": "response", "topic": "voice/tts/synthesize", "params": {"request_id": request_id}}).to_utf8_buffer()
	var sizes := PackedByteArray()
	sizes.resize(8)
	sizes.encode_u32(0, json.size())
	sizes.encode_u32(4, 1)
	client._handle_binary_frame(PackedByteArray([0]) + stream + sizes + json)
	var path := "voice.wav".to_utf8_buffer()
	sizes.encode_u32(0, path.size())
	sizes.encode_u32(4, audio.size())
	client._handle_binary_frame(PackedByteArray([1]) + stream + sizes + path)
	client._handle_binary_frame(PackedByteArray([2]) + stream + audio)
	client._handle_binary_frame(PackedByteArray([3]) + stream)

func _deliver_stream_open(client, request_id: String, stream: PackedByteArray, rate := 24000) -> void:
	var id := stream.hex_encode()
	var header := {"cmd": "response", "topic": "voice/tts/stream", "params": {"request_id": request_id, "client_id": "minerva", "service_id": "voice-service"},
		"binary_framing": {"data": "raw", "completion": "stream_end", "mode": "stream", "stream": {"conversation_id": request_id, "turn_id": request_id, "stream_id": id, "format": "pcm_s16le", "sample_rate": rate, "direction": "out"}}}
	var json := JSON.stringify(header).to_utf8_buffer()
	var sizes := PackedByteArray()
	sizes.resize(8)
	sizes.encode_u32(0, json.size())
	sizes.encode_u32(4, 1)
	client._handle_binary_frame(PackedByteArray([0]) + stream + sizes + json)

func _deliver_stream_data(client, stream: PackedByteArray, sequence: int, audio: PackedByteArray) -> void:
	var seq := PackedByteArray()
	seq.resize(4)
	seq.encode_u32(0, sequence)
	client._handle_binary_frame(PackedByteArray([2]) + stream + seq + audio)

func _deliver_stream_end(client, stream: PackedByteArray) -> void:
	client._handle_binary_frame(PackedByteArray([3]) + stream)

func _stream_id(seed: int) -> PackedByteArray:
	var id := PackedByteArray()
	id.resize(16)
	id.encode_u32(0, seed)
	return id

func _run() -> void:
	if "--notification-interruption" in OS.get_cmdline_user_args():
		await _notification_interruption_contracts()
		_completed = true
		return
	var core = root.get_node("Core")
	var so = root.get_node("SingletonObject")
	_no_builtin_voice_container(so)
	await _plugin_output_contracts()
	await _notification_interruption_contracts()
	var saved := {"client": core.client, "registered": core.registered, "services": core.services.duplicate(), "voice": so.voice_client, "config": so.voice_config, "enabled": so._enabled_providers.duplicate(), "file": so.config_file, "path": so._config_file_name, "chats": so.Chats, "verbose": so.verbose_logging, "docker": so.docker_manager, "delivery": so.speech_delivery}
	so.verbose_logging = false
	so.config_file = ConfigFile.new()
	so._config_file_name = ProjectSettings.globalize_path("user://minerva-t8-voice.cfg")
	var transport = load("res://test/fixtures/core_lifecycle_client.gd").new()
	root.add_child(transport)
	core.client = transport
	core.registered = true
	var voice = load("res://test/fixtures/voice_outcome_client.gd").new()
	so.voice_client = voice
	var config = load("res://Scripts/Services/Voice/VoiceConfig.gd").new()
	so.voice_config = config
	var voice_notices: Array[String] = []
	so.speech_delivery = load("res://Scripts/Services/Voice/SpeechDelivery.gd").new(
		load("res://Scripts/Services/Voice/SpeechLog.gd").new(ProjectSettings.globalize_path("user://voice-contract-log")),
		so.plugin_audio_devices, voice, so._new_speech_player, func(voice_notice: String) -> void: voice_notices.append(voice_notice), func(_delivery) -> void: pass)
	var scope_script = load("res://Scripts/Services/Voice/VoiceOperation.gd")
	var voice_feature = load("res://Scripts/Services/Voice/VoiceFeatureControl.gd")
	var selection = load("res://Scripts/Services/Voice/VoiceSelection.gd")
	var bytes := PackedByteArray([0, 1, 2, 3])
	var owned_scope = scope_script.new()
	check("Voice Support operation is admitted while the feature is enabled", voice_feature.admit(owned_scope).success and owned_scope.voice_owner == "turnrock")
	var openai_scope = scope_script.new()
	openai_scope.voice_owner = "openai"
	voice_feature.register_operation(openai_scope)
	voice_feature.set_enabled(false)
	voice_feature.cancel_active()
	var sends_while_disabled: int = transport.sent.size()
	var disabled_stt: Dictionary = await voice.transcribe_auto_result(bytes, config, scope_script.new())
	var disabled_tts: Dictionary = await voice.synthesize_result("disabled", "", "kokoro", scope_script.new())
	var disabled_stream: Dictionary = voice.begin_transcription_stream(config, scope_script.new())
	check("disabled hands-free entrypoints fail before Core and never invoke Whisper fallback", disabled_stt.error_code == voice_feature.DISABLED_CODE and disabled_tts.error_code == voice_feature.DISABLED_CODE and disabled_stream.error_code == voice_feature.DISABLED_CODE and transport.sent.size() == sends_while_disabled and voice.whisper_calls == 0)
	check("deactivation cancels pinned TurnRock work without cancelling OpenAI work", owned_scope.cancelled and not openai_scope.cancelled)
	await _manual_ptt_without_detector(so, voice, transport, config, voice_feature)
	voice_feature.set_enabled(true)
	_voice_indicator_sequence(so, transport, config, voice_feature)
	var output := {}
	_capture(voice, "transcribe_auto_result", [bytes, config], output)
	transport.reply(_last_id(transport), {"text": ""})
	check("successful STT silence stays successful without paid fallback", output.result.success and output.result.text == "" and voice.whisper_calls == 0)
	var ptt = load("res://test/fixtures/voice_ptt.gd").new()
	root.add_child(ptt)
	var target := LineEdit.new()
	ptt.add_child(target)
	target.text = "keep existing text"
	ptt._field_for_filling = target
	ptt._start_voice_service_stt(bytes, config)
	transport.reply(_last_id(transport), {"text": ""})
	check("PTT silence returns READY without changing target text", ptt.ptt_state == ptt.PTTState.READY and target.text == "keep existing text" and voice.whisper_calls == 0)
	var capture = load("res://test/fixtures/voice_audio_capture.gd").new()
	root.add_child(capture)
	capture.file_path = "user://voice-audio-conversion-test.wav"
	var native_recording := AudioStreamWAV.new()
	native_recording.format = AudioStreamWAV.FORMAT_16_BITS
	var native_rate := int(AudioServer.get_mix_rate())
	native_recording.mix_rate = native_rate
	native_recording.stereo = true
	var native_pcm := PackedByteArray()
	var native_frames := roundi(native_rate * 0.1)
	native_pcm.resize(native_frames * 4)
	var normalization_frames := PackedVector2Array()
	normalization_frames.resize(native_frames)
	for sample_index in range(native_frames):
		var sample := roundi(12000.0 * sin(TAU * 1000.0 * sample_index / native_rate))
		native_pcm.encode_s16(sample_index * 4, sample)
		native_pcm.encode_s16(sample_index * 4 + 2, sample)
		normalization_frames[sample_index] = Vector2(sample / 32768.0, sample / 32768.0)
	native_recording.data = native_pcm
	capture.effect = capture.CaptureEffect.new(native_recording)
	capture._normalization_capture = capture.NormalizationCapture.new()
	var capture_target := LineEdit.new()
	capture.add_child(capture_target)
	var capture_req = capture.PTTRequest.new()
	capture_req.target = capture_target
	capture.start_ptt(capture_req)
	# Most audio is processed during LISTENING; the final sub-256 fragment is drained on Stop.
	capture._normalization_capture.frames = normalization_frames.slice(0, normalization_frames.size() - 100)
	capture._drain_normalization_capture()
	capture._normalization_capture.frames = normalization_frames.slice(normalization_frames.size() - 100)
	capture.start_ptt(capture_req)
	check("both public PTT presses preserve capture through canonical 16 kHz mono dispatch", capture.submitted.size() == 3244 and capture.submitted.slice(0, 4).get_string_from_ascii() == "RIFF" and capture.submitted.decode_u16(22) == 1 and capture.submitted.decode_u32(24) == 16000 and capture.submitted.decode_u32(40) == 3200)
	capture._normalization_capture.frames = normalization_frames
	capture._cancel_voice_transcription()
	capture.start_ptt(capture_req)
	check("cancelled capture cannot leak buffered samples into the next PTT", capture._normalized_pcm.is_empty() and capture._normalization_capture.get_frames_available() == 0)
	var submitted_before_overflow: PackedByteArray = capture.submitted
	capture._normalized_pcm.resize(capture.MAX_NORMALIZED_CAPTURE_BYTES)
	capture._normalization_capture.frames = normalization_frames
	capture._drain_normalization_capture()
	capture.start_ptt(capture_req)
	check("capture overflow fails visibly without submitting partial audio", capture.ptt_state == capture.PTTState.ERROR and capture.submitted == submitted_before_overflow)
	capture.start_ptt(capture_req)
	capture._normalization_capture.frames = normalization_frames
	capture._normalization_capture.discarded += 1
	capture.start_ptt(capture_req)
	check("capture ring loss fails visibly without submitting partial audio", capture.ptt_state == capture.PTTState.ERROR and capture.submitted == submitted_before_overflow)
	voice_feature.set_enabled(true)
	config.stt_provider = config.STTProvider.VOICE_SERVICE
	capture.start_ptt(capture_req)
	capture.deactivate_turnrock_voice()
	var manual_core_capture_survived: bool = capture.effect.is_recording_active()
	capture._StopConverting()
	config.stt_provider = config.STTProvider.OPENAI_WHISPER
	capture.start_ptt(capture_req)
	capture.deactivate_turnrock_voice()
	check("deactivation preserves manual Core and OpenAI capture", manual_core_capture_survived and capture.effect.is_recording_active())
	capture._StopConverting()
	config.stt_provider = config.STTProvider.VOICE_SERVICE
	capture.free()
	var completed_text: Array[String] = []
	ptt.transcription_completed.connect(func(text: String): completed_text.append(text))
	ptt._start_voice_service_stt(bytes, config)
	var stopped_ptt_id := _last_id(transport)
	ptt._StopConverting()
	var next_target := LineEdit.new()
	ptt.add_child(next_target)
	var req = ptt.PTTRequest.new()
	req.target = next_target
	ptt.start_ptt(req)
	ptt._start_voice_service_stt(bytes, config)
	var current_ptt_id := _last_id(transport)
	transport.reply(stopped_ptt_id, {"text": "stale words"})
	check("stopped PTT cannot insert into a replacement target or complete it", next_target.text.is_empty() and completed_text.is_empty() and ptt.ptt_state == ptt.PTTState.TRANSCRIBING and not transport._pending_requests.has(stopped_ptt_id))
	transport.reply(current_ptt_id, {"text": "current words"})
	check("replacement PTT completes only its own target", next_target.text == "current words" and completed_text == ["current words"] and target.text == "keep existing text")
	ptt._start_voice_service_stt(bytes, config)
	next_target.free()
	transport.reply(_last_id(transport), {"text": "no live target"})
	check("freed PTT target does not prevent terminal cleanup", ptt._voice_operation == null and ptt.ptt_state == ptt.PTTState.READY and completed_text == ["current words", "no live target"])
	ptt._start_voice_service_stt(bytes, config)
	ptt.free()
	check("PTT teardown cancels its pending Core request", transport._pending_requests.is_empty())
	output.clear()
	_capture(voice, "transcribe_auto_result", [bytes, config], output)
	transport.reply(_last_id(transport), {"error": "backend failed"})
	check("configured Whisper fallback attributes the exact Core failure", output.result.success and output.result.text == "fallback" and output.result.fallback_from == "core_error" and voice.whisper_calls == 1)
	output.clear()
	var stt_scope = scope_script.new()
	_capture(voice, "transcribe_auto_result", [bytes, config, stt_scope], output)
	stt_scope.cancel()
	check("cancelled STT keeps its operation identity and never invokes fallback", output.result.error_code == "cancelled" and not stt_scope.diagnostic_id.is_empty() and voice.whisper_calls == 1)
	output.clear()
	_capture(voice, "get_status_result", [], output)
	transport.reply(_last_id(transport), {})
	check("empty status object is a valid result", output.result.success and output.result.status.is_empty())
	output.clear()
	_capture(voice, "synthesize_result", ["binary only"], output)
	_deliver_binary(transport, _last_id(transport), bytes)
	check("binary-only TTS returns immediately with owned audio", output.result.success and output.result.audio == bytes and transport._pending_requests.is_empty() and transport._voice_streams.is_empty())
	var busy_scope = scope_script.new()
	output.clear()
	_capture(voice, "synthesize_result", ["pending", "", "kokoro", busy_scope], output)
	var sends_before: int = transport.sent.size()
	var busy_result: Dictionary = await voice.transcribe_auto_result(bytes, config, busy_scope)
	check("busy operation cannot send or trigger paid fallback", busy_result.error_code == "operation_busy" and transport.sent.size() == sends_before and voice.whisper_calls == 1)
	busy_scope.cancel()

	var mcp_chat = load("res://test/fixtures/voice_speech_pane.gd").new()
	root.add_child(mcp_chat)
	var previous_mcp_chat = so.Chats
	so.Chats = mcp_chat
	var server = so.get_mcp_manager().minerva_server
	server.policy_engine = load("res://test/helpers/hosted_policy_fixture.gd").new()
	output.clear()
	_capture(server, "execute_tool_for_http", ["minerva_speak", {"text": "bad audio"}], output)
	var bad_audio_operation = mcp_chat.get_children().filter(func(child: Node) -> bool: return child is AudioStreamPlayer).back().get_meta("speech_operation")
	check("MCP admits synthesis without waiting for Core audio", output.result.delivery == "playing" and not bad_audio_operation.done)
	transport.reply(_last_id(transport), {"audio_base64": Marshalls.raw_to_base64(PackedByteArray([1, 2]))})
	check("MCP refuses undecodable audio before starting playback", bad_audio_operation.done and bad_audio_operation.completion_outcome.error_code == "invalid_audio" and not bad_audio_operation.playback_started)
	output.clear()
	_capture(server, "execute_tool_for_http", ["minerva_list_voices", {"backend": "kokoro"}], output)
	transport.reply(_last_id(transport), {"voices": []})
	check("production MCP preserves successful empty inventory", output.result.success and output.result.count == 0)
	output.clear()
	_capture(server, "execute_tool_for_http", ["minerva_list_voices", {"backend": "kokoro"}], output)
	transport.reply(_last_id(transport), {"error": "inventory offline"})
	so.Chats = previous_mcp_chat
	mcp_chat.free()
	check("production MCP preserves discovery failure", not output.result.success and output.result.has("error_code"))
	check("failed refresh does not replace successful inventory cache", voice._voice_inventories.has("kokoro") and voice._voice_inventories.kokoro.is_empty())
	config.voice_name = "Stable Voice"
	config.voice_id = "old-id"
	config.tts_backend = "qwen3-base"
	output.clear()
	_capture(voice, "synthesize_auto_result", ["test", config], output)
	check("different filtered inventory does not declare a saved voice missing", transport.sent.back().params.data.voice_id == "Stable Voice" and output.is_empty())
	transport.reply(_last_id(transport), {"audio_base64": Marshalls.raw_to_base64(bytes)})
	check("legacy synthesis preserves exact name/backend without extra discovery", output.result.success and output.result.metadata_mode == "legacy")
	var advertised := {"id": "new-id", "name": "Stable Voice", "backend_family": "qwen", "available_backends": ["qwen3-base"], "voice_type": "cloned", "latency_class": "quality", "quality_class": "high", "capabilities": ["clone"]}
	output.clear()
	_capture(voice, "list_voices_result", ["qwen3-base"], output)
	transport.reply(_last_id(transport), {"voices": [advertised]})
	check("metadata remains discoverable without guessed backend names", output.result.voices[0] == advertised and selection.describe(advertised).contains("quality_class"))
	check("saved stable name matches changed ephemeral ID", selection.resolve([advertised], config.voice_name, config.voice_id, config.tts_backend).success)
	check("duplicate saved names refuse ambiguous selection", selection.resolve([advertised, advertised.duplicate()], config.voice_name, config.voice_id, config.tts_backend).error_code == "voice_ambiguous")
	check("known unsupported backend refuses instead of substitution", selection.resolve([advertised], config.voice_name, config.voice_id, "kokoro").error_code == "voice_backend_unavailable")
	output.clear()
	_capture(voice, "list_voices_result", [""], output)
	transport.reply(_last_id(transport), {"voices": [advertised]})
	check("unfiltered inventory validates explicit backend calls", voice._check_known_voice("Stable Voice", "kokoro").error_code == "voice_backend_unavailable")
	var stale := {}
	var fresh := {}
	_capture(voice, "list_voices_result", ["qwen3-base"], stale)
	var stale_id := _last_id(transport)
	_capture(voice, "list_voices_result", ["qwen3-base"], fresh)
	transport.reply(_last_id(transport), {"voices": []})
	transport.reply(stale_id, {"voices": [advertised]})
	check("older same-filter reply cannot overwrite a newer cache", voice._voice_inventories["qwen3-base"].is_empty() and voice._inventory_for("qwen3-base").voices.is_empty())
	var option := OptionButton.new()
	var original_name: String = config.voice_name
	var config_before_placeholder: String = so.config_file.encode_to_text()
	selection.populate(option, [{"id": "other", "name": "Other"}], config)
	check("missing saved voice is an unavailable placeholder without config writes", option.get_item_text(option.selected).contains("Unavailable") and config.voice_name == original_name and so.config_file.encode_to_text() == config_before_placeholder)
	selection.populate(option, [], config)
	check("valid empty list retains saved identity", option.disabled and config.voice_name == original_name)
	selection.populate(option, [advertised], config)
	check("unambiguous identity refresh selects without rewriting ID", option.selected == 0 and config.voice_id == "old-id")
	option.clear()
	option.add_item("known")
	selection.show_saved_option(option, "custom-backend", {"known": 0})
	check("unknown legacy backend remains visible", option.get_item_text(option.selected).contains("custom-backend"))
	option.free()

	var prefs = load("res://Scripts/UI/Views/PreferencesPopup.gd").new()
	voice_feature.set_enabled(false)
	prefs._apply_staged_voice_enabled()
	check("Save before deferred Voice UI cannot overwrite saved disabled state", not voice_feature.is_enabled())
	voice_feature.set_enabled(true)
	prefs._stage_voice_enabled(false)
	check("voice enablement remains unchanged until Preferences Save applies it", voice_feature.is_enabled())
	prefs._stage_voice_enabled(true)
	prefs._voice_selector = OptionButton.new()
	prefs._tts_backend_option = OptionButton.new()
	prefs._voice_status_label = Label.new()
	prefs._voice_refresh_btn = Button.new()
	var ms_water := {"id": "ms-water", "name": "Ms Water", "available_backends": ["voxcpm2"], "default_backend": "voxcpm2"}
	var kokoro_voice := {"id": "kokoro-voice", "name": "Kokoro Voice", "available_backends": ["kokoro"], "default_backend": "kokoro"}
	var student_voice := {"id": "student-voice", "name": "Student Voice", "backend_family": "voxcpm2"}
	var legacy_voice := {"id": "legacy-voice", "name": "Legacy Voice"}
	config.tts_backend = "kokoro"
	config.voice_name = "Kokoro Voice"
	config.voice_id = "kokoro-voice"
	var tabs := TabContainer.new()
	tabs.add_child(Control.new())
	prefs._voice_tab = MarginContainer.new()
	tabs.add_child(prefs._voice_tab)
	root.add_child(tabs)
	prefs.visible = true
	prefs._voice_tab.visibility_changed.connect(prefs._load_voice_inventory_if_visible)
	var sends_before_tab: int = transport.sent.size()
	tabs.current_tab = 1
	await process_frame
	var automatic_request: bool = transport.sent.size() == sends_before_tab + 1 \
		and transport.sent.back().topic == "voice/voices/list" and not transport.sent.back().params.data.has("backend")
	if automatic_request:
		transport.reply(_last_id(transport), {"voices": [ms_water, kokoro_voice, student_voice, legacy_voice]})
	var tts_options: Array[String] = []
	for index: int in prefs._tts_backend_option.item_count:
		tts_options.append(prefs._tts_backend_option.get_item_text(index))
	var kokoro_only: bool = prefs._voice_selector.item_count == 2 \
		and prefs._voice_selector.get_item_metadata(0) == kokoro_voice \
		and prefs._voice_selector.get_item_metadata(1) == legacy_voice
	var vox_only := false
	if tts_options == ["All", "kokoro", "voxcpm2"]:
		prefs._on_tts_backend_changed(2)
		vox_only = prefs._voice_selector.item_count == 4 \
			and prefs._voice_selector.get_item_metadata(0) == ms_water \
			and prefs._voice_selector.get_item_metadata(1) == student_voice \
			and prefs._voice_selector.get_item_metadata(2) == legacy_voice \
			and prefs._voice_selector.is_item_disabled(3)
		if vox_only:
			prefs._on_voice_selected(0)
	check("showing Voice loads the catalog and switching backends filters the selectable voices",
		automatic_request and kokoro_only and vox_only
		and config.voice_id == "ms-water" and so.config_file.get_value("Voice", "voice_name") == "Ms Water"
		and config.tts_backend == "voxcpm2" and so.config_file.get_value("Voice", "tts_backend") == "voxcpm2"
		and transport.sent.size() == sends_before_tab + 1)
	tabs.free()
	prefs._voice_tab = null
	config.voice_name = original_name
	prefs._on_voice_refresh_pressed()
	var older_id := _last_id(transport)
	config.tts_backend = "kokoro"
	prefs._on_voice_refresh_pressed()
	var newer_id := _last_id(transport)
	transport.reply(newer_id, {"voices": []})
	transport.reply(older_id, {"voices": [advertised]})
	check("stale refresh cannot repaint a newer inventory", prefs._voices_cache.is_empty() and prefs._voice_selector.disabled and config.voice_name == original_name)
	config.tts_backend = "qwen3-base"
	config.voice_id = "new-id"
	config.voice_name = original_name
	config.save()
	prefs._voice_selector.free()
	prefs._tts_backend_option.free()
	prefs._voice_status_label.free()
	prefs._voice_refresh_btn.free()
	prefs.free()
	transport.close_connection("inventory reset")
	check("inventory cache is invalidated by connection lifetime", voice._voice_inventories.is_empty())
	transport._connected = true
	core.registered = true

	var model_fixture: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://test/fixtures/model_chat_registration.json"))
	var model_service = load("res://Scripts/Services/Providers/Core/scripts/service.gd").new(model_fixture.params)
	core.services.assign([model_service])
	so._enabled_providers[so.API_PROVIDER.TURNROCK] = false
	var summary: Dictionary = await voice.summarize_for_speech_result("user", "answer".repeat(100), model_service.actions[0].name)
	check("disabled chat summaries fall back with per-call reason", summary.success and summary.text.length() == 200 and summary.fallback_reason == "provider_disabled")
	output.clear()
	_capture(voice, "synthesize_result", ["voice stays enabled", "", "kokoro"], output)
	transport.reply(_last_id(transport), {"audio_base64": Marshalls.raw_to_base64(bytes)})
	check("disabled chat provider does not disable TTS", output.result.success)
	so._enabled_providers[so.API_PROVIDER.TURNROCK] = true
	config.summary_model = model_service.actions[0].name
	config.speak_mode = config.SpeakMode.SUMMARIZE
	var pane = load("res://test/fixtures/voice_speech_pane.gd").new()
	root.add_child(pane)
	var player := AudioStreamPlayer.new()
	pane.add_child(player)
	pane._tts_player = player
	var gateway = load("res://test/fixtures/voice_gateway_capture.gd").new()
	pane.add_child(gateway)
	pane._voice_gateway = gateway
	var voice_service = load("res://Scripts/Services/Providers/Core/scripts/service.gd").new({"client_id": "voice-service", "name": "Voice Service", "actions": [{"name": "Voice TTS Stream", "topic": "voice/tts/stream"}]})
	core.services.assign([model_service, voice_service])
	config.speak_mode = config.SpeakMode.FULL
	voice_feature.set_enabled(false)
	var sends_before_disabled_speech: int = transport.sent.size()
	pane._voice_speak_response("disabled speech")
	check("disabled speech is rejected before summary or synthesis", transport.sent.size() == sends_before_disabled_speech and not pane._tts_busy)
	voice_feature.set_enabled(true)
	var pending_openai = scope_script.new()
	pending_openai.voice_owner = "openai"
	pane._gateway_transcriptions.append(pending_openai)
	var openai_gateway_generation: int = pane._gateway_generation
	pane._voice_speak_response("turnrock teardown")
	var teardown_request_id: String = _last_id(transport)
	pane._voice_utterance_queue.append("must not restart")
	var queue_empty_on_cancel := {"value": false}
	pane._speech_operation.finished.connect(func(_outcome: Dictionary): queue_empty_on_cancel.value = pane._voice_utterance_queue.is_empty(), CONNECT_ONE_SHOT)
	voice_feature.set_enabled(false)
	pane.deactivate_turnrock_voice()
	voice_feature.cancel_active()
	var teardown_stream_id := _stream_id(899)
	var sends_before_teardown_open: int = transport.sent.size()
	_deliver_stream_open(transport, teardown_request_id, teardown_stream_id)
	pane._handle_gateway_transcription_outcome(pending_openai, {"success": true, "text": "openai survives"}, openai_gateway_generation)
	check("deactivation clears queues, cancels late TurnRock producer and preserves pending OpenAI outcome", queue_empty_on_cancel.value and not pending_openai.cancelled and pane.sent_utterances == ["openai survives"] and not transport._pending_requests.has(teardown_request_id) and transport.sent.size() == sends_before_teardown_open + 1 and transport.sent.back().topic == "stream/cancel" and transport.sent.back().params.request_id == teardown_request_id and transport.sent.back().params.data.stream_id == teardown_stream_id.hex_encode())
	pane.sent_utterances.clear()
	pane._voice_llm_busy = false
	pane._gateway_transcriptions.erase(pending_openai)
	voice_feature.set_enabled(true)
	gateway.starts = 0
	gateway.finishes = 0
	gateway.transcription_cancels = 0
	pane.released = 0
	var inline_frame_id := _stream_id(900)
	transport.on_send = func(message: Dictionary):
		if message.topic == "voice/tts/stream":
			_deliver_stream_open(transport, message.params.request_id, inline_frame_id)
			var inline_pcm := PackedByteArray()
			inline_pcm.resize(9600)
			_deliver_stream_data(transport, inline_frame_id, 0, inline_pcm)
	pane._voice_speak_response("inline stream response")
	transport.on_send = Callable()
	check("stream handlers own synchronous OPEN and first chunk during send", player.playing and pane._tts_busy and gateway.starts == 1)
	pane.cancel_tts()
	check("synchronous stream remains immediately cancellable", not pane._tts_busy and gateway.finishes == 1)
	gateway.starts = 0
	gateway.finishes = 0

	pane._voice_speak_response("stream cancellation")
	var streaming_id := _last_id(transport)
	var streaming_frame_id := _stream_id(901)
	_deliver_stream_open(transport, streaming_id, streaming_frame_id)
	var active_pcm := PackedByteArray()
	active_pcm.resize(9600)
	_deliver_stream_data(transport, streaming_frame_id, 0, active_pcm)
	pane._voice_utterance_queue.append("must not restart")
	var pending_gateway_scope = scope_script.new()
	pane._gateway_transcriptions.append(pending_gateway_scope)
	var gateway_generation_before_stop: int = pane._gateway_generation
	var queue_empty_at_finish := {"value": false}
	pane._speech_operation.finished.connect(func(_outcome: Dictionary): queue_empty_at_finish.value = pane._voice_utterance_queue.is_empty())
	pane._update_stop_button()
	check("actual Stop button stays enabled throughout streamed playback", player.playing and pane._tts_busy and gateway.starts == 1 and not pane.audio_stop_1.disabled)
	pane._on_audio_stop_1_pressed()
	check("actual Stop handler clears queue and pending voice work before owned cancellation", queue_empty_at_finish.value and pane._voice_utterance_queue.is_empty() and pending_gateway_scope.cancelled and pane._gateway_transcriptions.is_empty() and pane._gateway_generation == gateway_generation_before_stop + 1 and gateway.transcription_cancels == 1 and not player.playing and not pane._tts_busy and gateway.finishes == 1 and transport.sent.back().topic == "stream/cancel" and transport.sent.back().params.request_id == streaming_id and pane.audio_stop_1.disabled)
	gateway.starts = 0
	gateway.finishes = 0

	pane._voice_speak_response("natural stream completion")
	var natural_id := _last_id(transport)
	var natural_frame_id := _stream_id(903)
	_deliver_stream_open(transport, natural_id, natural_frame_id)
	var short_pcm := PackedByteArray()
	short_pcm.resize(960)
	_deliver_stream_data(transport, natural_frame_id, 0, short_pcm)
	_deliver_stream_end(transport, natural_frame_id)
	var busy_after_input_end: bool = pane._tts_busy
	var natural_deadline := Time.get_ticks_msec() + 2000
	while pane._tts_busy and Time.get_ticks_msec() < natural_deadline:
		await process_frame
	check("stream END drains playback before exact-once gateway finish", busy_after_input_end and not pane._tts_busy and gateway.starts == 1 and gateway.finishes == 1)
	gateway.starts = 0
	gateway.finishes = 0

	pane._voice_speak_response("stalled voice engine")
	var stalled_id: String = _last_id(transport)
	var stalled_frame_id := _stream_id(906)
	var stall_started_ms := Time.get_ticks_msec()
	_deliver_stream_open(transport, stalled_id, stalled_frame_id)
	var stalled_operation = pane._speech_operation
	while pane._tts_busy and Time.get_ticks_msec() - stall_started_ms < 23000:
		await process_frame
	check("opened synthesis without PCM fails visibly at bounded deadline", not pane._tts_busy and stalled_operation.done and stalled_operation.completion_outcome.error_code == "voice_engine_stalled" and str(stalled_operation.completion_outcome.error_message).contains("Voice engine stalled") and Time.get_ticks_msec() - stall_started_ms >= 20000)
	check("voice stall reaches copyable error notification", voice_notices.any(func(voice_notice: String) -> bool: return voice_notice.contains("Voice engine stalled")))
	check("stalled producer cancelled and output released", not player.playing and transport.sent.back().topic == "stream/cancel" and transport.sent.back().params.request_id == stalled_id)
	gateway.starts = 0
	gateway.finishes = 0

	pane._voice_speak_response("error after playable audio")
	var played_error_id := _last_id(transport)
	var played_error_frame_id := _stream_id(904)
	_deliver_stream_open(transport, played_error_id, played_error_frame_id)
	_deliver_stream_data(transport, played_error_frame_id, 0, active_pcm)
	var sends_before_played_error: int = transport.sent.size()
	transport._handle_message({"cmd": "error", "topic": "voice/tts/stream", "params": {"request_id": played_error_id, "msg_id": played_error_frame_id.hex_encode(), "error_code": "UNKNOWN_TOPIC", "error": "late"}})
	check("explicit unsupported after playable audio fails without replay", transport.sent.size() == sends_before_played_error + 1 and not pane._tts_busy and gateway.starts == 1 and gateway.finishes == 1 and transport.sent.back().topic == "stream/cancel")
	gateway.starts = 0
	gateway.finishes = 0

	pane._voice_speak_response("player disappears")
	var missing_player_id := _last_id(transport)
	var missing_player_frame_id := _stream_id(905)
	_deliver_stream_open(transport, missing_player_id, missing_player_frame_id)
	player.free()
	_deliver_stream_data(transport, missing_player_frame_id, 0, active_pcm)
	check("player loss during prebuffer cancels upstream and finishes visibly", not pane._tts_busy and gateway.starts == 0 and gateway.finishes == 1 and transport.sent.back().topic == "stream/cancel")
	player = AudioStreamPlayer.new()
	pane.add_child(player)
	pane._tts_player = player
	gateway.starts = 0
	gateway.finishes = 0

	pane._voice_speak_response("unsupported stream fallback")
	var unsupported_id := _last_id(transport)
	transport._handle_message({"cmd": "error", "topic": "voice/tts/stream", "params": {"request_id": unsupported_id, "error_code": "UNKNOWN_TOPIC", "error": "unsupported"}})
	var fallback_id := _last_id(transport)
	var fallback_pcm := PackedByteArray()
	fallback_pcm.resize(32000)
	_deliver_binary(transport, fallback_id, fallback_pcm)
	check("explicit pre-audio unsupported stream falls back once to one-shot", fallback_id != unsupported_id and player.playing and gateway.starts == 1)
	pane.cancel_tts()
	check("fallback playback retains exact-once gateway cleanup", gateway.finishes == 1 and not pane._tts_busy)

	var sends_before_failure: int = transport.sent.size()
	pane._voice_speak_response("stream contract failure")
	var failed_stream_id := _last_id(transport)
	transport._handle_message({"cmd": "error", "topic": "voice/tts/stream", "params": {"request_id": failed_stream_id, "error_code": "STREAM_CONTRACT_VIOLATION", "error": "invalid"}})
	check("stream contract failure before audio is visible and never replayed", transport.sent.size() == sends_before_failure + 1 and not pane._tts_busy and gateway.finishes == 2)

	pane._voice_speak_response("cancel before stream open")
	var preopen_id := _last_id(transport)
	var preopen_request = transport._pending_requests[preopen_id]
	pane.cancel_tts()
	check("pre-OPEN cancel returns caller and detaches adapter signals immediately", preopen_request.caller_result.get("error_code") == "cancelled" and preopen_request.stream_opened.get_connections().is_empty() and preopen_request.stream_chunk.get_connections().is_empty() and preopen_request.stream_ended.get_connections().is_empty())
	var sends_before_late_open: int = transport.sent.size()
	var late_frame_id := _stream_id(902)
	_deliver_stream_open(transport, preopen_id, late_frame_id)
	check("cancel before OPEN ends UI immediately then cancels late producer", not pane._tts_busy and gateway.finishes == 3 and transport.sent.size() == sends_before_late_open + 1 and transport.sent.back().topic == "stream/cancel" and transport.sent.back().params.request_id == preopen_id)
	core.services.assign([model_service])
	gateway.starts = 0
	gateway.finishes = 0
	pane.released = 0
	config.speak_mode = config.SpeakMode.SUMMARIZE
	pane._on_gateway_transcription_ready(bytes)
	var stopped_gateway_id := _last_id(transport)
	pane._on_gateway_transcription_ready(bytes)
	var second_gateway_id := _last_id(transport)
	pane._voice_utterance_queue.append("old queued utterance")
	output.clear()
	_capture(voice, "synthesize_result", ["independent"], output)
	var independent_id := _last_id(transport)
	pane.stop_voice_gateway()
	transport.reply(stopped_gateway_id, {"text": "stale gateway"})
	transport.reply(second_gateway_id, {"text": "another stale gateway"})
	check("gateway stop cancels all owned transcripts and queued effects only", pane._gateway_transcriptions.is_empty() and pane._voice_utterance_queue.is_empty() and pane.sent_utterances.is_empty() and transport._pending_requests.size() == 1 and transport._pending_requests.has(independent_id))
	transport.reply(independent_id, {"audio_base64": Marshalls.raw_to_base64(bytes)})
	var docker_probe := DockerAdmissionProbe.new()
	so.docker_manager = docker_probe
	var starts_before_engagement: int = gateway.start_calls
	pane._on_engagement_toggle_changed(true)
	check("always-listening starts Voice Support without Docker admission", config.always_listening and gateway.start_calls == starts_before_engagement + 1 and docker_probe.calls == 0)
	pane.stop_voice_gateway()
	var starts_before_auto: int = gateway.start_calls
	pane._auto_start_voice()
	check("saved always-listening auto-start uses Voice Support directly", gateway.start_calls == starts_before_auto + 1 and docker_probe.calls == 0)
	so.docker_manager = saved.docker
	pane._on_gateway_transcription_ready(bytes)
	transport.reply(_last_id(transport), {"text": "fresh gateway"})
	check("gateway restart admits a fresh transcript", pane.sent_utterances == ["fresh gateway"] and output.result.success)
	pane._voice_llm_busy = false
	pane._voice_speak_response("first speech", "user")
	var initial_operation = pane._speech_operation
	check("summary uses shared options and explicit output/context limits", transport.sent.back().params.data.max_tokens == config.summary_max_tokens and transport.sent.back().params.data.options.num_ctx == 4000)
	var old_summary_id := _last_id(transport)
	pane.cancel_tts()
	check("cancel during summary immediately releases request, busy and gateway", not pane._tts_busy and transport._pending_requests.is_empty() and gateway.finishes == 1 and pane.released == 1)
	check("terminal operation releases its bound completion callback", initial_operation.finished.get_connections().is_empty())
	var before_sends: int = transport.sent.size()
	transport.reply(old_summary_id, {"choices": [{"message": {"content": "late"}}]})
	check("late summary cannot start synthesis", transport.sent.size() == before_sends)
	config.speak_mode = config.SpeakMode.FULL
	pane._voice_speak_response("old synth")
	var old_synth_id := _last_id(transport)
	output.clear()
	_capture(voice, "synthesize_result", ["unrelated preview", "", "kokoro"], output)
	var preview_id := _last_id(transport)
	pane._voice_speak_response("replacement")
	var replacement_id := _last_id(transport)
	check("replacement starts promptly and preserves unrelated shared-client request", pane._tts_busy and not transport._pending_requests.has(old_synth_id) and transport._pending_requests.has(preview_id) and transport._pending_requests.has(replacement_id))
	transport.reply(old_synth_id, {"audio_base64": Marshalls.raw_to_base64(bytes)})
	check("late replaced synthesis cannot clear new busy state", pane._tts_busy and gateway.finishes == 2)
	transport.reply(preview_id, {"audio_base64": Marshalls.raw_to_base64(bytes)})
	check("unrelated preview completes independently", output.result.success and pane._tts_busy)
	var pcm := PackedByteArray()
	pcm.resize(32000)
	transport.reply(replacement_id, {"audio_base64": Marshalls.raw_to_base64(pcm)})
	check("actual player begins owned playback", player.playing and pane._tts_busy and gateway.starts == 1 and player.finished.get_connections().size() == 1)
	pane.cancel_tts()
	check("actual AudioStreamPlayer.stop releases busy without finished signal", not player.playing and not pane._tts_busy and player.finished.get_connections().is_empty() and gateway.finishes == 3)
	pane.cancel_tts()
	player.finished.emit()
	check("duplicate stop or late finished cannot double-release", gateway.finishes == 3 and pane.released == 3)
	pane._voice_speak_response("natural completion")
	transport.reply(_last_id(transport), {"audio_base64": Marshalls.raw_to_base64(pcm)})
	player.finished.emit()
	check("natural playback finishes exactly once", not pane._tts_busy and gateway.finishes == 4 and pane.released == 4 and player.finished.get_connections().is_empty())
	var message := Control.new()
	pane.add_child(message)
	var closed_chat = load("res://Scripts/Models/ChatHistory.gd").new(null)
	closed_chat.Deleted = true
	var history_item_script = load("res://Scripts/Models/ChatHistoryItem.gd")
	var closed_reply = history_item_script.new(history_item_script.PartType.TEXT,
		history_item_script.ChatRole.MODEL, "Reply after closing an ordinary tab", true)
	pane._speak_chat_reply(closed_chat, closed_reply, "", message, -1, {}, false)
	var closed_chat_spoke: bool = pane._tts_busy
	if is_instance_valid(pane.last_status):
		pane.last_status.free()
	pane.cancel_tts()
	check("a closed ordinary chat speaks and its deleted status cannot interrupt cleanup",
		closed_chat_spoke and not pane._tts_busy and gateway.finishes == 5 and pane.released == 5
		and transport._pending_requests.is_empty())
	pane._voice_speak_response("teardown")
	pane._on_gateway_transcription_ready(bytes)
	pane._voice_utterance_queue.append("must not send")
	root.remove_child(pane)
	check("pane teardown cancels request without advancing queued speech", transport._pending_requests.is_empty() and gateway.finishes == 6 and pane.released == 5 and not pane._tts_busy)
	so.Chats = pane
	output.clear()
	_capture(server, "execute_tool_for_http", ["minerva_speak", {"text": "pane reload"}], output)
	var reloading_speak_id := _last_id(transport)
	var reloading_operation = pane.get_children().filter(func(child: Node) -> bool: return child is AudioStreamPlayer).back().get_meta("speech_operation")
	check("MCP pane-reload request returns live admission before Core reply", output.result.delivery == "playing" and not reloading_operation.done)
	pane.free()
	transport.reply(reloading_speak_id, {"audio_base64": Marshalls.raw_to_base64(bytes)})
	check("MCP completion after pane deletion refuses unavailable playback", reloading_operation.done and reloading_operation.completion_outcome.error_code == "no_audio_player")
	var pending_player := AudioStreamPlayer.new()
	root.add_child(pending_player)
	var pending_speech = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	output.clear()
	_capture(voice, "synthesize_auto_playback_result", ["lost player", config, pending_speech, pending_player], output)
	var pending_speech_id := _last_id(transport)
	pending_player.free()
	transport.reply(pending_speech_id, {"audio_base64": Marshalls.raw_to_base64(bytes)})
	check("one-shot client refuses a player freed during synthesis without typed-call errors", pending_speech.done and output.result.error_code == "no_audio_player")

	await _voice_snapshot_contract(so, voice, transport, config)
	_left_view_named_speech(so, transport, config)
	core.client = saved.client
	core.registered = saved.registered
	core.services.assign(saved.services)
	so.speech_delivery = saved.delivery
	so.voice_client = saved.voice
	so.voice_config = saved.config
	so._enabled_providers = saved.enabled
	so.config_file = saved.file
	so._config_file_name = saved.path
	so.Chats = saved.chats
	so.verbose_logging = saved.verbose
	so.docker_manager = saved.docker
	transport.free()
	_completed = true


## Completion uses its own stream; synthesis can finish while that stream drains.
func _notification_interruption_contracts() -> void:
	# Autoload-dependent classes are runtime-loaded for the --script runner.
	var so = root.get_node("SingletonObject")
	var previous = so.plugin_audio_devices
	var config = load("res://Scripts/Services/Voice/VoiceConfig.gd").new()
	var policy = load("res://Scripts/Services/Plugins/PluginPolicy.gd").new(null, null, false)
	policy.grant_capability("audio_probe", "host.audio")
	var sent: Array[Dictionary] = []
	var order: Array[String] = []
	var notices: Array[String] = []
	var began_at: int = Time.get_ticks_msec()
	var sender := func(_plugin_id: String, _event: String, payload: Dictionary) -> Error:
		sent.append(payload.duplicate(true))
		if payload.op == "begin":
			order.append("tone_begin" if payload.origin.kind == "explicit" else "speech_begin")
			print("ORDER %s +%dms stream=%s" % [order.back(), Time.get_ticks_msec() - began_at, payload.stream_id])
		return OK
	var next_frame := func() -> void: await process_frame
	var devices = load("res://Scripts/Services/Plugins/PluginAudioDevices.gd").new(config, policy, sender, next_frame,
		func() -> String: return AudioServer.output_device, func(_device: String) -> void: pass,
		func(message: String) -> void: notices.append(message))
	devices.handle("audio_probe", {"op": "register", "device_id": "remote", "label": "Remote", "output": true})
	devices.handle("audio_probe", {"op": "availability", "device_id": "remote", "available": true})
	var key: String = "plugin:audio_probe:remote"
	config.output_device = key
	so.plugin_audio_devices = devices
	var player := AudioStreamPlayer.new()
	var tone: AudioStreamWAV = load("res://assets/Audio/notification-pcm.wav")
	var operation = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	operation.finished.connect(devices.report_failure)
	var store = load("res://Scripts/Services/Voice/SpeechLog.gd").new(ProjectSettings.globalize_path("user://tone-order-log"))
	var delivery = load("res://Scripts/Services/Voice/SpeechDelivery.gd").new(store, devices, null, Callable(),
		func(message: String) -> void: notices.append(message), func(_delivery) -> void: pass)
	# Agentic completion reserves speech before emitting response_arrived.
	var prepared: Dictionary = delivery.prepare(operation, player, config, "summary", {"plugin_id": "audio_probe", "chat_id": "tone_order", "send_id": 1})
	so.play_chat_notification()
	check("speech reservation survives arrival of completion tone", prepared.success and not operation.done)
	check("ready speech can buffer while the tone drains", operation.play(player, FileAccess.get_file_as_bytes("res://assets/Audio/notification-pcm.wav"), 1.0))
	await create_timer(0.30).timeout
	check("plugin begins tone first without cancelling it or opening speech", order == ["tone_begin"] and sent.all(func(packet: Dictionary) -> bool: return packet.op != "cancel"))
	var first_stream: int = sent[0].stream_id
	check("tone has reached EOS but waits for endpoint drain", sent.any(func(packet: Dictionary) -> bool: return packet.op == "end" and packet.stream_id == first_stream) and not operation.done)
	order.append("tone_complete")
	var acknowledged_at: int = Time.get_ticks_msec()
	var ack: Dictionary = devices.handle("audio_probe", JSON.parse_string(JSON.stringify({"op": "output_complete", "device_id": "remote", "stream_id": first_stream, "success": true})))
	await process_frame
	await process_frame
	check("endpoint drain precedes speech begin", ack.success and order == ["tone_begin", "tone_complete", "speech_begin"])
	print("ORDER speech released within %dms of tone completion; tone PCM duration %.3fs" % [Time.get_ticks_msec() - acknowledged_at, float(tone.data.size()) / (2.0 * tone.mix_rate)])
	# A later completion cannot preempt speech already on the speaker.
	devices.play_notification(player, tone)
	for frame in 12:
		await process_frame
	check("another tone never cuts live speech", order.size() == 3 and sent.all(func(packet: Dictionary) -> bool: return packet.op != "cancel"))
	var failed: Dictionary = devices.handle("audio_probe", {"op": "output_complete", "device_id": "remote", "stream_id": devices.output_stream_id(key), "success": false, "error_message": "Radio playback failed."})
	check("real speech failure still finishes visibly", failed.success and operation.done and notices == ["Speech: Radio playback failed."])
	await process_frame
	var tone_stream: int = sent.back().stream_id
	failed = devices.handle("audio_probe", {"op": "output_complete", "device_id": "remote", "stream_id": tone_stream, "success": false, "error_message": "Tone transport failed."})
	check("genuine tone failure still reports", failed.success and notices.back() == "Speech: Tone transport failed." and not devices.output_busy(key))
	so.plugin_audio_devices = previous
	await process_frame
	player.free()


## The real endpoint owner and speech operation cross the transport boundary;
## only the injected native-writer edge is observed, without an OS driver.
func _plugin_output_contracts() -> void:
	var config = load("res://Scripts/Services/Voice/VoiceConfig.gd").new()
	var policy = load("res://Scripts/Services/Plugins/PluginPolicy.gd").new(null, null, false)
	policy.grant_capability("audio_probe", "host.audio")
	var sent: Array[Dictionary] = []
	var sender := func(plugin_id: String, event: String, payload: Dictionary) -> Error:
		check("audio transport stays targeted to its owner", plugin_id == "audio_probe" and event == "voice.audio")
		sent.append(payload.duplicate(true))
		return OK
	var next_frame := func() -> void: await process_frame
	var devices = load("res://Scripts/Services/Plugins/PluginAudioDevices.gd").new(config, policy, sender, next_frame, func() -> String: return AudioServer.output_device, func(device: String) -> void: AudioServer.output_device = device, func(_message: String) -> void: pass)
	policy.capability_revoked.connect(devices.capability_revoked)
	var registered: Dictionary = devices.handle("audio_probe", {"op": "register", "device_id": "remote", "label": "Remote", "output": true})
	check("registration returns a stable namespaced endpoint", registered.get("result", {}).get("id") == "plugin:audio_probe:remote")
	config.output_device = "plugin:audio_probe:remote"
	var unavailable = devices.speech_output(null, {"plugin_id": "audio_probe", "send_id": 1})
	check("unreachable remote route refuses without spilling to OS", unavailable.get_script().get_global_name() == "PluginSpeechOutput" and not unavailable.is_available())
	devices.handle("audio_probe", {"op": "availability", "device_id": "remote", "available": true})
	var ordinary = devices.speech_output(null)
	check("keyboard replies use selected plugin speaker", ordinary.get_script().get_global_name() == "PluginSpeechOutput")
	ordinary.stop()
	var operation = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	var output = devices.speech_output(null, {"plugin_id": "audio_probe", "send_id": 2})
	check("speech operation accepts internal output without OS player", operation.bind_output(output) and operation.output_available(null))
	var completed: Array[Dictionary] = []
	operation.finished.connect(func(outcome: Dictionary) -> void: completed.append(outcome))
	var opened: Dictionary = output.begin("pcm_s16le", 24000, 0.5)
	var pcm := PackedByteArray()
	pcm.resize(24000)
	for offset in range(0, pcm.size(), 2):
		pcm.encode_s16(offset, offset % 2000)
	check("normal voice-service sample rate reaches plugin unchanged", opened.success and sent.back().sample_rate == 24000)
	check("split samples remain valid PCM across arbitrary chunks", output.append(pcm.slice(0, 333)) and output.append(pcm.slice(333)))
	output.end()
	for frame in 5:
		await process_frame
	var received := PackedByteArray()
	var expected_sequence: int = 0
	for message: Dictionary in sent:
		if str(message.op) == "chunk":
			var chunk: PackedByteArray = Marshalls.base64_to_raw(str(message.pcm))
			check("chunks preserve sequence and JSON payload bound", message.sequence == expected_sequence and chunk.size() <= 6400 and JSON.stringify(message).to_utf8_buffer().size() < 65536)
			expected_sequence += 1
			received.append_array(chunk)
	check("real transport preserves complete PCM through EOS", received == pcm and str(sent.back().op) == "end" and not operation.done)
	var ack: Dictionary = JSON.parse_string(JSON.stringify({"op": "output_complete", "device_id": "remote", "stream_id": sent.back().stream_id, "success": true}))
	var accepted: Dictionary = devices.handle("audio_probe", ack)
	check("JSON-number completion ends the speech exactly once", accepted.success and operation.done and completed.size() == 1 and completed[0].success)
	check("successful EOS acknowledgement sends no cancel", sent.all(func(packet: Dictionary) -> bool: return str(packet.op) != "cancel"))
	var invalid: Dictionary = devices.handle("audio_probe", {"op": "output_complete", "device_id": "remote", "stream_id": 1.5, "success": true})
	check("fractional completion identity is refused", not invalid.success)
	var barge = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	var barge_output = devices.speech_output(null, {"plugin_id": "audio_probe"})
	barge.bind_output(barge_output)
	barge_output.begin("pcm_s16le", 24000, 1.0)
	barge_output.append(pcm)
	barge.cancel()
	var at_cancel: int = sent.size()
	for frame in 3:
		await process_frame
	check("barge-in cancels immediately and no later PCM escapes", str(sent.back().op) == "cancel" and sent.size() == at_cancel and barge.done)
	var overflow = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	var overflow_output = devices.speech_output(null, {"plugin_id": "audio_probe"})
	overflow.bind_output(overflow_output)
	overflow_output.begin("pcm_s16le", 24000, 1.0)
	var oversized := PackedByteArray()
	oversized.resize(2 * 1024 * 1024 + 2)
	check("producer overflow fails the operation without unbounded queueing", not overflow_output.append(oversized) and overflow.done)
	var incomplete = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	var incomplete_output = devices.speech_output(null, {"plugin_id": "audio_probe"})
	incomplete.bind_output(incomplete_output)
	incomplete_output.begin("pcm_s16le", 24000, 1.0)
	incomplete_output.append(PackedByteArray([1]))
	incomplete_output.end()
	check("only an incomplete final PCM sample fails at EOS", incomplete.done and incomplete.completion_outcome.error_code == "invalid_audio_stream" and str(sent.back().op) == "error")
	var revoked = load("res://Scripts/Services/Voice/SpeechOperation.gd").new()
	var revoked_output = devices.speech_output(null, {"plugin_id": "audio_probe"})
	revoked.bind_output(revoked_output)
	revoked_output.begin("pcm_s16le", 24000, 1.0)
	policy.revoke_capability("audio_probe", "host.audio")
	check("grant revocation cancels active output and unregisters endpoint", revoked.done and not revoked_output.is_available() and devices.devices("output").all(func(device: Dictionary) -> bool: return not str(device.id).begins_with("plugin:")))


func _voice_snapshot_contract(so, voice, transport, config) -> void:
	var original_delivery = so.speech_delivery
	var previous_chats = so.Chats
	var snapshot_pane = load("res://test/fixtures/voice_speech_pane.gd").new()
	root.add_child(snapshot_pane)
	var player := AudioStreamPlayer.new()
	snapshot_pane.add_child(player)
	snapshot_pane._tts_player = player
	so.Chats = snapshot_pane
	config.tts_backend = "kokoro"
	config.tts_volume = 0.2
	config.voice_name = ""
	config.voice_id = ""
	config.speak_mode = config.SpeakMode.SUMMARIZE
	config.output_device = "plugin:voice_snapshot:remote"
	var policy = load("res://Scripts/Services/Plugins/PluginPolicy.gd").new(null, null, false)
	policy.grant_capability("voice_snapshot", "host.audio")
	var packets: Array[Dictionary] = []
	var sender := func(_plugin: String, _event: String, payload: Dictionary) -> Error:
		packets.append(payload.duplicate(true))
		return OK
	var next_frame := func() -> void: await process_frame
	var devices = load("res://Scripts/Services/Plugins/PluginAudioDevices.gd").new(config, policy, sender, next_frame,
		func() -> String: return AudioServer.output_device, func(_device: String) -> void: pass, func(_message: String) -> void: pass)
	devices.handle("voice_snapshot", {"op": "register", "device_id": "remote", "label": "Snapshot speaker", "output": true})
	devices.handle("voice_snapshot", {"op": "availability", "device_id": "remote", "available": true})
	var store = load("res://Scripts/Services/Voice/SpeechLog.gd").new(ProjectSettings.globalize_path("user://voice-snapshot-fixture"))
	so.speech_delivery = load("res://Scripts/Services/Voice/SpeechDelivery.gd").new(store, devices, voice, Callable(),
		func(_message: String) -> void: pass, func(_delivery) -> void: pass)
	var fixed: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://test/fixtures/speech-log-bytes.json"))
	var origin: Dictionary = fixed.origin.duplicate(true)
	origin["plugin_id"] = "voice_snapshot"
	snapshot_pane._voice_speak_response("voice snapshot original", "user", null, origin)
	var summary_id: String = _last_id(transport)
	var admitted: Dictionary = store.list_records()[0]
	config.tts_backend = "changed-during-summary"
	config.tts_volume = 0.9
	config.voice_name = "Changed Voice"
	transport.reply(summary_id, {"choices": [{"message": {"content": "saved summary"}}]})
	check("summary preference mutation preserves admitted synthesis backend and voice", transport.sent.back().topic == "voice/tts/synthesize" and transport.sent.back().params.data.backend == admitted.backend and not transport.sent.back().params.data.has("voice_id"))
	var active_operation = snapshot_pane._speech_operation
	transport.reply(_last_id(transport), {"audio_base64": str(fixed.base64)})
	for frame in 3:
		await process_frame
	check("live volume and origin match the persisted admission and independent byte fixture", packets[0].volume == admitted.volume and JSON.stringify(packets[0].origin) == JSON.stringify(fixed.origin))
	check("saved final text is the actual summarized synthesis text", store.get_record(admitted.log_id).text == "saved summary" and transport.sent.back().params.data.text == "saved summary")
	devices.handle("voice_snapshot", {"op": "output_complete", "device_id": "remote", "stream_id": packets.back().stream_id, "success": true})
	check("actual terminal ACK ends snapshotted speech and marks its record heard", active_operation.done and store.get_record(admitted.log_id).heard)
	so.speech_delivery = original_delivery
	so.Chats = previous_chats if is_instance_valid(previous_chats) else null
	snapshot_pane.queue_free()

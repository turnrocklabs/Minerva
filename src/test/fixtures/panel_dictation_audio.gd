extends "res://test/fixtures/voice_audio_capture.gd"
## Keeps production ownership and delivery paths while making capture deterministic.

var overflow_on_finish: bool = false


func _ready() -> void:
	effect = AudioEffectRecord.new()
	mic_player = AudioStreamPlayer.new()
	add_child(mic_player)


func _begin_ptt_capture() -> int:
	_set_ptt_state(PTTState.LISTENING)
	return OK


func _finish_ptt_capture() -> int:
	if not overflow_on_finish:
		_set_ptt_state(PTTState.TRANSCRIBING)
		return OK
	var recorder: AudioEffectRecord = effect
	effect = CaptureEffect.new(AudioStreamWAV.new())
	_normalization_capture = NormalizationCapture.new()
	_normalization_capture.discarded = 1
	_normalization_converter = AudioConverter.StreamResampler.new(int(AudioServer.get_mix_rate()))
	_stt_stream_session = {"request": null}
	var result := super._finish_ptt_capture()
	effect = recorder
	return result

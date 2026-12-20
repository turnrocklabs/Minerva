extends "res://Scripts/Models/AudioToText.gd"
## Keeps production ownership and delivery paths while making capture deterministic.

func _ready() -> void:
	effect = AudioEffectRecord.new()
	mic_player = AudioStreamPlayer.new()
	add_child(mic_player)


func _begin_ptt_capture() -> int:
	_set_ptt_state(PTTState.LISTENING)
	return OK


func _finish_ptt_capture() -> int:
	_set_ptt_state(PTTState.TRANSCRIBING)
	return OK

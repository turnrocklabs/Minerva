extends "res://Scripts/Models/AudioToText.gd"
## Records gateway order and supplies a capture result without opening a device.

var saw_gateway_down_before_convert: bool = false
var capture_result: int = OK


func _StartConverting() -> int:
	var req := _active_ptt_req
	if req != null and req.voice_gateway != null:
		saw_gateway_down_before_convert = (req.voice_gateway.get("last_action") == "down")
	return capture_result

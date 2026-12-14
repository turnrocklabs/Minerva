class_name UnavailableModelProvider
extends BaseProvider
## Read-only stand-in that carries the exact saved ID until a model is selected.

var saved_model_id: int
var unavailable_message: String


func _init(model_id: int) -> void:
	saved_model_id = model_id
	model_name = model_label(model_id)
	unavailable_message = message_for(model_id)
	supports_chat = false
	supports_temperature = false
	supports_top_p = false
	supports_system_prompt = false


static func model_label(model_id: int) -> String:
	var retired := SingletonObject.retired_openai_image_name(model_id)
	if not retired.is_empty():
		return retired
	match model_id:
		10: return "Claude Haiku 4.5"
		11: return "Claude Sonnet 4.5"
		12: return "Claude Opus 4.5"
	return "Model %d" % model_id


static func message_for(model_id: int) -> String:
	var retired := SingletonObject.retired_openai_image_name(model_id)
	if not retired.is_empty():
		return OpenAIImageProvider.retired_message(retired)
	return "%s is unavailable. Choose a configured model to continue." % model_label(model_id)


func generate_content(_prompt: Array[Variant], _additional_params: Dictionary = {}) -> BotResponse:
	return generation_options_failure(GenerationOptions.failure("model_not_available", unavailable_message))


func Format(_chat: ChatHistoryItem) -> Variant:
	return null


func estimate_tokens(_input: String) -> int:
	return 0

class_name PreferencesPopup
extends PersistentWindow

const VoiceFeature = preload("res://Scripts/Services/Voice/VoiceFeatureControl.gd")
const VoicePrompt = preload("res://Scripts/Services/Voice/VoiceDeactivationPrompt.gd")
const ServerDiagnostics = preload("res://Scripts/Services/MCP/MCPServerDiagnostics.gd")


@onready var output_device_button: OptionButton = %OutputDeviceButton

# Core WebSocket Connection UI
@onready var connection_label: Label = %ConnectionLabel
@onready var connection_texture_rect: TextureRect = %ConnectionTextureRect
@onready var connect_button: Button = %CoreConnetButton
@onready var hcp_url: LineEdit = %leCoreUrl # WebSocket URL for Core

## Container with advanced core connection options
@onready var _core_connection_advanced: Control = %CoreConnectionAdvanced
@onready var _core_connection_advanced_separator: Separator = %CoreConnectionAdvancedSeparator

# Authentication UI
@onready var auth_preset_option_button: OptionButton = %AuthPresetOptionButton
@onready var auth_base_url: LineEdit = %leAuthBaseUrl # HTTP Base URL for Auth
@onready var hcp_username: LineEdit = %leUsername
@onready var hcp_password: LineEdit = %lePassword

@onready var service_selection_window: ServiceSelection = %ServiceSelection
@onready var logs_window: HcpLogs = %Logs

@onready var _vault_panel: HostedVaultPanel = %HostedVaultPanel

# maps API_PROVIDERs to their config file field name
const PROVIDERS = {
	SingletonObject.API_PROVIDER.OPENAI: "openai",
	SingletonObject.API_PROVIDER.ANTHROPIC: "anthropic",
	SingletonObject.API_PROVIDER.GOOGLE: "google_vertex",
	SingletonObject.API_PROVIDER.LOCAL: "sglang",
	SingletonObject.API_PROVIDER.OPENROUTER: "openrouter",
}

# --- Authentication Presets ---
const AGENT_CONTEXT_SECTION := "AgentContextSummary"

const AUTH_PRESET_PROD = "https://www.turnrock.ai:4040/v1/login"
const AUTH_PRESET_LOCAL = "http://localhost:4040/v1/login"
const WS_PRESET_PROD = "wss://www.turnrock.ai:27500/connect"
const WS_PRESET_LOCAL = "ws://127.0.0.1:27500/connect"
const AUTH_PRESET_CUSTOM_IDX = 2 # Index of the "Custom" option in the OptionButton

@onready var _fields = {
	"first_name": %leFirstName,
	"last_name": %leLastName,

	"google_vertex": %leGoogleVertex,
	"anthropic": %leAnthropic,
	"openai": %leOpenAI,
	"openrouter": %leOpenRouter,

	"hcp_auto_connect": %leConnectAuto,
	"hcp_url": %leCoreUrl,             # Core WebSocket URL
	"hcp_auth_base_url": %leAuthBaseUrl, # Authentication HTTP Base URL
	"hcp_username": %leUsername,
	"hcp_password": %lePassword,

	"chatgpt_client_version": %leChatGPTClientVersion,
}

@onready var theme_option_button: OptionButton = %ThemeOptionButton
@onready var microphones: OptionButton = %Microphones

# Provider checkbuttons mapped to API_PROVIDER enum values
@onready var _provider_checkbuttons: Dictionary = {
	SingletonObject.API_PROVIDER.GOOGLE: %GoogleCheckButton,
	SingletonObject.API_PROVIDER.OPENAI: %OpenAICheckButton,
	SingletonObject.API_PROVIDER.ANTHROPIC: %AnthropicCheckButton,
	SingletonObject.API_PROVIDER.LOCAL: %LocalCheckButton,
	SingletonObject.API_PROVIDER.TURNROCK: %TurnRockCheckButton,
	SingletonObject.API_PROVIDER.OPENROUTER: %OpenRouterCheckButton,
	SingletonObject.API_PROVIDER.CLAUDE_CODE: %ClaudeCodeCheckButton,
	SingletonObject.API_PROVIDER.CHATGPT: %ChatGPTCheckButton,
}


@onready var _first_pronunciation: LineEdit = %leFirstPronunciation
@onready var _last_pronunciation: LineEdit = %leLastPronunciation
@onready var _name_speech_status: Label = %NameSpeechStatus
@onready var _hear_name: Button = %HearName

var config_file := ConfigFile.new()
var _staged_verbose_logging := false


func _ready():
	ModelResolver.watch_core_changes(_populate_summary_models)
	SingletonObject.provider_enabled_changed.connect(_populate_summary_models.unbind(2))
	super()
	var res_code = config_file.load_encrypted_pass("user://Preferences.agent", OS.get_unique_id())
	match res_code:
		ERR_FILE_NOT_FOUND:
			# popular config file with default settings
			config_file.set_value("API KEYS", "google_vertex", "")
			config_file.set_value("API KEYS", "anthropic", "")
			config_file.set_value("API KEYS", "openai", "")
			config_file.set_value("API KEYS", "openrouter", "")

			config_file.set_value("USER", "first_name", "Not")
			config_file.set_value("USER", "last_name", "Available")

			# Default HCP settings (including new auth base URL)
			config_file.set_value("HCP", "url", WS_PRESET_PROD) # Default Core WS URL
			config_file.set_value("HCP", "auth_base_url", AUTH_PRESET_PROD) # Default Auth Base URL
			config_file.set_value("HCP", "username", "")
			config_file.set_value("HCP", "password", "")
			config_file.set_value("HCP", "auto_connect", true)
			config_file.set_value("HCP", "auto_connect", true)

			config_file.set_value("HCP", "selected_services", [])

	set_field_values()

	SingletonObject.theme_changed.connect(set_theme_option_menu)
	theme_option_button.selected = SingletonObject.get_theme_enum()

	SingletonObject.mic_changed.connect(set_microphone_option_menu)
	# Defer to next frame to avoid AudioServer race condition crash
	call_deferred("set_microphone_option_menu", SingletonObject.get_microphone())

	# Create custom models tab (after scene tree is ready)
	call_deferred("_create_custom_models_tab")

	# Create tools tab (after scene tree is ready)
	call_deferred("_create_tools_tab")
	call_deferred("_create_skills_tab")
	call_deferred("_create_voice_tab")
	call_deferred("_create_agent_context_tab")
	call_deferred("_create_terminal_tab")
	call_deferred("_create_containers_tab")
	call_deferred("_create_preference_tabs")

	# Initialize ChatGPT auth status
	call_deferred("_init_chatgpt_auth")

	if SingletonObject.config_has_saved_section("Experimental"):
		var enable_exp: bool = SingletonObject.config_file.get_value("Experimental", "enabled")
		_on_experimental_check_button_toggled(enable_exp)
		%ExperimentalCheckButton.button_pressed = enable_exp

	_load_verbose_logging_setting(%VerboseLoggingCheckButton)
	about_to_popup.connect(_refresh_graphics_preference)
	var manager: PluginManager = SingletonObject.plugin_manager
	var database: PluginDB = manager.get_db() if manager != null else null
	if database != null:
		database.plugins_changed.connect(_refresh_graphics_preference)
	_refresh_graphics_preference()

	# Defer to next frame to avoid AudioServer race condition crash
	call_deferred("populate_output_devices_button")

	# core tab stuff - these signals relate to the WebSocket connection status
	Core.client.connection_established.connect(
		func():
			connection_label.text = "You are connected to core"
			connection_texture_rect.texture = preload("res://assets/icons/check_mark16.webp")
			connect_button.text = "Disconnect"
			connect_button.tooltip_text = "Disconnect from the Core"
			_on_core_connection_changed(true)
	)

	Core.client.connection_error.connect(
		func(error: int):
			connection_label.text = "Core WS Error (%s)" % error_string(error)
			connection_texture_rect.texture = preload("res://assets/icons/close.svg")
			connect_button.text = "Connect"
			connect_button.tooltip_text = "Connect to the Core"
			_on_core_connection_changed(false)
	)

	Core.client.connection_closed.connect(
		func():
			connection_label.text = "You are not connected to core"
			connection_texture_rect.texture = preload("res://assets/icons/close.svg")
			connect_button.text = "Connect"
			connect_button.tooltip_text = "Connect to the Core"
			_on_core_connection_changed(false)
	)

	Core.http_connection_changed.connect(
		func(_active: bool):
			if not Core.connected:
				connection_label.text = "You are not connected to core"
				connection_texture_rect.texture = preload("res://assets/icons/close.svg")
			
			connect_button.text = "Disconnect" if Core.connected else "Connect"
			connect_button.tooltip_text = "Disconnect from the Core" if Core.connected else "Connect to the Core"
	)

	# if auto connect is checked act like the connect button was pressed
	if _fields["hcp_auto_connect"].button_pressed:
		_on_core_connet_button_pressed.call_deferred(false) # dont display error


func set_field_values():
	_fields["first_name"].text = config_file.get_value("USER", "first_name", "Not")
	_fields["last_name"].text = config_file.get_value("USER", "last_name", "Available")

	_first_pronunciation.text = str(config_file.get_value("USER", "first_pronunciation", ""))
	_last_pronunciation.text = str(config_file.get_value("USER", "last_pronunciation", ""))
	_name_speech_status.hide()

	_fields["google_vertex"].text = config_file.get_value("API KEYS", "google_vertex", "")
	_fields["anthropic"].text = config_file.get_value("API KEYS", "anthropic", "")
	_fields["openai"].text = config_file.get_value("API KEYS", "openai", "")
	_fields["openrouter"].text = config_file.get_value("API KEYS", "openrouter", "")

	_fields["hcp_url"].text = config_file.get_value("HCP", "url", WS_PRESET_PROD) # Core WS URL
	_fields["hcp_auto_connect"].button_pressed = config_file.get_value("HCP", "auto_connect", true)
	_fields["hcp_username"].text = config_file.get_value("HCP", "username", "")
	_fields["hcp_password"].text = config_file.get_value("HCP", "password", "")

	# Blank discovers the stable Codex version automatically.
	_fields["chatgpt_client_version"].placeholder_text = "Automatic (latest stable Codex)"
	_fields["chatgpt_client_version"].text = config_file.get_value("CHATGPT", "client_version", "")

	var selected_services_data = config_file.get_value("HCP", "selected_services", [])
	
	service_selection_window.load_saved_selected_services(selected_services_data)
	
	# --- Set Auth Base URL and Preset Dropdown ---
	var saved_auth_url = config_file.get_value("HCP", "auth_base_url", AUTH_PRESET_PROD)
	_fields["hcp_auth_base_url"].text = saved_auth_url

	# Update the dropdown based on the loaded URL
	if saved_auth_url == AUTH_PRESET_PROD:
		auth_preset_option_button.select(0)
		_set_connection_options_visibility(false)
	elif saved_auth_url == AUTH_PRESET_LOCAL:
		auth_preset_option_button.select(1)
		_set_connection_options_visibility(false)
	else:
		auth_preset_option_button.select(AUTH_PRESET_CUSTOM_IDX) # Select "Custom"

# NEW function to handle preset selection
func _on_auth_preset_option_button_item_selected(index: int) -> void:
	match index:
		0: # Production
			auth_base_url.text = AUTH_PRESET_PROD
			hcp_url.text = WS_PRESET_PROD
			_set_connection_options_visibility(false)
		1: # Localhost
			auth_base_url.text = AUTH_PRESET_LOCAL
			hcp_url.text = WS_PRESET_LOCAL
			_set_connection_options_visibility(false)
		2: # Custom
			_set_connection_options_visibility(true)

func _set_connection_options_visibility(on: bool):
	auth_base_url.get_parent().visible = on
	_core_connection_advanced.visible = on
	_core_connection_advanced_separator.visible = on

func _refresh_graphics_preference() -> void:
	var preference: CheckButton = %OpenImagesInGraphics
	preference.visible = SingletonObject.graphics_installed()
	preference.set_pressed_no_signal(SingletonObject.prefers_opening_images_in_graphics())


func _on_btn_save_prefs_pressed():
	var pronunciation := _draft_name_pronunciation()
	if not pronunciation.problem.is_empty():
		var tabs: TabContainer = $MarginContainer/VBoxContainer/TabContainer
		tabs.current_tab = 0
		_show_name_speech_status(pronunciation.problem)
		return
	if not await _confirm_voice_deactivation():
		return
	_apply_staged_verbose_logging()
	_save_confirmed_preferences()
	hide()


func _save_confirmed_preferences() -> void:
	if SingletonObject.graphics_installed():
		var preference: CheckButton = %OpenImagesInGraphics
		SingletonObject.save_to_config_file("Graphics", "open_images_in_graphics", preference.button_pressed)
	config_file.set_value("USER", "first_name", _fields["first_name"].text)
	config_file.set_value("USER", "last_name", _fields["last_name"].text)

	config_file.set_value("USER", "first_pronunciation", _first_pronunciation.text.strip_edges())
	config_file.set_value("USER", "last_pronunciation", _last_pronunciation.text.strip_edges())

	config_file.set_value("API KEYS", "google_vertex", _fields["google_vertex"].text)
	config_file.set_value("API KEYS", "anthropic", _fields["anthropic"].text)
	config_file.set_value("API KEYS", "openai", _fields["openai"].text)
	config_file.set_value("API KEYS", "openrouter", _fields["openrouter"].text)

	config_file.set_value("HCP", "url", _fields["hcp_url"].text) # Core WS URL
	# --- Save the actual text from the Auth Base URL LineEdit ---
	config_file.set_value("HCP", "auth_base_url", _fields["hcp_auth_base_url"].text)
	config_file.set_value("HCP", "username", _fields["hcp_username"].text)
	config_file.set_value("HCP", "password", _fields["hcp_password"].text)
	config_file.set_value("HCP", "auto_connect", _fields["hcp_auto_connect"].button_pressed)
	config_file.set_value("HCP", "selected_services", service_selection_window.get_selected_service_data())
	config_file.set_value("CHATGPT", "client_version", _fields["chatgpt_client_version"].text.strip_edges())
	_apply_staged_stt_transport()
	_apply_staged_voice_enabled()

	_save_agent_context_summary_preferences()
	config_file.save_encrypted_pass("user://Preferences.agent", OS.get_unique_id())

func _on_about_to_popup():
	set_field_values()
	_load_verbose_logging_setting(%VerboseLoggingCheckButton)
	if is_instance_valid(_voice_tab):
		_voice_load_ui_from_config()
	theme_option_button.selected = SingletonObject.get_theme_enum()
	set_microphone_option_menu(SingletonObject.get_microphone())
	_load_agent_context_summary_preferences()
	_reload_stt_transport_selection()
	populate_output_devices_button()
	_sync_provider_checkboxes()
	_populate_openrouter_models()
	_populate_custom_models()
	_refresh_vault_status()


## Sync provider checkbox states with SingletonObject enabled state
func _sync_provider_checkboxes() -> void:
	for provider in _provider_checkbuttons:
		var checkbox: CheckButton = _provider_checkbuttons[provider]
		if checkbox:
			checkbox.set_pressed_no_signal(SingletonObject.is_provider_enabled(provider))

func get_api_key(provider: SingletonObject.API_PROVIDER) -> String:
	if provider == SingletonObject.API_PROVIDER.LOCAL:
		return " "
	elif provider == SingletonObject.API_PROVIDER.TURNROCK:
		# TurnRock Core uses socket-level auth (not API keys). Keyless from
		# this method's perspective; broker's is_keyless gate handles the rest.
		return ""
	elif provider == SingletonObject.API_PROVIDER.CHATGPT:
		# ChatGPT uses OAuth, return the access token
		var chatgpt_auth := SingletonObject.ChatGPTProviderScript.get_auth()
		if chatgpt_auth.is_authenticated():
			return chatgpt_auth.access_token
		return ""
	else:
		return config_file.get_value("API KEYS", PROVIDERS[provider], "")

func get_user_full_name() -> String:
	return "%s %s" % [config_file.get_value("USER", "first_name", ""), config_file.get_value("USER", "last_name", "")]

func get_user_initials() -> String:
	var n1 = config_file.get_value("USER", "first_name")
	if n1: n1 = n1[0]
	else: n1 = "N"

	var n2 = config_file.get_value("USER", "last_name")
	if n2: n2 = n2[0]
	else: n2 = "A"

	return ("%s%s" % [n1, n2]).to_upper()


func _on_open_ai_check_box_toggled(toggled_on: bool) -> void:
	%leOpenAI.secret = !toggled_on


func _on_anthropic_check_box_toggled(toggled_on: bool) -> void:
	%leAnthropic.secret = !toggled_on


func _on_google_vertex_check_box_toggled(toggled_on: bool) -> void:
	%leGoogleVertex.secret = !toggled_on


func _on_open_router_check_box_toggled(toggled_on: bool) -> void:
	%leOpenRouter.secret = !toggled_on

#region Theme preference

func set_theme_option_menu(theme_enum: int):
	theme_option_button.selected = theme_enum


func _on_theme_option_button_item_selected(index: int) -> void:
	SingletonObject.set_theme(index)

#endregion Theme preference

#region Mic preferences

func set_microphone_option_menu(_mic_to_set: Variant) -> void:
	_refresh_voice_devices()


func _on_microphones_item_selected(index: int) -> void:
	_select_voice_device(index, "input", microphones)

#endregion Mic preferences


func _on_experimental_check_button_toggled(toggled_on: bool) -> void:
	# Save experimental features setting to config
	SingletonObject.save_to_config_file("Experimental", "enabled", toggled_on)
	$"../VBoxRoot/HBoxContainer/menuMain/View".set_item_disabled(3, !toggled_on)
	SingletonObject.toggle_experimental.emit(toggled_on)


func _on_verbose_logging_check_button_toggled(toggled_on: bool) -> void:
	_staged_verbose_logging = toggled_on


func _load_verbose_logging_setting(button: BaseButton) -> void:
	_staged_verbose_logging = SingletonObject.config_file.get_value("Logging", "verbose", false)
	button.set_pressed_no_signal(_staged_verbose_logging)


func _apply_staged_verbose_logging() -> void:
	SingletonObject.set_verbose_logging(_staged_verbose_logging)


func populate_output_devices_button() -> void:
	_refresh_voice_devices()


func _on_output_device_button_item_selected(index: int) -> void:
	_select_voice_device(index, "output", output_device_button)


# MODIFIED: Now handles both authentication and WebSocket connection
func _on_core_connet_button_pressed(display_error: = true) -> void:
	if Core.connected:
		Core.close_connection()
		return

	var core_ws_url = hcp_url.text
	var auth_http_base_url = auth_base_url.text
	var uname = hcp_username.text
	var pword = hcp_password.text

	if auth_http_base_url.is_empty() or core_ws_url.is_empty() or uname.is_empty() or pword.is_empty():
		if display_error:
			SingletonObject.ErrorDisplay("Missing Information", "Please fill in Auth Base URI, Core URL, Username, and Password.", self)
		return

	# Update status immediately - maybe "Connecting..."
	connection_label.text = "Authenticating..."
	connection_texture_rect.texture = null # Or a spinner icon

	# Call Core.start with the new parameters
	# NOTE: Core.start signature needs to be updated to accept these
	var connected: bool = await Core.start(
		core_ws_url,        # Core WebSocket URL
		auth_http_base_url, # Auth HTTP Base URL
		uname,
		pword,
		display_error,
	)

	if not connected:
		# If Core.start returns false, it means authentication or WS connection failed.
		# The Core.start function should ideally push a more specific error message.
		connection_label.text = "Failed to connect/authenticate"
		connection_texture_rect.texture = preload("res://assets/icons/close.svg")
		
		logs_window.add_log_line(
			"Authentication or WebSocket connection failed. Check URLs and credentials",
			HcpLogs.LOG_TYPE.ERROR
		)


func _on_service_selection_visibility_changed() -> void:
	if not service_selection_window.is_visible_in_tree(): return

	if Core.connecting: return

	var services: Array[Service] = await Core.fetch_services(true)
	service_selection_window.set_services(services) # will clear the warning by default
	
	if services.is_empty() and not Core.client._connected:
		service_selection_window.set_warning("Cannot fetch services. Please connect to Core first.")
		return


func _on_service_selection_service_selected(service: Service) -> void:
	Core.service_selected.emit(service)

func _on_service_selection_service_deselected(service: Service) -> void:
	Core.service_deselected.emit(service)

func _on_password_checkbox_toggled(toggled_on:bool) -> void:
	hcp_password.secret = not toggled_on


func _on_hcp_logs_button_pressed() -> void:
	logs_window.popup_centered()


# Master vault controls live in their scene; no password preferences are read.
func _refresh_vault_status() -> void:
	_vault_panel.bind_host(SingletonObject.docket_host)
	_vault_panel.refresh()


#region OpenRouter Models Tab

@onready var _or_model_list_container: VBoxContainer = %ORModelListContainer

func _populate_openrouter_models() -> void:
	# Clear existing rows
	for child in _or_model_list_container.get_children():
		child.queue_free()

	var manager = SingletonObject.openrouter_model_manager
	if not manager:
		return

	for config in manager.models:
		var row := HBoxContainer.new()
		row.size_flags_horizontal = Control.SIZE_EXPAND_FILL

		var name_label := Label.new()
		name_label.text = config.get("display_name", "")
		name_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		name_label.size_flags_stretch_ratio = 1.5
		row.add_child(name_label)

		var id_label := Label.new()
		id_label.text = config.get("api_model_id", "")
		id_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		id_label.modulate.a = 0.6
		row.add_child(id_label)

		var cost_label := Label.new()
		cost_label.text = "$%.2f/$%.2f" % [config.get("input_token_cost", 0.0), config.get("output_token_cost", 0.0)]
		cost_label.custom_minimum_size.x = 80
		row.add_child(cost_label)

		var edit_btn := Button.new()
		edit_btn.text = "Edit"
		var model_id: int = config.get("id", 0)
		edit_btn.pressed.connect(_on_or_edit_model.bind(model_id))
		row.add_child(edit_btn)

		var del_btn := Button.new()
		del_btn.text = "Delete"
		del_btn.pressed.connect(_on_or_delete_model.bind(model_id))
		row.add_child(del_btn)

		_or_model_list_container.add_child(row)

	if manager.models.is_empty():
		var empty_label := Label.new()
		empty_label.text = "No OpenRouter models configured."
		empty_label.modulate.a = 0.5
		_or_model_list_container.add_child(empty_label)


func _on_or_edit_model(model_id: int) -> void:
	var config: Dictionary = SingletonObject.openrouter_model_manager.get_model(model_id)
	if not config.is_empty():
		_show_or_model_dialog(config)


func _on_or_delete_model(model_id: int) -> void:
	var config: Dictionary = SingletonObject.openrouter_model_manager.get_model(model_id)
	if config.is_empty():
		return

	SingletonObject.openrouter_model_manager.remove_model(model_id)
	_populate_openrouter_models()


## Show add/edit dialog for an OpenRouter model.
## Pass empty dict for add mode, or existing config for edit mode.
func _show_or_model_dialog(existing_config: Dictionary = {}) -> void:
	var is_edit := not existing_config.is_empty()
	var win := Window.new()
	win.title = "Edit OpenRouter Model" if is_edit else "Add OpenRouter Model"
	var scale: float = get_tree().root.content_scale_factor
	win.content_scale_factor = scale
	win.size = Vector2i(Vector2(420, 380) * scale)
	win.close_requested.connect(func(): win.queue_free())

	var margin := MarginContainer.new()
	margin.anchors_preset = Control.PRESET_FULL_RECT
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_top", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_bottom", 12)
	win.add_child(margin)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	margin.add_child(vbox)

	# Model ID
	var id_label := Label.new()
	id_label.text = "Model ID (e.g. openai/gpt-4o)"
	vbox.add_child(id_label)
	var id_edit := LineEdit.new()
	id_edit.text = existing_config.get("api_model_id", "")
	id_edit.placeholder_text = "provider/model-name"
	vbox.add_child(id_edit)

	# Display Name
	var dn_label := Label.new()
	dn_label.text = "Display Name"
	vbox.add_child(dn_label)
	var dn_edit := LineEdit.new()
	dn_edit.text = existing_config.get("display_name", "")
	vbox.add_child(dn_edit)

	# Short Name
	var sn_label := Label.new()
	sn_label.text = "Short Name (3-4 chars)"
	vbox.add_child(sn_label)
	var sn_edit := LineEdit.new()
	sn_edit.text = existing_config.get("short_name", "")
	sn_edit.max_length = 5
	vbox.add_child(sn_edit)

	# Costs
	var cost_hbox := HBoxContainer.new()
	cost_hbox.add_theme_constant_override("separation", 8)
	var in_label := Label.new()
	in_label.text = "In $/M:"
	cost_hbox.add_child(in_label)
	var in_spin := SpinBox.new()
	in_spin.min_value = 0.0
	in_spin.max_value = 1000.0
	in_spin.step = 0.01
	in_spin.value = existing_config.get("input_token_cost", 0.0)
	in_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cost_hbox.add_child(in_spin)
	var out_label := Label.new()
	out_label.text = "Out $/M:"
	cost_hbox.add_child(out_label)
	var out_spin := SpinBox.new()
	out_spin.min_value = 0.0
	out_spin.max_value = 1000.0
	out_spin.step = 0.01
	out_spin.value = existing_config.get("output_token_cost", 0.0)
	out_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cost_hbox.add_child(out_spin)
	vbox.add_child(cost_hbox)

	# Reasoning model checkbox
	var reasoning_check := CheckButton.new()
	reasoning_check.text = "Reasoning model"
	reasoning_check.button_pressed = existing_config.get("is_reasoning_model", false)
	vbox.add_child(reasoning_check)

	# Spacer
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vbox.add_child(spacer)

	# Buttons
	var sep := HSeparator.new()
	vbox.add_child(sep)
	var btn_hbox := HBoxContainer.new()
	btn_hbox.add_theme_constant_override("separation", 8)
	btn_hbox.alignment = BoxContainer.ALIGNMENT_END
	var cancel_btn := Button.new()
	cancel_btn.text = "Cancel"
	cancel_btn.pressed.connect(func(): win.queue_free())
	btn_hbox.add_child(cancel_btn)
	var save_btn := Button.new()
	save_btn.text = "Save"
	save_btn.pressed.connect(func():
		var api_model_id := id_edit.text.strip_edges()
		if api_model_id.is_empty():
			return
		var new_config := {
			"api_model_id": api_model_id,
			"display_name": dn_edit.text.strip_edges() if not dn_edit.text.strip_edges().is_empty() else api_model_id,
			"short_name": sn_edit.text.strip_edges() if not sn_edit.text.strip_edges().is_empty() else "OR",
			"input_token_cost": in_spin.value,
			"output_token_cost": out_spin.value,
			"is_reasoning_model": reasoning_check.button_pressed,
		}
		if is_edit:
			SingletonObject.openrouter_model_manager.update_model(existing_config["id"], new_config)
		else:
			SingletonObject.openrouter_model_manager.add_model(new_config)
		_populate_openrouter_models()
		win.queue_free()
	)
	btn_hbox.add_child(save_btn)
	vbox.add_child(btn_hbox)

	add_child(win)
	win.popup_centered()


func _on_or_browse_api_pressed() -> void:
	var api_key := get_api_key(SingletonObject.API_PROVIDER.OPENROUTER)
	if api_key.strip_edges().is_empty():
		SingletonObject.ErrorDisplay("No API Key", "Please set your OpenRouter API key in the API Keys tab first.", self)
		return

	_show_or_browse_dialog(api_key)


func _show_or_browse_dialog(api_key: String) -> void:
	var win := Window.new()
	win.title = "Browse OpenRouter Models"
	var scale: float = get_tree().root.content_scale_factor
	win.content_scale_factor = scale
	win.size = Vector2i(Vector2(620, 520) * scale)
	win.close_requested.connect(func(): win.queue_free())

	var margin := MarginContainer.new()
	margin.anchors_preset = Control.PRESET_FULL_RECT
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_top", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_bottom", 12)
	win.add_child(margin)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	margin.add_child(vbox)

	# Search bar
	var search_hbox := HBoxContainer.new()
	var search_edit := LineEdit.new()
	search_edit.placeholder_text = "Search models..."
	search_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	search_hbox.add_child(search_edit)
	var refresh_btn := Button.new()
	refresh_btn.text = "Refresh"
	search_hbox.add_child(refresh_btn)
	vbox.add_child(search_hbox)

	# Model list
	var item_list := ItemList.new()
	item_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	item_list.allow_reselect = true
	vbox.add_child(item_list)

	# Details label
	var details_label := Label.new()
	details_label.text = "Select a model to see details."
	details_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	details_label.custom_minimum_size.y = 40
	vbox.add_child(details_label)

	# Status label for loading
	var status_label := Label.new()
	status_label.text = "Loading models..."
	status_label.modulate.a = 0.6
	vbox.add_child(status_label)

	# Buttons
	var btn_hbox := HBoxContainer.new()
	btn_hbox.alignment = BoxContainer.ALIGNMENT_END
	btn_hbox.add_theme_constant_override("separation", 8)
	var cancel_btn := Button.new()
	cancel_btn.text = "Cancel"
	cancel_btn.pressed.connect(func(): win.queue_free())
	btn_hbox.add_child(cancel_btn)
	var add_btn := Button.new()
	add_btn.text = "Add Selected"
	add_btn.disabled = true
	btn_hbox.add_child(add_btn)
	vbox.add_child(btn_hbox)

	add_child(win)
	win.popup_centered()

	# Store fetched models for selection
	var all_models: Array = []

	# Filter function
	var _filter_list := func(search_text: String):
		item_list.clear()
		var query := search_text.strip_edges().to_lower()
		for i in range(all_models.size()):
			var m: Dictionary = all_models[i]
			var name_: String = m.get("display_name", "")
			var id_: String = m.get("api_model_id", "")
			if query.is_empty() or query in name_.to_lower() or query in id_.to_lower():
				var cost_str := "$%.2f/$%.2f" % [m.get("input_token_cost", 0.0), m.get("output_token_cost", 0.0)]
				item_list.add_item("%s — %s" % [name_, cost_str])
				item_list.set_item_metadata(item_list.get_item_count() - 1, i)

	# Selection handler
	item_list.item_selected.connect(func(idx: int):
		var model_idx: int = item_list.get_item_metadata(idx)
		var m: Dictionary = all_models[model_idx]
		details_label.text = "%s\nID: %s\nCost: $%.2f in / $%.2f out per M tokens" % [
			m.get("display_name", ""),
			m.get("api_model_id", ""),
			m.get("input_token_cost", 0.0),
			m.get("output_token_cost", 0.0),
		]
		if m.get("context_length", 0) > 0:
			details_label.text += "\nContext: %dk" % (m["context_length"] / 1000)
		add_btn.disabled = false
	)

	# Add button handler
	add_btn.pressed.connect(func():
		var selected := item_list.get_selected_items()
		if selected.is_empty():
			return
		var model_idx: int = item_list.get_item_metadata(selected[0])
		var m: Dictionary = all_models[model_idx].duplicate()
		m.erase("context_length")
		# Check if already added
		var existing: Dictionary = SingletonObject.openrouter_model_manager.get_model_by_api_id(m.get("api_model_id", ""))
		if not existing.is_empty():
			SingletonObject.ErrorDisplay("Already Added", "Model \"%s\" is already in your list." % m.get("display_name", ""), self)
			return
		SingletonObject.openrouter_model_manager.add_model(m)
		_populate_openrouter_models()
		win.queue_free()
	)

	# Search filter
	search_edit.text_changed.connect(func(text: String): _filter_list.call(text))

	# Fetch models
	var _do_fetch := func():
		status_label.text = "Loading models..."
		add_btn.disabled = true
		var fetched = await SingletonObject.openrouter_model_manager.fetch_api_models(api_key)
		all_models.clear()
		all_models.append_array(fetched)
		if all_models.is_empty():
			status_label.text = "No models found or API error."
		else:
			status_label.text = "%d models available" % all_models.size()
			_filter_list.call(search_edit.text)

	refresh_btn.pressed.connect(func(): _do_fetch.call())
	_do_fetch.call()

#endregion OpenRouter Models Tab


#region Provider toggles

func _on_google_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.GOOGLE, toggled_on)


func _on_openai_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.OPENAI, toggled_on)


func _on_anthropic_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.ANTHROPIC, toggled_on)


func _on_local_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.LOCAL, toggled_on)


func _on_turnrock_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.TURNROCK, toggled_on)


func _on_openrouter_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.OPENROUTER, toggled_on)


func _on_claudecode_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.CLAUDE_CODE, toggled_on)


func _on_chatgpt_provider_toggled(toggled_on: bool) -> void:
	SingletonObject.set_provider_enabled(SingletonObject.API_PROVIDER.CHATGPT, toggled_on)


func _on_chatgpt_connect_pressed() -> void:
	var chatgpt_auth := SingletonObject.ChatGPTProviderScript.get_auth()
	if chatgpt_auth.is_authenticated():
		# Disconnect
		chatgpt_auth.disconnect_account()
		_update_chatgpt_status()
	else:
		# Start OAuth flow
		%ChatGPTConnectButton.disabled = true
		%ChatGPTConnectButton.text = "Connecting..."
		%ChatGPTStatusLabel.text = "Waiting for browser login..."

		chatgpt_auth.auth_completed.connect(_on_chatgpt_auth_completed, CONNECT_ONE_SHOT)
		chatgpt_auth.start_auth_flow(get_tree())


func _on_chatgpt_auth_completed(success: bool, error_message: String) -> void:
	%ChatGPTConnectButton.disabled = false
	if success:
		_update_chatgpt_status()
	else:
		%ChatGPTStatusLabel.text = "Error: %s" % error_message
		%ChatGPTConnectButton.text = "Connect ChatGPT"


func _update_chatgpt_status() -> void:
	var chatgpt_auth := SingletonObject.ChatGPTProviderScript.get_auth()
	if chatgpt_auth.is_authenticated():
		%ChatGPTStatusLabel.text = chatgpt_auth.get_status_text()
		%ChatGPTConnectButton.text = "Disconnect"
	else:
		%ChatGPTStatusLabel.text = "Not connected"
		%ChatGPTConnectButton.text = "Connect ChatGPT"


func _init_chatgpt_auth() -> void:
	var chatgpt_auth := SingletonObject.ChatGPTProviderScript.get_auth()
	chatgpt_auth.load_tokens()
	var manager: ChatGPTModelManager = SingletonObject.chatgpt_model_manager
	if manager != null:
		var preferences: ConfigFile = config_file
		manager.configure_catalog(chatgpt_auth, get_tree(), preferences)
	_update_chatgpt_status()

#endregion Provider toggles


#region Custom Models Tab

var _custom_models_list_container: VBoxContainer
var _custom_models_tab: VBoxContainer

## Build the Custom Models tab programmatically and add to the TabContainer
func _create_custom_models_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_custom_models_tab = VBoxContainer.new()
	_custom_models_tab.name = "Models"

	var margin := MarginContainer.new()
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	margin.add_theme_constant_override("margin_left", 8)
	margin.add_theme_constant_override("margin_top", 8)
	margin.add_theme_constant_override("margin_right", 8)
	margin.add_theme_constant_override("margin_bottom", 8)
	_custom_models_tab.add_child(margin)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 6)
	margin.add_child(vbox)

	var desc := Label.new()
	desc.text = "Browse and add models from each provider. Built-in models are always available."
	desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(desc)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	vbox.add_child(scroll)

	_custom_models_list_container = VBoxContainer.new()
	_custom_models_list_container.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(_custom_models_list_container)

	var sep := HSeparator.new()
	vbox.add_child(sep)

	var btn_hbox := HBoxContainer.new()
	btn_hbox.add_theme_constant_override("separation", 8)

	var browse_anthropic_btn := Button.new()
	browse_anthropic_btn.text = "Anthropic"
	browse_anthropic_btn.tooltip_text = "Browse available Anthropic models"
	browse_anthropic_btn.pressed.connect(_on_browse_provider_pressed.bind("anthropic"))
	btn_hbox.add_child(browse_anthropic_btn)

	var browse_openai_btn := Button.new()
	browse_openai_btn.text = "OpenAI"
	browse_openai_btn.tooltip_text = "Browse available OpenAI models"
	browse_openai_btn.pressed.connect(_on_browse_provider_pressed.bind("openai"))
	btn_hbox.add_child(browse_openai_btn)

	var browse_google_btn := Button.new()
	browse_google_btn.text = "Google"
	browse_google_btn.tooltip_text = "Browse available Google AI models"
	browse_google_btn.pressed.connect(_on_browse_provider_pressed.bind("google"))
	btn_hbox.add_child(browse_google_btn)

	var browse_chatgpt_btn := Button.new()
	browse_chatgpt_btn.text = "ChatGPT"
	browse_chatgpt_btn.tooltip_text = "Browse available ChatGPT/Codex models"
	browse_chatgpt_btn.pressed.connect(_on_browse_provider_pressed.bind("chatgpt"))
	btn_hbox.add_child(browse_chatgpt_btn)

	var refresh_btn := Button.new()
	refresh_btn.text = "Ollama"
	refresh_btn.tooltip_text = "Re-discover models from local Ollama server"
	refresh_btn.pressed.connect(_on_refresh_ollama_pressed)
	btn_hbox.add_child(refresh_btn)

	var add_btn := Button.new()
	add_btn.text = "Manual..."
	add_btn.tooltip_text = "Add a model by entering details manually"
	add_btn.pressed.connect(_on_custom_add_model_pressed)
	btn_hbox.add_child(add_btn)

	vbox.add_child(btn_hbox)

	tab_container.add_child(_custom_models_tab)


func _populate_custom_models() -> void:
	if not _custom_models_list_container:
		return

	for child in _custom_models_list_container.get_children():
		child.queue_free()

	# Collect models from all non-OpenRouter managers
	var sections: Array[Dictionary] = [
		{"label": "Anthropic", "manager": SingletonObject.anthropic_model_manager, "name_key": "model_name"},
		{"label": "OpenAI", "manager": SingletonObject.openai_model_manager, "name_key": "model_name"},
		{"label": "Google", "manager": SingletonObject.google_model_manager, "name_key": "model_name"},
		{"label": "Ollama (discovered)", "manager": SingletonObject.local_model_manager, "name_key": "model_name"},
		{"label": "ChatGPT", "manager": SingletonObject.chatgpt_model_manager, "name_key": "model_name"},
	]

	var any_models := false
	for section in sections:
		var manager = section["manager"]
		if manager == null or manager.models.is_empty():
			continue

		any_models = true

		# Section header
		var header := Label.new()
		header.text = section["label"]
		header.add_theme_font_size_override("font_size", 14)
		_custom_models_list_container.add_child(header)

		for config in manager.models:
			var row := HBoxContainer.new()
			row.size_flags_horizontal = Control.SIZE_EXPAND_FILL

			var name_label := Label.new()
			name_label.text = config.get("display_name", config.get("model_name", ""))
			name_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			name_label.size_flags_stretch_ratio = 1.5
			row.add_child(name_label)

			var model_id_label := Label.new()
			model_id_label.text = config.get("model_name", config.get("api_model_id", ""))
			model_id_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			model_id_label.modulate.a = 0.6
			row.add_child(model_id_label)

			var cost_label := Label.new()
			cost_label.text = "$%.2f/$%.2f" % [config.get("input_token_cost", 0.0), config.get("output_token_cost", 0.0)]
			cost_label.custom_minimum_size.x = 80
			row.add_child(cost_label)

			var model_id: int = config.get("id", 0)

			var edit_btn := Button.new()
			edit_btn.text = "Edit"
			edit_btn.pressed.connect(_on_custom_edit_model.bind(model_id, manager))
			row.add_child(edit_btn)

			var del_btn := Button.new()
			del_btn.text = "Delete"
			del_btn.pressed.connect(_on_custom_delete_model.bind(model_id, manager))
			row.add_child(del_btn)

			_custom_models_list_container.add_child(row)

		# Add spacing between sections
		var spacer := HSeparator.new()
		spacer.modulate.a = 0.3
		_custom_models_list_container.add_child(spacer)

	if not any_models:
		var empty_label := Label.new()
		empty_label.text = "No custom models configured. Use the buttons below to browse or add models."
		empty_label.modulate.a = 0.5
		_custom_models_list_container.add_child(empty_label)


func _on_custom_add_model_pressed() -> void:
	_show_custom_model_dialog()


func _on_custom_edit_model(model_id: int, manager) -> void:
	var config: Dictionary = manager.get_model(model_id)
	if not config.is_empty():
		_show_custom_model_dialog(config, manager)


func _on_custom_delete_model(model_id: int, manager: ProviderModelManager) -> void:
	manager.remove_model(model_id)
	_populate_custom_models()


func _on_refresh_ollama_pressed() -> void:
	SingletonObject.discover_ollama_models()
	# Repopulate after a short delay to let async discovery complete
	get_tree().create_timer(2.0).timeout.connect(_populate_custom_models)


## Show add/edit dialog for a custom model.
func _show_custom_model_dialog(existing_config: Dictionary = {}, existing_manager = null) -> void:
	var is_edit := not existing_config.is_empty()
	var win := Window.new()
	win.title = "Edit Custom Model" if is_edit else "Add Custom Model"
	var scale: float = get_tree().root.content_scale_factor
	win.content_scale_factor = scale
	win.size = Vector2i(Vector2(420, 440) * scale)
	win.close_requested.connect(func(): win.queue_free())

	var margin := MarginContainer.new()
	margin.anchors_preset = Control.PRESET_FULL_RECT
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_top", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_bottom", 12)
	win.add_child(margin)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	margin.add_child(vbox)

	# Provider selector (only for new models)
	var provider_option: OptionButton
	if not is_edit:
		var prov_label := Label.new()
		prov_label.text = "Provider"
		vbox.add_child(prov_label)
		provider_option = OptionButton.new()
		provider_option.add_item("Anthropic", 0)
		provider_option.add_item("OpenAI", 1)
		provider_option.add_item("Google", 2)
		provider_option.add_item("Ollama (Local)", 3)
		vbox.add_child(provider_option)

	# Model Name / API ID
	var id_label := Label.new()
	id_label.text = "Model Name / API ID"
	vbox.add_child(id_label)
	var id_edit := LineEdit.new()
	id_edit.text = existing_config.get("model_name", existing_config.get("api_model_id", ""))
	id_edit.placeholder_text = "e.g. claude-opus-4-6, gpt-5.3, gemini-4-pro"
	vbox.add_child(id_edit)

	# Display Name
	var dn_label := Label.new()
	dn_label.text = "Display Name"
	vbox.add_child(dn_label)
	var dn_edit := LineEdit.new()
	dn_edit.text = existing_config.get("display_name", "")
	vbox.add_child(dn_edit)

	# Short Name
	var sn_label := Label.new()
	sn_label.text = "Short Name (3-4 chars)"
	vbox.add_child(sn_label)
	var sn_edit := LineEdit.new()
	sn_edit.text = existing_config.get("short_name", "")
	sn_edit.max_length = 5
	vbox.add_child(sn_edit)

	# Costs
	var cost_hbox := HBoxContainer.new()
	cost_hbox.add_theme_constant_override("separation", 8)
	var in_label := Label.new()
	in_label.text = "In $/M:"
	cost_hbox.add_child(in_label)
	var in_spin := SpinBox.new()
	in_spin.min_value = 0.0
	in_spin.max_value = 1000.0
	in_spin.step = 0.01
	in_spin.value = existing_config.get("input_token_cost", 0.0)
	in_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cost_hbox.add_child(in_spin)
	var out_label := Label.new()
	out_label.text = "Out $/M:"
	cost_hbox.add_child(out_label)
	var out_spin := SpinBox.new()
	out_spin.min_value = 0.0
	out_spin.max_value = 1000.0
	out_spin.step = 0.01
	out_spin.value = existing_config.get("output_token_cost", 0.0)
	out_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cost_hbox.add_child(out_spin)
	vbox.add_child(cost_hbox)

	var editing_anthropic: bool = is_edit and existing_manager == SingletonObject.anthropic_model_manager
	var cache_rates := HBoxContainer.new()
	cache_rates.add_theme_constant_override("separation", 8)
	var cache_fields: Dictionary[String, LineEdit] = {}
	var cache_labels := {"cached_input_token_cost": "Cache read $/M", "cache_write_token_cost": "Cache write $/M"}
	for key: String in AnthropicProvider.CACHE_PRICE_KEYS:
		var label := Label.new()
		label.text = cache_labels[key]
		cache_rates.add_child(label)
		var field := LineEdit.new()
		field.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		field.placeholder_text = "Default"
		field.tooltip_text = "Leave blank to use the input price." if key == "cached_input_token_cost" else "Leave blank to use 1.25 times the input price for five-minute cache writes."
		var stored: Variant = existing_config.get(key)
		if stored is int or stored is float:
			var rate: float = stored
			if is_finite(rate) and rate >= 0.0:
				field.text = str(rate)
		cache_fields[key] = field
		cache_rates.add_child(field)
	cache_rates.visible = editing_anthropic or not is_edit
	if provider_option != null:
		provider_option.item_selected.connect(func(index: int) -> void:
			cache_rates.visible = provider_option.get_item_id(index) == 0
		)
	vbox.add_child(cache_rates)

	# Reasoning model checkbox
	var reasoning_check := CheckButton.new()
	reasoning_check.text = "Reasoning model"
	reasoning_check.button_pressed = existing_config.get("is_reasoning_model", false)
	vbox.add_child(reasoning_check)

	# Spacer
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vbox.add_child(spacer)

	# Buttons
	var sep := HSeparator.new()
	vbox.add_child(sep)
	var btn_hbox := HBoxContainer.new()
	btn_hbox.add_theme_constant_override("separation", 8)
	btn_hbox.alignment = BoxContainer.ALIGNMENT_END
	var cancel_btn := Button.new()
	cancel_btn.text = "Cancel"
	cancel_btn.pressed.connect(func(): win.queue_free())
	btn_hbox.add_child(cancel_btn)
	var save_btn := Button.new()
	save_btn.text = "Save"
	save_btn.pressed.connect(func():
		var model_name := id_edit.text.strip_edges()
		if model_name.is_empty():
			return

		var new_config: Dictionary = existing_config.duplicate(true) if is_edit else {}
		var selected_provider_id := -1 if is_edit else provider_option.get_selected_id()
		new_config.merge({
			"model_name": model_name,
			"display_name": dn_edit.text.strip_edges() if not dn_edit.text.strip_edges().is_empty() else model_name,
			"short_name": sn_edit.text.strip_edges() if not sn_edit.text.strip_edges().is_empty() else model_name.left(3).to_upper(),
			"input_token_cost": in_spin.value,
			"output_token_cost": out_spin.value,
			"is_reasoning_model": reasoning_check.button_pressed,
		}, true)
		if editing_anthropic or selected_provider_id == 0:
			for key: String in AnthropicProvider.CACHE_PRICE_KEYS:
				var field: LineEdit = cache_fields[key]
				var raw_rate := field.text.strip_edges()
				if raw_rate.is_empty():
					new_config.erase(key)
					continue
				var rate := raw_rate.to_float() if raw_rate.is_valid_float() else -1.0
				if not is_finite(rate) or rate < 0.0:
					SingletonObject.create_toast_notification("%s must be a non-negative number or blank." % cache_labels[key], ToastNotification.Type.ERROR)
					field.grab_focus()
					return
				new_config[key] = rate

		if selected_provider_id == 1 or (is_edit and existing_manager == SingletonObject.openai_model_manager):
			new_config["provider_kind"] = SingletonObject.classify_openai_model(model_name)
			if new_config["provider_kind"] == "image":
				new_config["supports_response_format"] = not SingletonObject.is_openai_image_model(model_name)

		# For Anthropic, also set api_model_id (used by generate_content)
		if is_edit:
			if editing_anthropic or existing_config.has("api_model_id"):
				new_config["api_model_id"] = model_name
			existing_manager.update_model(existing_config["id"], new_config)
		else:
			var manager = _get_manager_for_provider_index(selected_provider_id)
			if selected_provider_id == 0:  # Anthropic needs api_model_id
				new_config["api_model_id"] = model_name
			manager.add_model(new_config)

		_populate_custom_models()
		win.queue_free()
	)
	btn_hbox.add_child(save_btn)
	vbox.add_child(btn_hbox)

	add_child(win)
	win.popup_centered()


func _get_manager_for_provider_index(idx: int):
	match idx:
		0: return SingletonObject.anthropic_model_manager
		1: return SingletonObject.openai_model_manager
		2: return SingletonObject.google_model_manager
		3: return SingletonObject.local_model_manager
	return SingletonObject.anthropic_model_manager


func _on_browse_provider_pressed(provider_key: String) -> void:
	var api_key: String
	var manager
	var provider_label: String

	match provider_key:
		"anthropic":
			api_key = get_api_key(SingletonObject.API_PROVIDER.ANTHROPIC)
			manager = SingletonObject.anthropic_model_manager
			provider_label = "Anthropic"
		"openai":
			api_key = get_api_key(SingletonObject.API_PROVIDER.OPENAI)
			manager = SingletonObject.openai_model_manager
			provider_label = "OpenAI"
		"google":
			api_key = get_api_key(SingletonObject.API_PROVIDER.GOOGLE)
			manager = SingletonObject.google_model_manager
			provider_label = "Google"
		"chatgpt":
			var chatgpt_auth := SingletonObject.ChatGPTProviderScript.get_auth()
			if not chatgpt_auth.is_authenticated():
				chatgpt_auth.load_tokens()
			if not chatgpt_auth.is_authenticated():
				SingletonObject.ErrorDisplay("ChatGPT Not Connected", "Connect ChatGPT in Preferences before browsing ChatGPT models.", self)
				return
			api_key = "oauth"
			manager = SingletonObject.chatgpt_model_manager
			if manager == null:
				SingletonObject.ErrorDisplay("ChatGPT Models", "Model discovery is still starting. Try opening this browser again.", self)
				return
			provider_label = "ChatGPT"

	if api_key.strip_edges().is_empty():
		SingletonObject.ErrorDisplay("No API Key", "Please set your %s API key in the API Keys tab first." % provider_label, self)
		return

	_show_provider_browse_dialog(provider_key, provider_label, api_key, manager)


func _show_provider_browse_dialog(provider_key: String, provider_label: String, api_key: String, manager) -> void:
	var chatgpt_catalog: ChatGPTModelManager = manager if provider_key == "chatgpt" else null
	var win := Window.new()
	win.title = "Browse %s Models" % provider_label
	var ui_scale: float = get_tree().root.content_scale_factor
	win.content_scale_factor = ui_scale
	win.size = Vector2i(Vector2(620, 520) * ui_scale)
	win.close_requested.connect(func(): win.queue_free())

	var margin := MarginContainer.new()
	margin.anchors_preset = Control.PRESET_FULL_RECT
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_top", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_bottom", 12)
	win.add_child(margin)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	margin.add_child(vbox)

	# Search bar
	var search_hbox := HBoxContainer.new()
	var search_edit := LineEdit.new()
	search_edit.placeholder_text = "Search models..."
	search_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	search_hbox.add_child(search_edit)
	var refresh_btn := Button.new()
	refresh_btn.text = "Refresh"
	search_hbox.add_child(refresh_btn)
	vbox.add_child(search_hbox)

	# Model list (multi-select)
	var item_list := ItemList.new()
	item_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	item_list.select_mode = ItemList.SELECT_MULTI
	vbox.add_child(item_list)

	# Details label
	var details_label := Label.new()
	details_label.text = "Select one or more models to add."
	details_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	details_label.custom_minimum_size.y = 40
	vbox.add_child(details_label)

	# Status label
	var status_label := Label.new()
	status_label.text = "Loading models..."
	status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(status_label)

	# Buttons
	var btn_hbox := HBoxContainer.new()
	btn_hbox.alignment = BoxContainer.ALIGNMENT_END
	btn_hbox.add_theme_constant_override("separation", 8)
	var cancel_btn := Button.new()
	cancel_btn.text = "Cancel"
	cancel_btn.pressed.connect(func(): win.queue_free())
	btn_hbox.add_child(cancel_btn)
	var add_btn := Button.new()
	add_btn.text = "Add Selected"
	add_btn.disabled = true
	btn_hbox.add_child(add_btn)
	vbox.add_child(btn_hbox)

	add_child(win)
	win.popup_centered()

	var all_models: Array = []

	# Filter function
	var _filter_list := func(search_text: String):
		item_list.clear()
		add_btn.disabled = true
		details_label.text = "Select one or more models to add."
		var query := search_text.strip_edges().to_lower()
		for i in range(all_models.size()):
			var m: Dictionary = all_models[i]
			var display: String = m.get("display_name", "")
			var model_id: String = m.get("model_name", "")
			if query.is_empty() or query in display.to_lower() or query in model_id.to_lower():
				item_list.add_item("%s  —  %s" % [display, model_id])
				item_list.set_item_metadata(item_list.get_item_count() - 1, i)

	# Selection handler — update details and enable add button
	item_list.multi_selected.connect(func(_idx: int, _selected: bool):
		var selected := item_list.get_selected_items()
		add_btn.disabled = selected.is_empty()
		if selected.size() == 1:
			var model_idx: int = item_list.get_item_metadata(selected[0])
			var m: Dictionary = all_models[model_idx]
			details_label.text = _format_provider_model_details(provider_key, m)
		elif selected.size() > 1:
			details_label.text = "%d models selected" % selected.size()
		else:
			details_label.text = "Select one or more models to add."
	)

	# Add button — add all selected models
	add_btn.pressed.connect(func():
		var selected := item_list.get_selected_items()
		if selected.is_empty():
			return
		var added := 0
		var skipped := 0
		for sel_idx in selected:
			var model_idx: int = item_list.get_item_metadata(sel_idx)
			var m: Dictionary = all_models[model_idx].duplicate(true)
			# Check if already added
			var duplicate_key := "catalog_key" if provider_key == "chatgpt" else "model_name"
			var duplicate_value: String = str(m.get(duplicate_key, m.get("model_name", "")))
			var existing: Dictionary = manager.get_model_by_name(duplicate_key, duplicate_value)
			if not existing.is_empty():
				skipped += 1
				continue
			# Anthropic uses api_model_id for the API call
			if provider_key == "anthropic":
				m["api_model_id"] = m["model_name"]
			manager.add_model(m)
			added += 1
		_populate_custom_models()
		if skipped > 0:
			details_label.text = "Added %d model(s), %d already existed." % [added, skipped]
		else:
			win.queue_free()
	)

	# Search filter
	search_edit.text_changed.connect(func(text: String): _filter_list.call(text))

	if chatgpt_catalog != null:
		refresh_btn.tooltip_text = "Refresh now. Opening the browser revalidates a catalog older than five minutes."
		var show_catalog := func() -> void:
			var snapshot := chatgpt_catalog.catalog_snapshot()
			var choices: Array = snapshot.models
			if all_models != choices:
				all_models.assign(choices)
				_filter_list.call(search_edit.text)
			refresh_btn.disabled = not snapshot.connected or snapshot.refreshing
			status_label.text = _chatgpt_catalog_status(snapshot)
		chatgpt_catalog.catalog_changed.connect(show_catalog)
		win.tree_exiting.connect(func() -> void: chatgpt_catalog.catalog_changed.disconnect(show_catalog), CONNECT_ONE_SHOT)
		refresh_btn.pressed.connect(func() -> void: chatgpt_catalog.refresh_catalog(true))
		show_catalog.call()
		chatgpt_catalog.refresh_catalog()
		return

	# Fetch models
	var _do_fetch := func():
		status_label.text = "Loading models..."
		add_btn.disabled = true
		var fetched := await _fetch_provider_models(provider_key, api_key)
		if not is_instance_valid(win):
			return
		all_models.clear()
		all_models.append_array(fetched)
		_filter_list.call(search_edit.text)
		if all_models.is_empty():
			status_label.text = "No models found or API error."
		else:
			status_label.text = "%d models available" % all_models.size()

	refresh_btn.pressed.connect(func(): _do_fetch.call())
	_do_fetch.call()


func _chatgpt_catalog_status(snapshot: Dictionary) -> String:
	var error: String = snapshot.error
	var refreshed: int = snapshot.last_refreshed
	if refreshed == 0:
		return "Refreshing ChatGPT models…" if snapshot.refreshing else error
	var time := Time.get_datetime_string_from_unix_time(refreshed, true)
	var status := "%d models available. Last refreshed %s UTC." % [snapshot.count, time]
	if snapshot.stale:
		status = "Last known choices. " + status
	if snapshot.refreshing:
		status += " Refreshing…"
	elif not error.is_empty():
		status += " " + error
	return status


func _format_provider_model_details(provider_key: String, model: Dictionary) -> String:
	var details := "%s\nID: %s" % [model.get("display_name", ""), model.get("model_name", "")]
	if provider_key != "chatgpt":
		return details

	var extra: Array[String] = []
	var effort: String = str(model.get("default_reasoning_level", ""))
	if not effort.is_empty():
		extra.append("Reasoning effort: %s" % effort)

	var modalities: Array = model.get("input_modalities", [])
	if not modalities.is_empty():
		var modality_names := PackedStringArray()
		for modality in modalities:
			modality_names.append(str(modality))
		extra.append("Input: %s" % ", ".join(modality_names))

	if bool(model.get("supports_search_tool", false)):
		extra.append("Search tool: yes")
	if bool(model.get("supports_parallel_tool_calls", false)):
		extra.append("Parallel tools: yes")
	if ChatGPTModelManager.supports_image_generation(model):
		extra.append("Image generation: available")

	var description: String = str(model.get("reasoning_description", model.get("description", "")))
	if not description.is_empty():
		extra.append(description)

	if not extra.is_empty():
		details += "\n" + "\n".join(extra)
	return details


## Fetch available models from a provider's API. Returns array of config dicts.
func _fetch_provider_models(provider_key: String, api_key: String) -> Array:
	var http := HTTPRequest.new()
	add_child(http)

	var url: String
	var headers: Array

	match provider_key:
		"anthropic":
			url = "https://api.anthropic.com/v1/models?limit=100"
			headers = [
				"x-api-key: %s" % api_key,
				"anthropic-version: 2023-06-01",
			]
		"openai":
			url = "https://api.openai.com/v1/models"
			headers = [
				"Authorization: Bearer %s" % api_key,
			]
		"google":
			url = "https://generativelanguage.googleapis.com/v1beta/models?key=%s&pageSize=100" % api_key
			headers = []

	var err := http.request(url, headers, HTTPClient.METHOD_GET)
	if err != OK:
		http.queue_free()
		return []

	var result: Array = await http.request_completed
	http.queue_free()

	var response_code: int = result[1]
	var body: PackedByteArray = result[3]

	if response_code < 200 or response_code > 299:
		push_warning("[PreferencesPopup] %s API returned %d" % [provider_key, response_code])
		return []

	var data = JSON.parse_string(body.get_string_from_utf8())
	if not data is Dictionary:
		return []

	var models: Array = []

	match provider_key:
		"anthropic":
			for m in data.get("data", []):
				if not m is Dictionary:
					continue
				var model_id: String = m.get("id", "")
				var display: String = m.get("display_name", model_id)
				models.append({
					"model_name": model_id,
					"display_name": display,
					"short_name": _generate_provider_short_name(display, "A"),
				})
		"openai":
			for m in data.get("data", []):
				if not m is Dictionary:
					continue
				var model_id: String = m.get("id", "")
				var provider_kind := SingletonObject.classify_openai_model(model_id)
				if OpenAIImageProvider.is_retired(model_id):
					continue
				# Preserve chat filtering, but keep image models as a separate supported kind.
				if provider_kind == "image" or _is_openai_chat_model(model_id):
					models.append({
						"model_name": model_id,
						"display_name": model_id,
						"short_name": _generate_provider_short_name(model_id, "OA"),
						"provider_kind": provider_kind,
						"supports_response_format": provider_kind != "image",
					})
			# Sort alphabetically
			models.sort_custom(func(a, b): return a["model_name"] < b["model_name"])
		"google":
			for m in data.get("models", []):
				if not m is Dictionary:
					continue
				var full_name: String = m.get("name", "")
				var model_id := full_name.replace("models/", "")
				var display: String = m.get("displayName", model_id)
				# Filter to generative models
				var methods: Array = m.get("supportedGenerationMethods", [])
				if "generateContent" in methods:
					models.append({
						"model_name": model_id,
						"display_name": display,
						"short_name": _generate_provider_short_name(display, "G"),
					})

	return models


## Filter OpenAI models to only chat-capable ones
func _is_openai_chat_model(model_id: String) -> bool:
	if SingletonObject.classify_openai_model(model_id) != "chat":
		return false
	var exclude_prefixes := ["babbage-", "davinci-"]
	for prefix in exclude_prefixes:
		if model_id.begins_with(prefix):
			return false
	# Exclude fine-tune snapshots (contain "ft:" or long hash suffixes)
	if "ft:" in model_id:
		return false
	return true


## Generate a short name from a model display name
func _generate_provider_short_name(display: String, fallback: String) -> String:
	var words := display.replace("-", " ").replace(".", " ").split(" ")
	var short := ""
	for w in words:
		if not w.is_empty() and w[0].to_upper() != w[0].to_lower():  # is a letter
			short += w[0].to_upper()
		if short.length() >= 4:
			break
	return short if not short.is_empty() else fallback

#endregion Custom Models Tab


#region Tools Tab

const MCPServerInstallerScript := preload("res://Scripts/Services/MCP/MCPServerInstaller.gd")

var _tools_tab: VBoxContainer
var _python_env_option: OptionButton
var _python_envs_cache: Array[Dictionary] = []
## Whether a scan is running, and whether one has been started at all (the
## first starts when the Tools tab is first shown, never at startup).
var _python_scan_running := false
var _python_scanned := false
var _server_path_edits: Dictionary = {}  # server_name -> LineEdit
var _server_port_spins: Dictionary = {}  # server_name -> SpinBox
var _server_auto_connect_checks: Dictionary = {}  # server_name -> CheckButton
var _server_status_labels: Dictionary = {}  # server_name -> Label
var _server_connection_buttons: Dictionary = {}
var _server_installation_labels: Dictionary = {}
var _server_status_manager = null
var _tool_set_checks_container: VBoxContainer
var _auto_tool_check: CheckButton
var _tool_budget_spin: SpinBox
var _tool_idle_turns_spin: SpinBox
var _server_list_container: VBoxContainer
var _profile_checks_container: VBoxContainer
var _add_server_dialog_prefs: AddMCPServerDialog = null


func _create_tools_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_tools_tab = VBoxContainer.new()
	_tools_tab.name = "Tools"

	var margin := MarginContainer.new()
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	margin.add_theme_constant_override("margin_left", 10)
	margin.add_theme_constant_override("margin_top", 10)
	margin.add_theme_constant_override("margin_right", 10)
	margin.add_theme_constant_override("margin_bottom", 10)
	_tools_tab.add_child(margin)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var vbox := VBoxContainer.new()
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_theme_constant_override("separation", 8)
	scroll.add_child(vbox)

	# --- Python Environment Section ---
	var py_label := Label.new()
	py_label.text = "Python Environment"
	py_label.add_theme_font_size_override("font_size", 16)
	vbox.add_child(py_label)

	var py_hbox := HBoxContainer.new()
	py_hbox.add_theme_constant_override("separation", 8)
	vbox.add_child(py_hbox)

	_python_env_option = OptionButton.new()
	_python_env_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_python_env_option.item_selected.connect(_on_python_env_selected)
	py_hbox.add_child(_python_env_option)

	var refresh_btn := Button.new()
	refresh_btn.text = "Refresh"
	refresh_btn.tooltip_text = "Re-scan for Python environments"
	refresh_btn.pressed.connect(_refresh_python_envs)
	py_hbox.add_child(refresh_btn)

	vbox.add_child(HSeparator.new())

	# --- Automatic Tool Management ---
	var atm_header := Label.new()
	atm_header.text = "Tool Token Management"
	atm_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(atm_header)

	_auto_tool_check = CheckButton.new()
	_auto_tool_check.text = "Automatic tool management (reduces token usage ~95%)"
	_auto_tool_check.tooltip_text = "When enabled, only active tools are sent to the LLM. Tools are discovered via minerva_tool_search and pruned when idle. Dramatically reduces token costs for agents."
	_auto_tool_check.toggled.connect(_on_auto_tool_toggled)
	vbox.add_child(_auto_tool_check)

	var atm_desc := Label.new()
	atm_desc.text = "LLM agents use minerva_tool_search to discover tools on demand instead of receiving all ~170 tool schemas upfront."
	atm_desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	atm_desc.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	atm_desc.add_theme_font_size_override("font_size", 11)
	vbox.add_child(atm_desc)

	var budget_row := HBoxContainer.new()
	budget_row.add_theme_constant_override("separation", 8)
	vbox.add_child(budget_row)
	var budget_lbl := Label.new()
	budget_lbl.text = "Token budget:"
	budget_lbl.custom_minimum_size = Vector2(140, 0)
	budget_row.add_child(budget_lbl)
	_tool_budget_spin = SpinBox.new()
	_tool_budget_spin.min_value = 500
	_tool_budget_spin.max_value = 50000
	_tool_budget_spin.step = 500
	_tool_budget_spin.value = ToolBudgetManager.DEFAULT_BUDGET
	_tool_budget_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_tool_budget_spin.value_changed.connect(_on_tool_budget_changed)
	budget_row.add_child(_tool_budget_spin)

	var idle_row := HBoxContainer.new()
	idle_row.add_theme_constant_override("separation", 8)
	vbox.add_child(idle_row)
	var idle_lbl := Label.new()
	idle_lbl.text = "Evict idle tools after N turns (0=off):"
	idle_lbl.custom_minimum_size = Vector2(140, 0)
	idle_row.add_child(idle_lbl)
	_tool_idle_turns_spin = SpinBox.new()
	_tool_idle_turns_spin.min_value = 0
	_tool_idle_turns_spin.max_value = 100
	_tool_idle_turns_spin.step = 1
	_tool_idle_turns_spin.value = ToolBudgetManager.DEFAULT_MAX_IDLE_TURNS
	_tool_idle_turns_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_tool_idle_turns_spin.value_changed.connect(_on_tool_idle_turns_changed)
	idle_row.add_child(_tool_idle_turns_spin)

	vbox.add_child(HSeparator.new())

	# --- Tool Sets Section ---
	var ts_label := Label.new()
	ts_label.text = "Default tool sets"
	ts_label.tooltip_text = "Inherited by chats without an explicit selection or skill-defined tool sets."
	ts_label.add_theme_font_size_override("font_size", 16)
	vbox.add_child(ts_label)

	var ts_desc := Label.new()
	ts_desc.text = "Enable or disable tool groups for internal MCP consumers. Empty = all enabled."
	ts_desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(ts_desc)

	_tool_set_checks_container = VBoxContainer.new()
	vbox.add_child(_tool_set_checks_container)

	vbox.add_child(HSeparator.new())

	# --- MCP Servers Section (dynamic from config) ---
	var servers_header_hbox := HBoxContainer.new()
	servers_header_hbox.add_theme_constant_override("separation", 8)
	vbox.add_child(servers_header_hbox)

	var servers_header := Label.new()
	servers_header.text = "MCP Servers"
	servers_header.add_theme_font_size_override("font_size", 16)
	servers_header.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	servers_header_hbox.add_child(servers_header)

	var add_server_btn := Button.new()
	add_server_btn.text = "Add Server..."
	add_server_btn.pressed.connect(_on_add_server_button_pressed)
	servers_header_hbox.add_child(add_server_btn)

	_server_list_container = VBoxContainer.new()
	vbox.add_child(_server_list_container)

	vbox.add_child(HSeparator.new())

	# --- Profiles Section ---
	var profiles_label := Label.new()
	profiles_label.text = "Tool Profiles"
	profiles_label.add_theme_font_size_override("font_size", 16)
	vbox.add_child(profiles_label)

	var profiles_desc := Label.new()
	profiles_desc.text = "Profiles control which tool groups and MCP servers are active by default. Per-agent and per-chat settings override global profiles."
	profiles_desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(profiles_desc)

	_profile_checks_container = VBoxContainer.new()
	vbox.add_child(_profile_checks_container)

	tab_container.add_child(_tools_tab)
	_tools_tab.visibility_changed.connect(_on_tools_tab_visibility_changed)

	# Load current values; the Python scan waits until the tab is shown.
	_load_tools_settings()
	_show_python_envs()


## Load tools settings from MCPConfig
func _load_tools_settings() -> void:
	var config := MCPConfig.new()
	config.load_config()

	# Build dynamic server list
	_rebuild_server_list(config)

	# Per-server settings (for servers that have UI controls)
	for server_name in _server_path_edits:
		var path := config.get_installation_path(server_name)
		_server_path_edits[server_name].text = path

		var port := config.get_server_port(server_name)
		_server_port_spins[server_name].value = port

		var server_cfg = config.get_server(server_name)
		if server_cfg:
			_server_auto_connect_checks[server_name].button_pressed = server_cfg.auto_connect

		# Installation is separate from live transport state.
		if _server_installation_labels.has(server_name):
			if config.is_server_installed(server_name):
				_server_installation_labels[server_name].text = "Installed"
				_server_installation_labels[server_name].add_theme_color_override("font_color", Color(0.4, 0.8, 0.4))
			else:
				_server_installation_labels[server_name].text = "Not installed"
				_server_installation_labels[server_name].add_theme_color_override("font_color", Color(0.8, 0.4, 0.4))

	# Auto tool management
	if _auto_tool_check:
		var atm_enabled: bool = SingletonObject.config_file.get_value("Tools", "auto_tool_management", true)
		_auto_tool_check.button_pressed = atm_enabled
		var budget: int = SingletonObject.config_file.get_value("Tools", "tool_token_budget", ToolBudgetManager.DEFAULT_BUDGET)
		_tool_budget_spin.value = budget
		var idle_turns: int = SingletonObject.config_file.get_value("Tools", "tool_max_idle_turns", ToolBudgetManager.DEFAULT_MAX_IDLE_TURNS)
		_tool_idle_turns_spin.value = idle_turns
	# Tool sets
	_refresh_tool_set_checks()

	# Skills
	_rebuild_skill_checks()


## Build the dynamic server list in the Tools tab
func _rebuild_server_list(config: MCPConfig) -> void:
	if not _server_list_container:
		return

	# Clear existing
	for child in _server_list_container.get_children():
		child.queue_free()
	_server_path_edits.clear()
	_server_port_spins.clear()
	_server_auto_connect_checks.clear()
	_server_status_labels.clear()
	_server_connection_buttons.clear()
	_server_installation_labels.clear()

	var mcp = SingletonObject.mcp_manager
	_ensure_server_status_signals(mcp)

	for server_cfg in config.servers:
		var server_name: String = server_cfg.name
		var display_name: String = MCPKnownServers.get_display_name(server_name)
		var is_known := MCPKnownServers.is_known(server_name)
		var is_user := server_cfg.origin == "user"

		# Header row with name and status
		var header_hbox := HBoxContainer.new()
		header_hbox.add_theme_constant_override("separation", 8)
		_server_list_container.add_child(header_hbox)

		var s_label := Label.new()
		s_label.text = display_name
		s_label.add_theme_font_size_override("font_size", 14)
		s_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		header_hbox.add_child(s_label)

		# Connection status
		var connected = mcp and mcp.is_server_connected(server_name)
		var status_label := Label.new()
		var diagnostic: Dictionary = mcp.get_server_diagnostic(server_name, server_cfg.type) \
			if mcp and mcp.has_method("get_server_diagnostic") else {
				"state": "connected" if connected else "disconnected", "transport": server_cfg.type}
		status_label.text = ServerDiagnostics.status_text(diagnostic)
		status_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
		header_hbox.add_child(status_label)
		_server_status_labels[server_name] = status_label

		# Connect/Disconnect button
		var conn_btn := Button.new()
		conn_btn.text = "Disconnect" if connected else "Connect"
		conn_btn.pressed.connect(_on_server_connect_toggle.bind(server_name, conn_btn, status_label))
		header_hbox.add_child(conn_btn)
		_server_connection_buttons[server_name] = conn_btn

		# Remove button (user servers only)
		if is_user:
			var remove_btn := Button.new()
			remove_btn.text = "Remove"
			remove_btn.pressed.connect(_on_server_remove.bind(server_name))
			header_hbox.add_child(remove_btn)

		# Connection info row
		var info_hbox := HBoxContainer.new()
		info_hbox.add_theme_constant_override("separation", 6)
		_server_list_container.add_child(info_hbox)

		var info_label := Label.new()
		if server_cfg.type == "stdio":
			var cmd_display := server_cfg.command
			if not server_cfg.args.is_empty():
				cmd_display += " " + " ".join(server_cfg.args)
			info_label.text = "  STDIO: %s" % cmd_display
		else:
			var type_prefix := "WS" if server_cfg.type == "websocket" else "HTTP"
			info_label.text = "  %s: %s" % [type_prefix, server_cfg.url]
		info_label.add_theme_color_override("font_color", Color(0.5, 0.5, 0.5))
		info_hbox.add_child(info_label)

		if is_known and MCPKnownServers.is_installable(server_name):
			var installation_label := Label.new()
			installation_label.text = "Installed" if config.is_server_installed(server_name) else "Not installed"
			installation_label.add_theme_color_override("font_color", Color(0.5, 0.5, 0.5))
			info_hbox.add_child(installation_label)
			_server_installation_labels[server_name] = installation_label

		# Known servers get installation path, port, browse controls
		if is_known and MCPKnownServers.is_installable(server_name):
			var path_hbox := HBoxContainer.new()
			path_hbox.add_theme_constant_override("separation", 6)
			_server_list_container.add_child(path_hbox)

			var path_label := Label.new()
			path_label.text = "Path:"
			path_label.custom_minimum_size.x = 40
			path_hbox.add_child(path_label)

			var path_edit := LineEdit.new()
			path_edit.editable = false
			path_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			path_edit.placeholder_text = "Not set"
			path_hbox.add_child(path_edit)
			_server_path_edits[server_name] = path_edit

			var browse_btn := Button.new()
			browse_btn.text = "Browse..."
			browse_btn.pressed.connect(_on_tools_browse_pressed.bind(server_name))
			path_hbox.add_child(browse_btn)

			var clear_btn := Button.new()
			clear_btn.text = "Clear"
			clear_btn.pressed.connect(_on_tools_clear_path_pressed.bind(server_name))
			path_hbox.add_child(clear_btn)

			# Port
			var port_hbox := HBoxContainer.new()
			port_hbox.add_theme_constant_override("separation", 6)
			_server_list_container.add_child(port_hbox)

			var port_label := Label.new()
			port_label.text = "Port:"
			port_label.custom_minimum_size.x = 40
			port_hbox.add_child(port_label)

			var port_spin := SpinBox.new()
			port_spin.min_value = 1024
			port_spin.max_value = 65535
			port_spin.value = config.get_server_port(server_name)
			port_spin.value_changed.connect(_on_tools_port_changed.bind(server_name))
			port_hbox.add_child(port_spin)
			_server_port_spins[server_name] = port_spin

		# Auto-connect
		var auto_check := CheckButton.new()
		auto_check.text = "Auto-connect on startup"
		auto_check.button_pressed = server_cfg.auto_connect
		auto_check.toggled.connect(_on_tools_auto_connect_toggled.bind(server_name))
		_server_list_container.add_child(auto_check)
		_server_auto_connect_checks[server_name] = auto_check

		_server_list_container.add_child(HSeparator.new())


## Handle connect/disconnect toggle from preferences
func _on_server_connect_toggle(server_name: String, btn: Button, status_label: Label) -> void:
	var mcp = SingletonObject.mcp_manager
	if not mcp:
		return
	if mcp.is_server_connected(server_name):
		var retirement: Dictionary = mcp.disconnect_server(server_name)
		if retirement.get("error"):
			_refresh_server_status_label(server_name)
			return
		btn.text = "Connect"
	else:
		status_label.text = ServerDiagnostics.status_text(
			{"state": "connecting", "transport": mcp.config.get_server(server_name).type})
		var err = await mcp.connect_server(server_name)
		if not is_instance_valid(btn) or not is_instance_valid(status_label) \
				or _server_status_labels.get(server_name) != status_label:
			return
		if err == OK:
			btn.text = "Disconnect"
	_refresh_server_status_label(server_name)


func _ensure_server_status_signals(mcp) -> void:
	if _server_status_manager == mcp:
		return
	if is_instance_valid(_server_status_manager):
		for signal_name in [&"server_connected", &"server_disconnected", &"server_error"]:
			var callback := Callable(self, "_on_server_status_signal")
			if _server_status_manager.is_connected(signal_name, callback):
				_server_status_manager.disconnect(signal_name, callback)
	_server_status_manager = mcp
	if not is_instance_valid(mcp):
		return
	for signal_name in [&"server_connected", &"server_disconnected", &"server_error"]:
		mcp.connect(signal_name, Callable(self, "_on_server_status_signal"))


func _on_server_status_signal(server_name: String, _detail: String = "") -> void:
	_refresh_server_status_label(server_name)


func _refresh_server_status_label(server_name: String) -> void:
	var label: Label = _server_status_labels.get(server_name)
	var button: Button = _server_connection_buttons.get(server_name)
	var mcp = SingletonObject.mcp_manager
	if not is_instance_valid(label) or not is_instance_valid(mcp):
		return
	var server_cfg = mcp.config.get_server(server_name) if mcp.config else null
	if server_cfg == null:
		return
	label.text = ServerDiagnostics.status_text(
		mcp.get_server_diagnostic(server_name, server_cfg.type))
	if is_instance_valid(button):
		button.text = "Disconnect" if mcp.is_server_connected(server_name) else "Connect"


## Handle remove user server from preferences
func _on_server_remove(server_name: String) -> void:
	var mcp = SingletonObject.mcp_manager
	if not mcp:
		return
	var retirement: Dictionary = mcp.remove_server_at_runtime(server_name)
	if retirement.get("error"):
		SingletonObject.create_toast_notification(str(retirement.error), ToastNotification.Type.ERROR)
		return
	_load_tools_settings()


## Handle Add Server button in preferences
func _on_add_server_button_pressed() -> void:
	if not _add_server_dialog_prefs:
		_add_server_dialog_prefs = AddMCPServerDialog.new()
		_add_server_dialog_prefs.server_added.connect(_on_prefs_server_added)
		get_tree().root.add_child(_add_server_dialog_prefs)
	_add_server_dialog_prefs.reset()
	_add_server_dialog_prefs.popup_centered()


func _on_prefs_server_added(config_data: Dictionary) -> void:
	var mcp = SingletonObject.mcp_manager
	if not mcp:
		return

	var transport: String = config_data.get("type", "http")
	var server_config: MCPConfig.ServerConfig
	if transport == "stdio":
		var cmd_args := PackedStringArray()
		for arg in config_data.get("args", []):
			cmd_args.append(str(arg))
		server_config = MCPConfig.ServerConfig.create_stdio(
			config_data.get("name", ""), config_data.get("command", ""), cmd_args
		)
		var wd: String = config_data.get("working_directory", "")
		if not wd.is_empty():
			server_config.working_directory = wd
	else:
		server_config = MCPConfig.ServerConfig.new(
			config_data.get("name", ""), transport, config_data.get("url", "")
		)
	server_config.auto_connect = config_data.get("auto_connect", false)
	server_config.origin = "user"
	server_config.persistent = config_data.get("persistent", true)
	var endpoint: String = config_data.get("mcp_endpoint", "")
	if not endpoint.is_empty():
		server_config.mcp_endpoint = endpoint

	await mcp.add_server_at_runtime(server_config, true)
	_load_tools_settings()


## Build profile checkboxes from SkillManager
func _rebuild_skill_checks() -> void:
	if not _profile_checks_container:
		return

	for child in _profile_checks_container.get_children():
		child.queue_free()

	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	for profile in skill_manager.get_profiles():
		var hbox := HBoxContainer.new()
		hbox.add_theme_constant_override("separation", 8)
		_profile_checks_container.add_child(hbox)

		var check := CheckButton.new()
		check.text = profile.name
		check.tooltip_text = profile.description
		check.button_pressed = skill_manager.is_active(profile.id)
		check.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		check.toggled.connect(_on_profile_toggled.bind(profile.id))
		hbox.add_child(check)

		if not profile.tool_sets.is_empty():
			var tools_label := Label.new()
			tools_label.text = "[%s]" % ", ".join(profile.tool_sets)
			tools_label.add_theme_color_override("font_color", Color(0.5, 0.5, 0.5))
			tools_label.add_theme_font_size_override("font_size", 11)
			hbox.add_child(tools_label)
		else:
			var all_label := Label.new()
			all_label.text = "[all tools]"
			all_label.add_theme_color_override("font_color", Color(0.5, 0.5, 0.5))
			all_label.add_theme_font_size_override("font_size", 11)
			hbox.add_child(all_label)


func _on_profile_toggled(enabled: bool, skill_id: String) -> void:
	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	var mcp = SingletonObject.mcp_manager
	if enabled:
		skill_manager.activate_skill(skill_id, mcp)
	else:
		skill_manager.deactivate_skill(skill_id, mcp)


func _on_tools_tab_visibility_changed() -> void:
	if not _python_scanned and _tools_tab.is_visible_in_tree():
		_refresh_python_envs()


## Re-scan for Python environments. The scan runs external tools, each
## bounded, without blocking frames (MCPServerInstaller.detect_python_environments);
## the dropdown is disabled and says so meanwhile.
func _refresh_python_envs() -> void:
	if _python_scan_running:
		return
	_python_scan_running = true
	_python_scanned = true
	_python_env_option.clear()
	_python_env_option.add_item("Detecting Python environments…", 0)
	_python_env_option.disabled = true
	var found: Array[Dictionary] = await MCPServerInstallerScript.detect_python_environments()
	_python_scan_running = false
	if not is_instance_valid(_python_env_option):
		return
	_python_envs_cache = found
	_python_env_option.disabled = false
	_show_python_envs()


## Fill the dropdown from the last scan (none yet: just Auto and the saved
## choice) and select the saved choice.
func _show_python_envs() -> void:
	_python_env_option.clear()
	_python_env_option.add_item("Auto (recommended)", 0)

	for i in range(_python_envs_cache.size()):
		var env: Dictionary = _python_envs_cache[i]
		_python_env_option.add_item("%s — %s" % [env["name"], env["path"]], i + 1)

	# Select current setting
	var config := MCPConfig.new()
	config.load_config()
	if config.python_environment == "auto" or config.python_environment.is_empty():
		_python_env_option.select(0)
	else:
		# Find matching env
		for i in range(_python_envs_cache.size()):
			if _python_envs_cache[i]["path"] == config.python_environment:
				_python_env_option.select(i + 1)
				return
		# Not found in list — add as custom entry
		_python_env_option.add_item("Custom: %s" % config.python_environment, _python_envs_cache.size() + 1)
		_python_env_option.select(_python_env_option.item_count - 1)


func _on_python_env_selected(index: int) -> void:
	var config := MCPConfig.new()
	config.load_config()

	if index == 0:
		config.python_environment = "auto"
	else:
		var env_idx := index - 1
		if env_idx >= 0 and env_idx < _python_envs_cache.size():
			config.python_environment = _python_envs_cache[env_idx]["path"]

	config.save_config()


func _on_auto_tool_toggled(enabled: bool) -> void:
	SingletonObject.save_to_config_file("Tools", "auto_tool_management", enabled)
	var mcp: MCPManager = SingletonObject.get("mcp_manager")
	if mcp and mcp.minerva_server:
		mcp.minerva_server.auto_tool_management = enabled
		if enabled:
			mcp.minerva_server.get_tool_budget().reset()
			for history: ServiceHistory in SingletonObject.ChatList:
				if history is ChatHistory:
					var chat: ChatHistory = history
					if chat.tool_budget_manager != null:
						chat.tool_budget_manager.reset()


func _on_tool_budget_changed(value: float) -> void:
	SingletonObject.save_to_config_file("Tools", "tool_token_budget", int(value))
	var mcp: MCPManager = SingletonObject.get("mcp_manager")
	if mcp and mcp.minerva_server:
		mcp.minerva_server.set_tool_budget(int(value))
		for history: ServiceHistory in SingletonObject.ChatList:
			if history is ChatHistory:
				var chat: ChatHistory = history
				if chat.tool_budget_manager != null:
					chat.tool_budget_manager.set_budget(int(value))


func _on_tool_idle_turns_changed(value: float) -> void:
	SingletonObject.save_to_config_file("Tools", "tool_max_idle_turns", int(value))
	var mcp: MCPManager = SingletonObject.get("mcp_manager")
	if mcp and mcp.minerva_server:
		mcp.minerva_server.set_tool_idle_turns(int(value))
		for history: ServiceHistory in SingletonObject.ChatList:
			if history is ChatHistory:
				var chat: ChatHistory = history
				if chat.tool_budget_manager != null:
					chat.tool_budget_manager.set_max_idle_turns(int(value))



## Preferences edit defaults only; per-chat overrides belong to the chat controls.
func _refresh_tool_set_checks() -> void:
	for child in _tool_set_checks_container.get_children():
		child.queue_free()
	var manager: MCPManager = SingletonObject.mcp_manager
	if manager == null:
		var note: Label = Label.new()
		note.text = "Tool sets not available (MCP not initialized)"
		_tool_set_checks_container.add_child(note)
		return
	var counts: Dictionary = manager.get_tool_set_counts()
	if counts.is_empty():
		var note: Label = Label.new()
		note.text = "No tool sets registered"
		_tool_set_checks_container.add_child(note)
		return
	var enabled: Array[String] = manager.get_default_tool_sets()
	var names: Array[String] = []
	names.assign(counts.keys())
	names.sort()
	for tool_set_key: String in names:
		var check: CheckButton = CheckButton.new()
		check.text = "%s (%d tools)" % [tool_set_key, counts[tool_set_key]]
		check.button_pressed = enabled.is_empty() or tool_set_key in enabled
		check.toggled.connect(_on_tool_set_check_toggled.bind(tool_set_key))
		_tool_set_checks_container.add_child(check)


func _on_tool_set_check_toggled(toggled_on: bool, tool_set_name: String) -> void:
	var manager: MCPManager = SingletonObject.mcp_manager
	if manager == null:
		return
	var settings: MCPConfig = manager.config
	var sets: Array[String] = settings.enabled_tool_groups.duplicate()
	var counts: Dictionary = manager.get_tool_set_counts()
	if sets.is_empty():
		sets.assign(counts.keys())
	if toggled_on and tool_set_name not in sets:
		sets.erase("meta")
		sets.append(tool_set_name)
	elif not toggled_on:
		sets.erase(tool_set_name)
	var all_enabled: bool = true
	for tool_set_key: String in counts:
		if tool_set_key not in sets:
			all_enabled = false
			break
	if all_enabled:
		sets.clear()
	elif sets.is_empty():
		sets.append("meta")
	settings.enabled_tool_groups = sets
	settings.save_config()
	manager.tools_refreshed.emit()


## Browse for server installation directory
func _on_tools_browse_pressed(server_name: String) -> void:
	var dialog := FileDialog.new()
	dialog.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	dialog.title = "Locate %s Installation" % server_name.capitalize()
	dialog.access = FileDialog.ACCESS_FILESYSTEM
	dialog.min_size = Vector2i(600, 400)

	dialog.dir_selected.connect(func(path: String) -> void:
		_on_tools_dir_selected(server_name, path)
		dialog.queue_free()
	)
	dialog.canceled.connect(func() -> void:
		dialog.queue_free()
	)

	get_tree().root.add_child(dialog)
	dialog.popup_centered()


func _on_tools_dir_selected(server_name: String, path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		SingletonObject.create_toast_notification("Directory does not exist", ToastNotification.Type.ERROR)
		return

	# Validate
	if not _validate_tools_server_dir(server_name, path):
		return

	var config := MCPConfig.new()
	config.load_config()
	config.set_installation_path(server_name, path)
	config.save_config()

	_server_path_edits[server_name].text = path
	_server_installation_labels[server_name].text = "Installed"
	_server_installation_labels[server_name].add_theme_color_override("font_color", Color(0.4, 0.8, 0.4))

	SingletonObject.create_toast_notification(
		"%s: Installation registered" % server_name.capitalize(),
		ToastNotification.Type.SUCCESS
	)


## Validate server directory (shared logic)
static func _validate_tools_server_dir(server_name: String, path: String) -> bool:
	# Check for server-specific validation file from registry
	var validation_file := MCPKnownServers.get_validation_file(server_name)
	if not validation_file.is_empty():
		if not FileAccess.file_exists(path.path_join(validation_file)):
			var display := MCPKnownServers.get_display_name(server_name)
			SingletonObject.create_toast_notification(
				"Not a valid %s directory — missing %s" % [display, validation_file],
				ToastNotification.Type.ERROR)
			return false
		return true

	# Fallback: check for setup.py or pyproject.toml (standard Python packages)
	if MCPKnownServers.is_known(server_name):
		if not FileAccess.file_exists(path.path_join("setup.py")) and not FileAccess.file_exists(path.path_join("pyproject.toml")):
			var display := MCPKnownServers.get_display_name(server_name)
			SingletonObject.create_toast_notification(
				"Not a valid %s directory — missing setup.py or pyproject.toml" % display,
				ToastNotification.Type.ERROR)
			return false
	return true


func _on_tools_clear_path_pressed(server_name: String) -> void:
	var config := MCPConfig.new()
	config.load_config()
	config.installation_paths.erase(server_name)
	config.save_config()

	_server_path_edits[server_name].text = ""
	_server_installation_labels[server_name].text = "Not installed"
	_server_installation_labels[server_name].add_theme_color_override("font_color", Color(0.8, 0.4, 0.4))

	SingletonObject.create_toast_notification(
		"%s: Installation path cleared" % server_name.capitalize(),
		ToastNotification.Type.WARNING
	)


func _on_tools_port_changed(value: float, server_name: String) -> void:
	var config := MCPConfig.new()
	config.load_config()
	config.set_server_port(server_name, int(value))
	config.save_config()


func _on_tools_auto_connect_toggled(toggled_on: bool, server_name: String) -> void:
	var config := MCPConfig.new()
	config.load_config()
	var server_cfg = config.get_server(server_name)
	if server_cfg:
		server_cfg.auto_connect = toggled_on
		config.save_config()

#endregion Tools Tab


#region Skills Tab

var _skills_tab: VBoxContainer
var _skills_list_container: VBoxContainer
var _selected_skill_id: String = ""
var _skill_name_edit: LineEdit
var _skill_desc_edit: LineEdit
var _skill_instructions_edit: TextEdit
var _skill_exec_path_edit: LineEdit
var _skill_exec_args_edit: LineEdit
var _skill_exec_desc_edit: LineEdit
var _skill_exec_dir_edit: LineEdit
var _skill_active_check: CheckButton
var _skill_detail_container: VBoxContainer


func _create_skills_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_skills_tab = VBoxContainer.new()
	_skills_tab.name = "Skills"

	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 8)
	margin.add_theme_constant_override("margin_right", 8)
	margin.add_theme_constant_override("margin_top", 8)
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_skills_tab.add_child(margin)

	var hsplit := HSplitContainer.new()
	hsplit.size_flags_vertical = Control.SIZE_EXPAND_FILL
	margin.add_child(hsplit)

	# --- Left: Skill list ---
	var left_vbox := VBoxContainer.new()
	left_vbox.custom_minimum_size = Vector2(200, 0)
	left_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	left_vbox.size_flags_stretch_ratio = 0.3
	hsplit.add_child(left_vbox)

	var list_header := Label.new()
	list_header.text = "Skills"
	list_header.add_theme_font_size_override("font_size", 16)
	left_vbox.add_child(list_header)

	_skills_list_container = VBoxContainer.new()
	_skills_list_container.size_flags_vertical = Control.SIZE_EXPAND_FILL
	left_vbox.add_child(_skills_list_container)

	var btn_row := HBoxContainer.new()
	btn_row.add_theme_constant_override("separation", 4)
	left_vbox.add_child(btn_row)

	var add_btn := Button.new()
	add_btn.text = "New Skill"
	add_btn.pressed.connect(_on_new_skill_pressed)
	btn_row.add_child(add_btn)

	var remove_btn := Button.new()
	remove_btn.text = "Remove"
	remove_btn.pressed.connect(_on_remove_selected_skill)
	btn_row.add_child(remove_btn)

	# --- Right: Skill detail editor ---
	_skill_detail_container = VBoxContainer.new()
	_skill_detail_container.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_detail_container.size_flags_stretch_ratio = 0.7
	_skill_detail_container.add_theme_constant_override("separation", 6)
	hsplit.add_child(_skill_detail_container)

	# Name
	var name_row := HBoxContainer.new()
	_skill_detail_container.add_child(name_row)
	var name_lbl := Label.new()
	name_lbl.text = "Name:"
	name_lbl.custom_minimum_size = Vector2(120, 0)
	name_row.add_child(name_lbl)
	_skill_name_edit = LineEdit.new()
	_skill_name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_name_edit.text_changed.connect(_on_skill_field_changed)
	name_row.add_child(_skill_name_edit)

	# Description
	var desc_row := HBoxContainer.new()
	_skill_detail_container.add_child(desc_row)
	var desc_lbl := Label.new()
	desc_lbl.text = "Description:"
	desc_lbl.custom_minimum_size = Vector2(120, 0)
	desc_row.add_child(desc_lbl)
	_skill_desc_edit = LineEdit.new()
	_skill_desc_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_desc_edit.text_changed.connect(_on_skill_field_changed)
	desc_row.add_child(_skill_desc_edit)

	# Active toggle
	_skill_active_check = CheckButton.new()
	_skill_active_check.text = "Active"
	_skill_active_check.toggled.connect(_on_skill_active_toggled)
	_skill_detail_container.add_child(_skill_active_check)

	# Instructions
	var instr_lbl := Label.new()
	instr_lbl.text = "Instructions (injected into system prompt):"
	_skill_detail_container.add_child(instr_lbl)

	_skill_instructions_edit = TextEdit.new()
	_skill_instructions_edit.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_skill_instructions_edit.custom_minimum_size = Vector2(0, 200)
	_skill_instructions_edit.placeholder_text = "Write instructions in markdown that teach the LLM this skill..."
	_skill_instructions_edit.text_changed.connect(_on_skill_instructions_changed)
	_skill_detail_container.add_child(_skill_instructions_edit)

	# Executable section
	var exec_sep := HSeparator.new()
	_skill_detail_container.add_child(exec_sep)

	var exec_header := Label.new()
	exec_header.text = "Executable (optional — registers as an LLM tool)"
	exec_header.add_theme_font_size_override("font_size", 13)
	_skill_detail_container.add_child(exec_header)

	# Executable path
	var exec_path_row := HBoxContainer.new()
	_skill_detail_container.add_child(exec_path_row)
	var exec_path_lbl := Label.new()
	exec_path_lbl.text = "Path:"
	exec_path_lbl.custom_minimum_size = Vector2(120, 0)
	exec_path_row.add_child(exec_path_lbl)
	_skill_exec_path_edit = LineEdit.new()
	_skill_exec_path_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_exec_path_edit.placeholder_text = "/path/to/script.sh"
	_skill_exec_path_edit.text_changed.connect(_on_skill_field_changed)
	exec_path_row.add_child(_skill_exec_path_edit)

	# Executable args
	var exec_args_row := HBoxContainer.new()
	_skill_detail_container.add_child(exec_args_row)
	var exec_args_lbl := Label.new()
	exec_args_lbl.text = "Default args:"
	exec_args_lbl.custom_minimum_size = Vector2(120, 0)
	exec_args_row.add_child(exec_args_lbl)
	_skill_exec_args_edit = LineEdit.new()
	_skill_exec_args_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_exec_args_edit.placeholder_text = "--flag value (space-separated)"
	_skill_exec_args_edit.text_changed.connect(_on_skill_field_changed)
	exec_args_row.add_child(_skill_exec_args_edit)

	# Executable description
	var exec_desc_row := HBoxContainer.new()
	_skill_detail_container.add_child(exec_desc_row)
	var exec_desc_lbl := Label.new()
	exec_desc_lbl.text = "Tool description:"
	exec_desc_lbl.custom_minimum_size = Vector2(120, 0)
	exec_desc_row.add_child(exec_desc_lbl)
	_skill_exec_desc_edit = LineEdit.new()
	_skill_exec_desc_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_exec_desc_edit.placeholder_text = "What the executable does (shown to LLM)"
	_skill_exec_desc_edit.text_changed.connect(_on_skill_field_changed)
	exec_desc_row.add_child(_skill_exec_desc_edit)

	# Executable working dir
	var exec_dir_row := HBoxContainer.new()
	_skill_detail_container.add_child(exec_dir_row)
	var exec_dir_lbl := Label.new()
	exec_dir_lbl.text = "Working dir:"
	exec_dir_lbl.custom_minimum_size = Vector2(120, 0)
	exec_dir_row.add_child(exec_dir_lbl)
	_skill_exec_dir_edit = LineEdit.new()
	_skill_exec_dir_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_skill_exec_dir_edit.placeholder_text = "/optional/working/directory"
	_skill_exec_dir_edit.text_changed.connect(_on_skill_field_changed)
	exec_dir_row.add_child(_skill_exec_dir_edit)

	tab_container.add_child(_skills_tab)

	_rebuild_skills_list()
	_show_skill_detail("")  # Empty state


func _rebuild_skills_list() -> void:
	if not _skills_list_container:
		return

	for child in _skills_list_container.get_children():
		child.queue_free()

	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	for skill in skill_manager.get_skills_only():
		var btn := Button.new()
		btn.text = skill.name
		btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
		btn.flat = _selected_skill_id != skill.id
		if _selected_skill_id == skill.id:
			btn.add_theme_color_override("font_color", Color(0.3, 0.7, 1.0))
		btn.pressed.connect(_on_skill_list_selected.bind(skill.id))
		_skills_list_container.add_child(btn)


func _on_skill_list_selected(skill_id: String) -> void:
	_save_current_skill()
	_selected_skill_id = skill_id
	_show_skill_detail(skill_id)
	_rebuild_skills_list()


func _show_skill_detail(skill_id: String) -> void:
	if not _skill_detail_container:
		return

	var skill_manager = SingletonObject.get_skill_manager()
	if skill_id.is_empty() or not skill_manager:
		_skill_name_edit.text = ""
		_skill_desc_edit.text = ""
		_skill_instructions_edit.text = ""
		_skill_exec_path_edit.text = ""
		_skill_exec_args_edit.text = ""
		_skill_exec_desc_edit.text = ""
		_skill_exec_dir_edit.text = ""
		_skill_active_check.button_pressed = false
		_skill_detail_container.visible = false
		return

	var skill = skill_manager.get_skill(skill_id)
	if not skill:
		_skill_detail_container.visible = false
		return

	_skill_detail_container.visible = true
	_skill_name_edit.text = skill.name
	_skill_desc_edit.text = skill.description
	_skill_instructions_edit.text = skill.instructions
	_skill_exec_path_edit.text = skill.executable_path
	_skill_exec_args_edit.text = " ".join(skill.executable_args)
	_skill_exec_desc_edit.text = skill.executable_description
	_skill_exec_dir_edit.text = skill.executable_working_dir
	_skill_active_check.button_pressed = skill_manager.is_active(skill_id)


func _save_current_skill() -> void:
	if _selected_skill_id.is_empty():
		return

	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	var skill = skill_manager.get_skill(_selected_skill_id)
	if not skill or not skill.is_skill():
		return

	skill.name = _skill_name_edit.text.strip_edges()
	skill.description = _skill_desc_edit.text.strip_edges()
	skill.instructions = _skill_instructions_edit.text
	skill.executable_path = _skill_exec_path_edit.text.strip_edges()
	skill.executable_args = []
	var args_text := _skill_exec_args_edit.text.strip_edges()
	if not args_text.is_empty():
		for arg in args_text.split(" ", false):
			skill.executable_args.append(arg)
	skill.executable_description = _skill_exec_desc_edit.text.strip_edges()
	skill.executable_working_dir = _skill_exec_dir_edit.text.strip_edges()

	skill_manager.save_config()


func _on_skill_field_changed(_text = "") -> void:
	_save_current_skill()
	_rebuild_skills_list()


func _on_skill_instructions_changed() -> void:
	_save_current_skill()


func _on_skill_active_toggled(enabled: bool) -> void:
	if _selected_skill_id.is_empty():
		return

	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	var mcp = SingletonObject.mcp_manager
	if enabled:
		skill_manager.activate_skill(_selected_skill_id, mcp)
	else:
		skill_manager.deactivate_skill(_selected_skill_id, mcp)


func _on_new_skill_pressed() -> void:
	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	# Generate unique ID
	var base_id := "skill_%d" % (skill_manager.get_skills_only().size() + 1)
	var skill := SkillDefinition.new(base_id, "New Skill", "")
	skill.origin = "user"
	skill_manager.add_skill(skill)

	_selected_skill_id = skill.id
	_rebuild_skills_list()
	_show_skill_detail(skill.id)


func _on_remove_selected_skill() -> void:
	if _selected_skill_id.is_empty():
		return

	var skill_manager = SingletonObject.get_skill_manager()
	if not skill_manager:
		return

	skill_manager.remove_skill(_selected_skill_id)
	_selected_skill_id = ""
	_rebuild_skills_list()
	_show_skill_detail("")

#endregion Skills Tab

#region Voice Tab

var _voice_tab: MarginContainer
var _voice_enabled_check: CheckButton
var _staged_voice_enabled := true
var _voice_enabled_loaded := false
var _voice_preview_operation: VoiceOperation
var _voice_preview_player: AudioStreamPlayer
var _stt_provider_option: OptionButton
var _stt_backend_option: OptionButton
var _stt_transport_option: OptionButton
var _staged_stt_transport: int = VoiceConfig.STTTransport.BUFFERED
var _tts_provider_option: OptionButton
var _voice_refresh_generation := 0
var _voice_refresh_in_flight := false
var _voice_inventory_loaded := false
var _voice_selector: OptionButton
var _voice_preview_btn: Button
var _tts_backend_option: OptionButton
var _speak_mode_option: OptionButton
var _summary_model_option: OptionButton
var _summary_model_row: HBoxContainer
var _summary_prompt_edit: TextEdit
var _summary_prompt_container: VBoxContainer
var _summary_max_tokens_spin: SpinBox
var _summary_max_tokens_row: HBoxContainer
var _summary_timeout_spin: SpinBox
var _summary_timeout_row: HBoxContainer
var _auto_send_check: CheckButton
var _whisper_fallback_check: CheckButton
var _stt_model_option: OptionButton
var _vad_silence_slider: HSlider
var _vad_silence_value_label: Label
var _voice_input_devices: OptionButton
var _voice_output_devices: OptionButton
var _tts_volume_slider: HSlider
var _voice_status_label: Label
var _voice_refresh_btn: Button
var _voices_cache: Array = []

# Stream Deck
var _streamdeck_enable_check: CheckButton
var _streamdeck_port_spin: SpinBox
var _streamdeck_status_label: Label
var _streamdeck_devices_container: VBoxContainer
var _streamdeck_output_devices_container: VBoxContainer


func _create_voice_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_voice_tab = MarginContainer.new()
	_voice_tab.name = "Voice"
	_voice_tab.add_theme_constant_override("margin_left", 12)
	_voice_tab.add_theme_constant_override("margin_right", 12)
	_voice_tab.add_theme_constant_override("margin_top", 8)
	_voice_tab.add_theme_constant_override("margin_bottom", 8)
	_voice_tab.clip_contents = true

	var margin := _voice_tab  # margin IS the tab — no extra wrapper

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var vbox := VBoxContainer.new()
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_theme_constant_override("separation", 8)
	scroll.add_child(vbox)

	# --- STT Section ---
	var stt_header := Label.new()
	stt_header.text = "Speech-to-Text (STT)"
	stt_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(stt_header)

	_voice_enabled_check = CheckButton.new()
	_voice_enabled_check.text = "Enable Voice Support"
	_voice_enabled_check.tooltip_text = "Allows Minerva to detect speech locally and use Core voice services."
	_voice_enabled_check.toggled.connect(_stage_voice_enabled)
	vbox.add_child(_voice_enabled_check)
	vbox.add_child(HSeparator.new())

	var stt_grid := _voice_grid()
	vbox.add_child(stt_grid)

	stt_grid.add_child(_voice_label("Provider:"))
	_stt_provider_option = _voice_option()
	_stt_provider_option.add_item("Voice Service (via Core)", VoiceConfig.STTProvider.VOICE_SERVICE)
	_stt_provider_option.add_item("OpenAI Transcribe (REST)", VoiceConfig.STTProvider.OPENAI_WHISPER)
	_stt_provider_option.item_selected.connect(_on_stt_provider_changed)
	stt_grid.add_child(_stt_provider_option)

	stt_grid.add_child(_voice_label("STT Transport:"))
	_stt_transport_option = _voice_option()
	_stt_transport_option.add_item("Buffered", VoiceConfig.STTTransport.BUFFERED)
	_stt_transport_option.add_item("Streamed", VoiceConfig.STTTransport.STREAMED)
	_stt_transport_option.tooltip_text = "Streamed uploads audio while recording; recognition still starts when you press Transcribe or speech ends."
	_stt_transport_option.item_selected.connect(_on_stt_transport_changed)
	stt_grid.add_child(_stt_transport_option)

	stt_grid.add_child(_voice_label("STT Backend:"))
	_stt_backend_option = _voice_option()
	_stt_backend_option.add_item("faster-whisper (fast)", 0)
	_stt_backend_option.add_item("qwen3-asr (quality)", 1)
	_stt_backend_option.item_selected.connect(_on_stt_backend_changed)
	stt_grid.add_child(_stt_backend_option)

	stt_grid.add_child(_voice_label("STT Model:"))
	_stt_model_option = _voice_option()
	_stt_model_option.add_item("tiny.en (fastest)", 0)
	_stt_model_option.add_item("small.en (balanced)", 1)
	_stt_model_option.add_item("medium.en (accurate)", 2)
	_stt_model_option.add_item("large-v3-turbo (best)", 3)
	_stt_model_option.add_item("distil-large-v3 (fast+accurate)", 4)
	_stt_model_option.item_selected.connect(_on_stt_model_changed)
	stt_grid.add_child(_stt_model_option)

	# Whisper fallback (full-width checkbox, outside grid)
	_whisper_fallback_check = CheckButton.new()
	_whisper_fallback_check.text = "Fall back to OpenAI Transcribe when Core is disconnected"
	_whisper_fallback_check.clip_text = true
	_whisper_fallback_check.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_whisper_fallback_check.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_whisper_fallback_check.toggled.connect(_on_whisper_fallback_toggled)
	vbox.add_child(_whisper_fallback_check)

	vbox.add_child(HSeparator.new())

	# --- TTS Section ---
	var tts_header := Label.new()
	tts_header.text = "Text-to-Speech (TTS)"
	tts_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(tts_header)

	var tts_grid := _voice_grid()
	vbox.add_child(tts_grid)

	tts_grid.add_child(_voice_label("Provider:"))
	_tts_provider_option = _voice_option()
	_tts_provider_option.add_item("Voice Service (via Core)", VoiceConfig.TTSProvider.VOICE_SERVICE)
	_tts_provider_option.add_item("Disabled", VoiceConfig.TTSProvider.NONE)
	_tts_provider_option.item_selected.connect(_on_tts_provider_changed)
	tts_grid.add_child(_tts_provider_option)

	tts_grid.add_child(_voice_label("TTS Backend:"))
	_tts_backend_option = _voice_option()
	_tts_backend_option.item_selected.connect(_on_tts_backend_changed)
	tts_grid.add_child(_tts_backend_option)

	tts_grid.add_child(_voice_label("Voice:"))
	_voice_selector = _voice_option()
	_voice_selector.disabled = true
	_voice_selector.item_selected.connect(_on_voice_selected)
	tts_grid.add_child(_voice_selector)

	# Voice action buttons (full-width row, outside grid)
	var voice_btn_row := HBoxContainer.new()
	voice_btn_row.add_theme_constant_override("separation", 4)
	vbox.add_child(voice_btn_row)

	_voice_refresh_btn = Button.new()
	_voice_refresh_btn.text = "Refresh"
	_voice_refresh_btn.pressed.connect(_on_voice_refresh_pressed)
	voice_btn_row.add_child(_voice_refresh_btn)

	_voice_preview_btn = Button.new()
	_voice_preview_btn.text = "Preview"
	_voice_preview_btn.pressed.connect(_on_voice_preview_pressed)
	voice_btn_row.add_child(_voice_preview_btn)

	vbox.add_child(HSeparator.new())

	# --- Audio Settings ---
	var audio_header := Label.new()
	audio_header.text = "Audio Settings"
	audio_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(audio_header)

	var audio_grid := _voice_grid()
	vbox.add_child(audio_grid)

	audio_grid.add_child(_voice_label("Microphone:"))
	_voice_input_devices = _voice_option()
	audio_grid.add_child(_voice_input_devices)
	_voice_input_devices.item_selected.connect(_select_voice_device.bind("input", _voice_input_devices))

	audio_grid.add_child(_voice_label("Speaker:"))
	_voice_output_devices = _voice_option()
	audio_grid.add_child(_voice_output_devices)
	_voice_output_devices.item_selected.connect(_select_voice_device.bind("output", _voice_output_devices))
	if SingletonObject.plugin_audio_devices != null:
		SingletonObject.plugin_audio_devices.changed.connect(_refresh_voice_devices)
	_refresh_voice_devices()

	audio_grid.add_child(_voice_label("TTS Volume:"))
	_tts_volume_slider = HSlider.new()
	_tts_volume_slider.min_value = 0.0
	_tts_volume_slider.max_value = 1.0
	_tts_volume_slider.step = 0.05
	_tts_volume_slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_tts_volume_slider.value_changed.connect(_on_tts_volume_changed)
	audio_grid.add_child(_tts_volume_slider)

	audio_grid.add_child(_voice_label("Auto-speak:"))
	_speak_mode_option = _voice_option()
	_speak_mode_option.add_item("Off", VoiceConfig.SpeakMode.OFF)
	_speak_mode_option.add_item("Speak Full Response", VoiceConfig.SpeakMode.FULL)
	_speak_mode_option.add_item("Summarize then Speak", VoiceConfig.SpeakMode.SUMMARIZE)
	_speak_mode_option.item_selected.connect(_on_speak_mode_changed)
	audio_grid.add_child(_speak_mode_option)

	# Summary model (visible only in SUMMARIZE mode) — own grid row
	_summary_model_row = HBoxContainer.new()
	_summary_model_row.add_theme_constant_override("separation", 8)
	_summary_model_row.visible = false
	vbox.add_child(_summary_model_row)
	var summary_model_lbl := Label.new()
	summary_model_lbl.text = "Summary Model:"
	_summary_model_row.add_child(summary_model_lbl)
	_summary_model_option = _voice_option()
	_summary_model_option.item_selected.connect(_on_summary_model_changed)
	_summary_model_row.add_child(_summary_model_option)

	# Summary prompt (visible only in SUMMARIZE mode)
	_summary_prompt_container = VBoxContainer.new()
	_summary_prompt_container.visible = false
	vbox.add_child(_summary_prompt_container)
	var summary_prompt_lbl := Label.new()
	summary_prompt_lbl.text = "Summary Prompt:"
	_summary_prompt_container.add_child(summary_prompt_lbl)
	_summary_prompt_edit = TextEdit.new()
	_summary_prompt_edit.custom_minimum_size.y = 60
	_summary_prompt_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_summary_prompt_edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_summary_prompt_edit.placeholder_text = VoiceConfig.DEFAULT_SUMMARY_PROMPT
	_summary_prompt_edit.text_changed.connect(_on_summary_prompt_changed)
	_summary_prompt_container.add_child(_summary_prompt_edit)

	# Summary max tokens (visible only in SUMMARIZE mode)
	_summary_max_tokens_row = HBoxContainer.new()
	_summary_max_tokens_row.add_theme_constant_override("separation", 8)
	_summary_max_tokens_row.visible = false
	vbox.add_child(_summary_max_tokens_row)
	var summary_max_tokens_lbl := Label.new()
	summary_max_tokens_lbl.text = "Max Tokens:"
	_summary_max_tokens_row.add_child(summary_max_tokens_lbl)
	_summary_max_tokens_spin = SpinBox.new()
	_summary_max_tokens_spin.min_value = 50
	_summary_max_tokens_spin.max_value = 2000
	_summary_max_tokens_spin.step = 50
	_summary_max_tokens_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_summary_max_tokens_spin.value_changed.connect(_on_summary_max_tokens_changed)
	_summary_max_tokens_row.add_child(_summary_max_tokens_spin)

	# Summary timeout (visible only in SUMMARIZE mode)
	_summary_timeout_row = HBoxContainer.new()
	_summary_timeout_row.add_theme_constant_override("separation", 8)
	_summary_timeout_row.visible = false
	vbox.add_child(_summary_timeout_row)
	var summary_timeout_lbl := Label.new()
	summary_timeout_lbl.text = "Summary Timeout:"
	_summary_timeout_row.add_child(summary_timeout_lbl)
	_summary_timeout_spin = SpinBox.new()
	_summary_timeout_spin.min_value = 5.0
	_summary_timeout_spin.max_value = 120.0
	_summary_timeout_spin.step = 5.0
	_summary_timeout_spin.suffix = "s"
	_summary_timeout_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_summary_timeout_spin.value_changed.connect(_on_summary_timeout_changed)
	_summary_timeout_row.add_child(_summary_timeout_spin)

	# Auto-send transcription (full-width checkbox)
	_auto_send_check = CheckButton.new()
	_auto_send_check.text = "Auto-send after transcription (skip editing)"
	_auto_send_check.clip_text = true
	_auto_send_check.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_auto_send_check.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_auto_send_check.toggled.connect(_on_auto_send_toggled)
	vbox.add_child(_auto_send_check)

	# VAD silence — own grid
	var vad_grid := _voice_grid()
	vbox.add_child(vad_grid)

	vad_grid.add_child(_voice_label("Pause tolerance:"))
	var vad_hbox := HBoxContainer.new()
	vad_hbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vad_hbox.add_theme_constant_override("separation", 4)
	vad_grid.add_child(vad_hbox)
	_vad_silence_slider = HSlider.new()
	_vad_silence_slider.min_value = 0.3
	_vad_silence_slider.max_value = 5.0
	_vad_silence_slider.step = 0.1
	_vad_silence_slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_vad_silence_slider.value_changed.connect(_on_vad_silence_changed)
	vad_hbox.add_child(_vad_silence_slider)
	_vad_silence_value_label = Label.new()
	_vad_silence_value_label.text = "1.0s"
	_vad_silence_value_label.custom_minimum_size = Vector2(32, 0)
	vad_hbox.add_child(_vad_silence_value_label)

	vbox.add_child(HSeparator.new())

	# --- Stream Deck ---
	var sd_header := Label.new()
	sd_header.text = "Stream Deck"
	sd_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(sd_header)

	_streamdeck_enable_check = CheckButton.new()
	_streamdeck_enable_check.text = "Enable Stream Deck server"
	_streamdeck_enable_check.clip_text = true
	_streamdeck_enable_check.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_streamdeck_enable_check.toggled.connect(_on_streamdeck_enable_toggled)
	vbox.add_child(_streamdeck_enable_check)

	var sd_grid := _voice_grid()
	vbox.add_child(sd_grid)
	sd_grid.add_child(_voice_label("Port:"))
	_streamdeck_port_spin = SpinBox.new()
	_streamdeck_port_spin.min_value = 1024
	_streamdeck_port_spin.max_value = 65535
	_streamdeck_port_spin.value = 7778
	_streamdeck_port_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_streamdeck_port_spin.value_changed.connect(_on_streamdeck_port_changed)
	sd_grid.add_child(_streamdeck_port_spin)

	_streamdeck_status_label = Label.new()
	_streamdeck_status_label.text = "Server: stopped"
	_streamdeck_status_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	vbox.add_child(_streamdeck_status_label)

	# Input devices checklist
	var sd_devices_lbl := Label.new()
	sd_devices_lbl.text = "Input devices for Stream Deck:"
	sd_devices_lbl.add_theme_font_size_override("font_size", 12)
	vbox.add_child(sd_devices_lbl)

	_streamdeck_devices_container = VBoxContainer.new()
	vbox.add_child(_streamdeck_devices_container)

	var sd_refresh_btn := Button.new()
	sd_refresh_btn.text = "Refresh Devices"
	sd_refresh_btn.pressed.connect(_refresh_streamdeck_device_list)
	vbox.add_child(sd_refresh_btn)

	_refresh_streamdeck_device_list()

	# Output devices checklist
	var sd_output_devices_lbl := Label.new()
	sd_output_devices_lbl.text = "Output devices for Stream Deck:"
	sd_output_devices_lbl.add_theme_font_size_override("font_size", 12)
	vbox.add_child(sd_output_devices_lbl)

	_streamdeck_output_devices_container = VBoxContainer.new()
	vbox.add_child(_streamdeck_output_devices_container)

	var sd_output_refresh_btn := Button.new()
	sd_output_refresh_btn.text = "Refresh Devices"
	sd_output_refresh_btn.pressed.connect(_refresh_streamdeck_output_device_list)
	vbox.add_child(sd_output_refresh_btn)

	_refresh_streamdeck_output_device_list()

	vbox.add_child(HSeparator.new())

	# --- Status ---
	var status_row := HBoxContainer.new()
	status_row.add_theme_constant_override("separation", 8)
	vbox.add_child(status_row)
	_voice_status_label = Label.new()
	_voice_status_label.text = "Voice service status: unknown"
	_voice_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD
	_voice_status_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	status_row.add_child(_voice_status_label)
	var settings_btn := Button.new()
	settings_btn.text = "Settings"
	settings_btn.pressed.connect(ServiceAccountPrompt.open_settings)
	status_row.add_child(settings_btn)

	var status_btn := Button.new()
	status_btn.text = "Check Status"
	status_btn.pressed.connect(_on_voice_status_pressed)
	status_row.add_child(status_btn)

	tab_container.add_child(_voice_tab)

	_voice_load_ui_from_config()
	_voice_tab.visibility_changed.connect(_load_voice_inventory_if_visible)
	visibility_changed.connect(_load_voice_inventory_if_visible)
	Core.client.registered_with_core.connect(_load_voice_inventory_if_visible)
	_load_voice_inventory_if_visible()


func _voice_load_ui_from_config() -> void:
	var cfg := SingletonObject.get_voice_config()
	_staged_voice_enabled = VoiceFeature.is_enabled()
	_voice_enabled_loaded = true
	if is_instance_valid(_voice_enabled_check):
		_voice_enabled_check.set_pressed_no_signal(_staged_voice_enabled)
	_staged_stt_transport = cfg.stt_transport

	# STT provider
	for i in _stt_provider_option.item_count:
		if _stt_provider_option.get_item_id(i) == cfg.stt_provider:
			_stt_provider_option.select(i)
			break

	# TTS provider
	for i in _tts_provider_option.item_count:
		if _tts_provider_option.get_item_id(i) == cfg.tts_provider:
			_tts_provider_option.select(i)
			break

	VoiceSelection.show_saved_option(_stt_backend_option, cfg.stt_backend, {"faster-whisper": 0, "qwen3-asr": 1})
	_stt_backend_option.disabled = cfg.stt_provider != VoiceConfig.STTProvider.VOICE_SERVICE
	for i in _stt_transport_option.item_count:
		if _stt_transport_option.get_item_id(i) == cfg.stt_transport:
			_stt_transport_option.select(i)
			break
	_stt_transport_option.disabled = cfg.stt_provider != VoiceConfig.STTProvider.VOICE_SERVICE
	_whisper_fallback_check.button_pressed = cfg.whisper_fallback
	_auto_send_check.button_pressed = cfg.auto_send_transcription
	_tts_volume_slider.value = cfg.tts_volume

	# STT model
	var stt_model_map := {"tiny.en": 0, "small.en": 1, "medium.en": 2, "large-v3-turbo": 3, "distil-large-v3": 4}
	if _stt_model_option:
		VoiceSelection.show_saved_option(_stt_model_option, cfg.stt_model, stt_model_map)

	# VAD silence duration
	if _vad_silence_slider:
		_vad_silence_slider.value = cfg.vad_silence_duration
	if _vad_silence_value_label:
		_vad_silence_value_label.text = "%.1fs" % cfg.vad_silence_duration

	# Speak mode
	for i in _speak_mode_option.item_count:
		if _speak_mode_option.get_item_id(i) == cfg.speak_mode:
			_speak_mode_option.select(i)
			break
	_summary_timeout_spin.value = cfg.summary_timeout
	_summary_max_tokens_spin.value = cfg.summary_max_tokens
	_summary_prompt_edit.text = cfg.summary_prompt
	_update_summary_controls_visible()
	_populate_summary_models()

	_refresh_voice_enablement_ui()

	# Stream Deck settings
	if _streamdeck_enable_check:
		var sd_enabled: bool = SingletonObject.config_file.get_value("StreamDeck", "enabled", false)
		_streamdeck_enable_check.button_pressed = sd_enabled
		var sd_port: int = SingletonObject.config_file.get_value("StreamDeck", "port", 7778)
		_streamdeck_port_spin.value = sd_port
		if sd_enabled:
			var sd_server := _get_streamdeck_server()
			if sd_server and sd_server.is_running():
				_streamdeck_status_label.text = "Server: listening on port %d (%d clients)" % [sd_port, sd_server.get_client_count()]
				_streamdeck_status_label.add_theme_color_override("font_color", Color(0.4, 0.8, 0.4))


func _update_tts_section_enabled() -> void:
	if not _voice_tab:
		return
	var cfg := SingletonObject.get_voice_config()
	var tts_enabled := cfg.tts_provider != VoiceConfig.TTSProvider.NONE
	var core_connected: bool = Core.client._connected

	# TTS controls need both TTS enabled AND Core connected (Voice Service requires Core)
	var tts_usable := tts_enabled and core_connected and _staged_voice_enabled
	_tts_backend_option.disabled = not tts_usable
	_voice_preview_btn.disabled = not tts_usable
	_voice_refresh_btn.disabled = not core_connected or _voice_refresh_in_flight
	_tts_volume_slider.editable = tts_enabled
	_speak_mode_option.disabled = not tts_enabled
	_show_voice_inventory(cfg)

	# Update status label based on connection
	if not core_connected:
		_voice_status_label.text = "Voice service: Core not connected" if Core.has_account_configuration() else "Sign in to minerva-services to use Voice"
	elif _voice_refresh_in_flight:
		_voice_status_label.text = "Loading voices…"
	elif not _voice_inventory_loaded:
		_voice_status_label.text = "Voice inventory not loaded"


## Called when Core connects or disconnects — updates Voice tab enabled state.
func _on_core_connection_changed(connected: bool) -> void:
	if not _voice_tab:
		return
	if not connected:
		_voice_refresh_generation += 1
		_voice_refresh_in_flight = false
		_voice_inventory_loaded = false
		_voices_cache.clear()
		_voice_refresh_btn.text = "Refresh"
	_update_tts_section_enabled()


func _voice_grid() -> GridContainer:
	var g := GridContainer.new()
	g.columns = 2
	g.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	g.add_theme_constant_override("h_separation", 8)
	g.add_theme_constant_override("v_separation", 6)
	return g

func _voice_label(text: String) -> Label:
	var l := Label.new()
	l.text = text
	return l

func _voice_option() -> OptionButton:
	var o := OptionButton.new()
	o.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	o.fit_to_longest_item = false
	o.clip_text = true
	o.custom_minimum_size.x = 0
	return o


func _on_stt_provider_changed(idx: int) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.stt_provider = _stt_provider_option.get_item_id(idx) as VoiceConfig.STTProvider
	var is_voice_service: bool = cfg.stt_provider == VoiceConfig.STTProvider.VOICE_SERVICE
	_whisper_fallback_check.visible = is_voice_service
	_refresh_voice_enablement_ui()
	cfg.save()


func _on_stt_backend_changed(idx: int) -> void:
	var cfg := SingletonObject.get_voice_config()
	match idx:
		0: cfg.stt_backend = "faster-whisper"
		1: cfg.stt_backend = "qwen3-asr"
	cfg.save()


func _on_stt_transport_changed(idx: int) -> void:
	_staged_stt_transport = _stt_transport_option.get_item_id(idx)


func _apply_staged_stt_transport() -> void:
	if not is_instance_valid(_stt_transport_option):
		return
	var cfg := SingletonObject.get_voice_config()
	cfg.stt_transport = _staged_stt_transport as VoiceConfig.STTTransport
	# Keep the existing Voice config key as the durable source read at startup.
	cfg.save()


func _reload_stt_transport_selection() -> void:
	if not is_instance_valid(_stt_transport_option):
		return
	var cfg := SingletonObject.get_voice_config()
	_staged_stt_transport = cfg.stt_transport
	for index in _stt_transport_option.item_count:
		if _stt_transport_option.get_item_id(index) == _staged_stt_transport:
			_stt_transport_option.select(index)
			break


func _on_tts_provider_changed(idx: int) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.tts_provider = _tts_provider_option.get_item_id(idx) as VoiceConfig.TTSProvider
	_update_tts_section_enabled()
	cfg.save()


func _on_tts_backend_changed(idx: int) -> void:
	var backend: Variant = _tts_backend_option.get_item_metadata(idx)
	if not backend is String:
		return
	var cfg := SingletonObject.get_voice_config()
	cfg.tts_backend = backend
	cfg.save()
	_show_voice_inventory(cfg)


func _on_voice_selected(idx: int) -> void:
	if idx < 0 or idx >= _voice_selector.item_count:
		return
	var voice: Variant = _voice_selector.get_item_metadata(idx)
	if not voice is Dictionary:
		return
	var cfg := SingletonObject.get_voice_config()
	var selected := VoiceSelection.resolve_choice(_voices_cache, str(voice.get("name", "")), str(voice.get("id", "")), cfg.tts_backend)
	if not selected.success:
		_show_voice_inventory(cfg)
		_voice_status_label.text = selected.error_message
		return
	cfg.voice_id = voice.get("id", "")
	cfg.voice_name = voice.get("name", "")
	cfg.tts_backend = selected.backend
	cfg.save()
	_show_voice_inventory(cfg)


func _on_whisper_fallback_toggled(enabled: bool) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.whisper_fallback = enabled
	cfg.save()


func _on_speak_mode_changed(idx: int) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.speak_mode = _speak_mode_option.get_item_id(idx) as VoiceConfig.SpeakMode
	_update_summary_controls_visible()
	if cfg.speak_mode == VoiceConfig.SpeakMode.SUMMARIZE:
		_populate_summary_models()
	cfg.save()


func _on_summary_model_changed(idx: int) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.summary_model = _summary_model_option.get_item_text(idx)
	cfg.save()


func _on_summary_prompt_changed() -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.summary_prompt = _summary_prompt_edit.text
	cfg.save()


func _on_summary_max_tokens_changed(value: float) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.summary_max_tokens = int(value)
	cfg.save()


func _on_summary_timeout_changed(value: float) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.summary_timeout = value
	cfg.save()


func _update_summary_controls_visible() -> void:
	var cfg := SingletonObject.get_voice_config()
	var show_summary_controls: bool = cfg.speak_mode == VoiceConfig.SpeakMode.SUMMARIZE
	_summary_model_row.visible = show_summary_controls
	_summary_prompt_container.visible = show_summary_controls
	_summary_max_tokens_row.visible = show_summary_controls
	_summary_timeout_row.visible = show_summary_controls


func _populate_summary_models() -> void:
	if _summary_model_option == null:
		return
	_summary_model_option.clear()
	var cfg := SingletonObject.get_voice_config()

	for entry in CoreModelCatalog.list_models():
		if entry.model_spec.service_client_id == "model-chat":
			_summary_model_option.add_item(entry.model_spec.action_name)

	# Select the saved model if present
	if not cfg.summary_model.is_empty():
		for i in _summary_model_option.item_count:
			if _summary_model_option.get_item_text(i) == cfg.summary_model:
				_summary_model_option.select(i)
				return

	if not cfg.summary_model.is_empty():
		_summary_model_option.add_item(cfg.summary_model + " (unavailable)")
		var index := _summary_model_option.item_count - 1
		_summary_model_option.set_item_disabled(index, true)
		_summary_model_option.select(index)
		return

	# Only an omitted selection may choose the first available model.
	if _summary_model_option.item_count > 0:
		_summary_model_option.select(0)
		cfg.summary_model = _summary_model_option.get_item_text(0)


func _on_auto_send_toggled(enabled: bool) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.auto_send_transcription = enabled
	cfg.save()


func _on_stt_model_changed(idx: int) -> void:
	var models := ["tiny.en", "small.en", "medium.en", "large-v3-turbo", "distil-large-v3"]
	var cfg := SingletonObject.get_voice_config()
	cfg.stt_model = models[idx] if idx < models.size() else "small.en"
	cfg.save()


func _on_vad_silence_changed(value: float) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.vad_silence_duration = value
	cfg.save()
	if _vad_silence_value_label:
		_vad_silence_value_label.text = "%.1fs" % value
	# The gateway decides whether its current detector can accept a live update.
	if SingletonObject.Chats and is_instance_valid(SingletonObject.Chats):
		SingletonObject.Chats.update_voice_detector_configuration()


func _on_streamdeck_enable_toggled(enabled: bool) -> void:
	SingletonObject.save_to_config_file("StreamDeck", "enabled", enabled)
	var sd_server: StreamDeckServer = _get_streamdeck_server()
	if sd_server == null:
		return
	if enabled:
		var port := int(_streamdeck_port_spin.value)
		sd_server.start(port)
		_streamdeck_status_label.text = "Server: listening on port %d" % port
		_streamdeck_status_label.add_theme_color_override("font_color", Color(0.4, 0.8, 0.4))
	else:
		sd_server.stop()
		_streamdeck_status_label.text = "Server: stopped"
		_streamdeck_status_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))


func _on_streamdeck_port_changed(value: float) -> void:
	SingletonObject.save_to_config_file("StreamDeck", "port", int(value))


func _refresh_streamdeck_device_list() -> void:
	if not _streamdeck_devices_container:
		return

	# Clear existing checkboxes
	for child in _streamdeck_devices_container.get_children():
		child.queue_free()

	# Load saved favorites
	var favorites: Array = SingletonObject.config_file.get_value("StreamDeck", "favorite_inputs", [])

	# Add a checkbox for each input device
	var devices := AudioServer.get_input_device_list()
	for device in devices:
		var cb := CheckButton.new()
		cb.text = device
		cb.clip_text = true
		cb.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		cb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		cb.tooltip_text = device
		cb.button_pressed = device in favorites or favorites.is_empty()
		cb.toggled.connect(_on_streamdeck_device_toggled.bind(device))
		_streamdeck_devices_container.add_child(cb)


func _on_streamdeck_device_toggled(_pressed: bool, _device: String) -> void:
	# Collect all checked devices
	var favorites: Array = []
	for child in _streamdeck_devices_container.get_children():
		if child is CheckButton and child.button_pressed:
			favorites.append(child.text)
	SingletonObject.save_to_config_file("StreamDeck", "favorite_inputs", favorites)

	# Notify running server to update its filtered list
	var sd_server := _get_streamdeck_server()
	if sd_server and sd_server.is_running():
		sd_server.update_favorite_inputs(favorites)


func _refresh_streamdeck_output_device_list() -> void:
	if not _streamdeck_output_devices_container:
		return

	for child in _streamdeck_output_devices_container.get_children():
		child.queue_free()

	var favorites: Array = SingletonObject.config_file.get_value("StreamDeck", "favorite_outputs", [])

	var devices := AudioServer.get_output_device_list()
	for device in devices:
		var cb := CheckButton.new()
		cb.text = device
		cb.clip_text = true
		cb.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		cb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		cb.tooltip_text = device
		cb.button_pressed = device in favorites or favorites.is_empty()
		cb.toggled.connect(_on_streamdeck_output_device_toggled.bind(device))
		_streamdeck_output_devices_container.add_child(cb)


func _on_streamdeck_output_device_toggled(_pressed: bool, _device: String) -> void:
	var favorites: Array = []
	for child in _streamdeck_output_devices_container.get_children():
		if child is CheckButton and child.button_pressed:
			favorites.append(child.text)
	SingletonObject.save_to_config_file("StreamDeck", "favorite_outputs", favorites)

	var sd_server := _get_streamdeck_server()
	if sd_server and sd_server.is_running():
		sd_server.update_favorite_outputs(favorites)


func _get_streamdeck_server() -> StreamDeckServer:
	return SingletonObject.streamdeck_server


func _on_tts_volume_changed(value: float) -> void:
	var cfg := SingletonObject.get_voice_config()
	cfg.tts_volume = value
	cfg.save()


func _load_voice_inventory_if_visible() -> void:
	if visible and _voice_tab.is_visible_in_tree() and Core.client._connected and Core.registered \
			and VoiceFeature.is_enabled() and not _voice_inventory_loaded and not _voice_refresh_in_flight:
		_on_voice_refresh_pressed()


func _on_voice_refresh_pressed() -> void:
	_voice_refresh_generation += 1
	var generation := _voice_refresh_generation
	_voice_refresh_in_flight = true
	_voice_refresh_btn.disabled = true
	_voice_refresh_btn.text = "Loading..."
	_voice_status_label.text = "Loading voices…"
	var client := SingletonObject.get_voice_client()
	var cfg := SingletonObject.get_voice_config()
	var outcome := await client.list_voices_result()
	if generation != _voice_refresh_generation or not is_instance_valid(_voice_selector):
		return
	_voice_refresh_in_flight = false
	_voice_inventory_loaded = outcome.success
	_voice_refresh_btn.disabled = false
	_voice_refresh_btn.text = "Refresh"
	if not outcome.success:
		_voices_cache = []
		_show_voice_inventory(cfg)
		_voice_status_label.text = "Voice discovery failed: %s" % outcome.error_message
		return
	_voices_cache = outcome.voices
	_show_voice_inventory(cfg)


func _show_voice_inventory(cfg: VoiceConfig) -> void:
	VoiceSelection.populate_backends(_tts_backend_option, _voices_cache, cfg.tts_backend)
	var selection := VoiceSelection.populate(_voice_selector, _voices_cache, cfg)
	_voice_selector.disabled = _tts_backend_option.disabled or _voice_selector.disabled
	_voice_status_label.text = "Voice service: %d voices loaded" % _voices_cache.size()
	if not selection.success and (not cfg.voice_name.is_empty() or not cfg.voice_id.is_empty()):
		_voice_status_label.text += "; %s" % selection.error_message


func saved_name_pronunciation() -> SpeechPronunciation:
	return SpeechPronunciation.from_account(str(config_file.get_value("USER", "first_name", "")),
		str(config_file.get_value("USER", "first_pronunciation", "")),
		str(config_file.get_value("USER", "last_name", "")),
		str(config_file.get_value("USER", "last_pronunciation", "")))


func _draft_name_pronunciation() -> SpeechPronunciation:
	var first: LineEdit = %leFirstName
	var last: LineEdit = %leLastName
	return SpeechPronunciation.from_account(first.text, _first_pronunciation.text, last.text, _last_pronunciation.text)


func _show_name_speech_status(message: String) -> void:
	_name_speech_status.text = message
	_name_speech_status.show()


func _on_hear_name_pressed() -> void:
	var pronunciation := _draft_name_pronunciation()
	if not pronunciation.problem.is_empty():
		_show_name_speech_status(pronunciation.problem)
		return
	var first: LineEdit = %leFirstName
	var last: LineEdit = %leLastName
	var name_to_read := (first.text.strip_edges() + " " + last.text.strip_edges()).strip_edges()
	if name_to_read.is_empty():
		_show_name_speech_status("Enter a name to hear it.")
		return
	_name_speech_status.show()
	_preview_voice_text(name_to_read, _name_speech_status, _hear_name, pronunciation)


func _on_voice_preview_pressed() -> void:
	_preview_voice_text("Hello! This is a preview of the selected voice.", _voice_status_label, _voice_preview_btn)


func _preview_voice_text(text: String, status: Label, button: Button, pronunciation: SpeechPronunciation = null) -> void:
	_cancel_voice_preview()
	var cfg := SingletonObject.get_voice_config()
	if cfg.voice_id.is_empty() and cfg.voice_name.is_empty():
		status.text = "Select a voice first."
		return
	if not Core.client._connected:
		status.text = "Connect to Core to hear the preview."
		return

	var button_text := button.text
	button.disabled = true
	button.text = "Playing…"
	status.text = "Generating preview…"
	var client := SingletonObject.get_voice_client()
	var operation := VoiceOperation.new()
	_voice_preview_operation = operation
	var outcome := await client.synthesize_auto_result(text, cfg, operation, pronunciation)
	button.disabled = false
	button.text = button_text
	if _voice_preview_operation != operation:
		return
	_voice_preview_operation = null
	if not outcome.success:
		status.text = str(outcome.error_message)
		return
	var wav_data: PackedByteArray = outcome.audio
	var stream := VoiceServiceClient.decode_audio(wav_data)
	if stream == null:
		status.text = "The preview audio could not be decoded."
		return
	var player := AudioStreamPlayer.new()
	_voice_preview_player = player
	player.stream = stream
	player.volume_db = linear_to_db(cfg.tts_volume)
	add_child(player)
	player.finished.connect(func() -> void:
		if _voice_preview_player == player:
			_voice_preview_player = null
			status.text = ""
		player.queue_free()
	)
	player.play()
	status.text = "Playing preview…"


func _cancel_voice_preview() -> void:
	var operation := _voice_preview_operation
	_voice_preview_operation = null
	if operation != null:
		operation.cancel()
	var player := _voice_preview_player
	_voice_preview_player = null
	if is_instance_valid(player):
		player.stop()
		player.queue_free()


func _stage_voice_enabled(enabled: bool) -> void:
	_staged_voice_enabled = enabled
	_refresh_voice_enablement_ui()


func _refresh_voice_enablement_ui() -> void:
	if not is_instance_valid(_voice_tab):
		return
	var cfg := SingletonObject.get_voice_config()
	var voice_stt := cfg.stt_provider == VoiceConfig.STTProvider.VOICE_SERVICE
	_stt_backend_option.disabled = not voice_stt or not _staged_voice_enabled
	_stt_transport_option.disabled = not voice_stt or not _staged_voice_enabled
	_update_tts_section_enabled()


func _confirm_voice_deactivation() -> bool:
	if VoiceFeature.is_enabled() and not _staged_voice_enabled:
		var prompt := VoicePrompt.new()
		add_child(prompt)
		var accepted: bool = await prompt.ask(self)
		prompt.queue_free()
		return accepted
	return true


func _apply_staged_voice_enabled() -> void:
	if not _voice_enabled_loaded:
		return
	var disabling := VoiceFeature.is_enabled() and not _staged_voice_enabled
	VoiceFeature.set_enabled(_staged_voice_enabled)
	if not disabling:
		return
	if SingletonObject.Chats and SingletonObject.Chats.has_method("deactivate_turnrock_voice"):
		SingletonObject.Chats.deactivate_turnrock_voice()
	if SingletonObject.AtT and SingletonObject.AtT.has_method("deactivate_turnrock_voice"):
		SingletonObject.AtT.deactivate_turnrock_voice()
	_cancel_voice_preview()
	VoiceFeature.cancel_active()
	var manager = SingletonObject.plugin_manager
	if manager != null:
		manager.stop_plugin("voice", true)


func _on_voice_status_pressed() -> void:
	if not Core.client._connected:
		_voice_status_label.text = "Voice service status: Core not connected"
		return

	_voice_status_label.text = "Checking..."
	var client := SingletonObject.get_voice_client()
	var status: Dictionary = await client.get_status()

	if status.has("error"):
		_voice_status_label.text = "Voice service: %s" % status["error"]
	else:
		_voice_status_label.text = "Voice service: online"


## Load raw WAV bytes into an AudioStreamWAV resource.
#endregion Voice Tab

#region Containers Tab

const DockerManagerScript = preload("res://Scripts/Services/Docker/DockerManager.gd")
const ContainerDefScript = preload("res://Scripts/Services/Docker/ContainerDefinition.gd")
const AgentSessionsPanelScene = preload("res://Scenes/AgentSessionsPanel.tscn")

var _containers_tab: VBoxContainer
var _docker_status_label: Label
var _container_cards_vbox: VBoxContainer
var _docker_recheck_btn: Button
var _build_poll_timer: Timer
var _build_log_label: Label

func _create_containers_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_containers_tab = VBoxContainer.new()
	_containers_tab.name = "Containers"

	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_top", 8)
	margin.add_theme_constant_override("margin_bottom", 8)
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_containers_tab.add_child(margin)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var vbox := VBoxContainer.new()
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_theme_constant_override("separation", 8)
	scroll.add_child(vbox)

	# --- Docker Status Section ---
	var docker_header := Label.new()
	docker_header.text = "Docker Status"
	docker_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(docker_header)

	_docker_status_label = Label.new()
	_docker_status_label.text = "Checking..."
	_docker_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(_docker_status_label)

	var btn_row := HBoxContainer.new()
	btn_row.add_theme_constant_override("separation", 8)
	vbox.add_child(btn_row)

	_docker_recheck_btn = Button.new()
	_docker_recheck_btn.text = "Re-check Docker"
	_docker_recheck_btn.pressed.connect(_on_docker_recheck)
	btn_row.add_child(_docker_recheck_btn)

	vbox.add_child(HSeparator.new())

	# --- Managed Containers Section ---
	var containers_header := Label.new()
	containers_header.text = "Managed Containers"
	containers_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(containers_header)

	_container_cards_vbox = VBoxContainer.new()
	_container_cards_vbox.add_theme_constant_override("separation", 12)
	vbox.add_child(_container_cards_vbox)

	# Add Container button
	var add_btn := Button.new()
	add_btn.text = "+ Add Container"
	add_btn.pressed.connect(_on_add_container_pressed)
	vbox.add_child(add_btn)

	# Build log area (shown during builds)
	_build_log_label = Label.new()
	_build_log_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_build_log_label.add_theme_color_override("font_color", Color(0.7, 0.7, 0.7))
	_build_log_label.add_theme_font_size_override("font_size", 11)
	_build_log_label.visible = false
	vbox.add_child(_build_log_label)

	# --- Agent Sessions Section (its own scene) ---
	vbox.add_child(HSeparator.new())
	vbox.add_child(AgentSessionsPanelScene.instantiate())

	# Poll timer for build progress (1s interval)
	_build_poll_timer = Timer.new()
	_build_poll_timer.wait_time = 1.0
	_build_poll_timer.timeout.connect(_on_build_poll)
	_containers_tab.add_child(_build_poll_timer)

	tab_container.add_child(_containers_tab)

	# Run initial detection
	_refresh_docker_status()


func _refresh_docker_status() -> void:
	var manager: RefCounted = SingletonObject.get_docker_manager()
	var status: Dictionary = manager.detect()
	_update_docker_status_ui(status)
	_rebuild_container_cards()


func _update_docker_status_ui(status: Dictionary) -> void:
	if not _docker_status_label:
		return

	if status.get("available", false):
		var runtime: String = status.get("runtime", "unknown")
		var version: String = status.get("version", "")
		var gpu: String = "GPU available" if status.get("gpu_available", false) else "CPU only"
		_docker_status_label.text = "Docker %s (%s, %s)" % [version, runtime, gpu]
		_docker_status_label.add_theme_color_override("font_color", Color(0.2, 0.8, 0.2))
	else:
		var error: String = status.get("error", "Docker not found")
		_docker_status_label.text = error
		_docker_status_label.add_theme_color_override("font_color", Color(0.9, 0.3, 0.3))


func _rebuild_container_cards() -> void:
	if not _container_cards_vbox:
		return

	# Clear existing cards
	for child in _container_cards_vbox.get_children():
		child.queue_free()

	var manager: RefCounted = SingletonObject.get_docker_manager()
	var definitions: Array = manager.get_definitions()

	if definitions.is_empty():
		var empty_label := Label.new()
		empty_label.text = "No containers registered."
		empty_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		empty_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
		_container_cards_vbox.add_child(empty_label)
		return

	for definition in definitions:
		var card := _create_container_card(definition)
		_container_cards_vbox.add_child(card)


func _create_container_card(definition: Resource) -> PanelContainer:
	var panel := PanelContainer.new()

	var hbox := HBoxContainer.new()
	hbox.add_theme_constant_override("separation", 12)
	panel.add_child(hbox)

	# Left: info
	var info_vbox := VBoxContainer.new()
	info_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hbox.add_child(info_vbox)

	var name_label := Label.new()
	name_label.text = definition.display_name
	name_label.add_theme_font_size_override("font_size", 14)
	info_vbox.add_child(name_label)

	var manager: RefCounted = SingletonObject.get_docker_manager()
	var state: String = manager.get_state(definition)
	var state_label: Label = Label.new()
	state_label.name = "StateLabel"
	_apply_state_style(state_label, state)
	info_vbox.add_child(state_label)

	var image_label := Label.new()
	image_label.text = "Image: %s" % definition.image_name
	image_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	image_label.add_theme_font_size_override("font_size", 12)
	info_vbox.add_child(image_label)

	# Right: buttons
	var btn_vbox := VBoxContainer.new()
	btn_vbox.add_theme_constant_override("separation", 4)
	hbox.add_child(btn_vbox)

	var has_image: bool = manager.is_image_built(definition)

	if not has_image:
		var build_btn: Button = Button.new()
		build_btn.text = "Build"
		build_btn.pressed.connect(_on_build_pressed.bind(definition))
		btn_vbox.add_child(build_btn)
	else:
		var is_running: bool = manager.is_running(definition)
		var toggle_btn := Button.new()
		toggle_btn.text = "Stop" if is_running else "Start"
		toggle_btn.pressed.connect(_on_toggle_pressed.bind(definition))
		btn_vbox.add_child(toggle_btn)

		var rebuild_btn := Button.new()
		rebuild_btn.text = "Rebuild"
		rebuild_btn.pressed.connect(_on_build_pressed.bind(definition))
		btn_vbox.add_child(rebuild_btn)

	# Remove button (custom containers only)
	if not manager.is_builtin(definition):
		var remove_btn := Button.new()
		remove_btn.text = "Remove"
		remove_btn.add_theme_color_override("font_color", Color(0.9, 0.3, 0.3))
		remove_btn.pressed.connect(_on_remove_pressed.bind(definition))
		btn_vbox.add_child(remove_btn)

	return panel


func _apply_state_style(label: Label, state: String) -> void:
	match state:
		"running":
			label.text = "Running"
			label.add_theme_color_override("font_color", Color(0.2, 0.8, 0.2))
		"building":
			label.text = "Building..."
			label.add_theme_color_override("font_color", Color(0.9, 0.7, 0.2))
		"error":
			label.text = "Error"
			label.add_theme_color_override("font_color", Color(0.9, 0.3, 0.3))
		_:
			label.text = "Stopped"
			label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))


func _on_docker_recheck() -> void:
	_docker_status_label.text = "Checking..."
	_refresh_docker_status()


func _on_build_pressed(definition: Resource) -> void:
	var manager: RefCounted = SingletonObject.get_docker_manager()
	if manager.build_image(definition):
		_rebuild_container_cards()
		# Start polling for build progress
		if _build_log_label:
			_build_log_label.text = "Building %s..." % definition.display_name
			_build_log_label.visible = true
		if _build_poll_timer:
			_build_poll_timer.start()


func _on_toggle_pressed(definition: Resource) -> void:
	var manager: RefCounted = SingletonObject.get_docker_manager()
	if manager.is_running(definition):
		manager.stop_container(definition)
	else:
		manager.start_container(definition)
	_rebuild_container_cards()

func _on_remove_pressed(definition: Resource) -> void:
	var manager: RefCounted = SingletonObject.get_docker_manager()
	manager.remove_container(definition)
	_rebuild_container_cards()


func _on_add_container_pressed() -> void:
	# Create a popup dialog for adding a new container
	var dialog := AcceptDialog.new()
	dialog.title = "Add Container"
	dialog.min_size = Vector2(500, 400)

	var form := VBoxContainer.new()
	form.add_theme_constant_override("separation", 6)

	var fields: Dictionary = {}

	# Display Name
	var name_row := HBoxContainer.new()
	var name_lbl := Label.new()
	name_lbl.text = "Display Name:"
	name_lbl.custom_minimum_size = Vector2(120, 0)
	name_row.add_child(name_lbl)
	var name_edit := LineEdit.new()
	name_edit.placeholder_text = "My Container"
	name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	name_row.add_child(name_edit)
	form.add_child(name_row)
	fields["display_name"] = name_edit

	# Image Name
	var img_row := HBoxContainer.new()
	var img_lbl := Label.new()
	img_lbl.text = "Image Name:"
	img_lbl.custom_minimum_size = Vector2(120, 0)
	img_row.add_child(img_lbl)
	var img_edit := LineEdit.new()
	img_edit.placeholder_text = "my-container"
	img_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	img_row.add_child(img_edit)
	form.add_child(img_row)
	fields["image_name"] = img_edit

	# Dockerfile Path
	var df_row := HBoxContainer.new()
	var df_lbl := Label.new()
	df_lbl.text = "Dockerfile:"
	df_lbl.custom_minimum_size = Vector2(120, 0)
	df_row.add_child(df_lbl)
	var df_edit := LineEdit.new()
	df_edit.placeholder_text = "/path/to/Dockerfile"
	df_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	df_row.add_child(df_edit)
	form.add_child(df_row)
	fields["dockerfile_path"] = df_edit

	# Build Context
	var ctx_row := HBoxContainer.new()
	var ctx_lbl := Label.new()
	ctx_lbl.text = "Build Context:"
	ctx_lbl.custom_minimum_size = Vector2(120, 0)
	ctx_row.add_child(ctx_lbl)
	var ctx_edit := LineEdit.new()
	ctx_edit.placeholder_text = "/path/to/context/ (directory with Dockerfile)"
	ctx_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ctx_row.add_child(ctx_edit)
	form.add_child(ctx_row)
	fields["build_context"] = ctx_edit

	# Port (simple: one host:container pair)
	var port_row := HBoxContainer.new()
	var port_lbl := Label.new()
	port_lbl.text = "Port (host:ctr):"
	port_lbl.custom_minimum_size = Vector2(120, 0)
	port_row.add_child(port_lbl)
	var port_edit := LineEdit.new()
	port_edit.placeholder_text = "8080:8080"
	port_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	port_row.add_child(port_edit)
	form.add_child(port_row)
	fields["port"] = port_edit

	# Health Endpoint
	var health_row := HBoxContainer.new()
	var health_lbl := Label.new()
	health_lbl.text = "Health URL:"
	health_lbl.custom_minimum_size = Vector2(120, 0)
	health_row.add_child(health_lbl)
	var health_edit := LineEdit.new()
	health_edit.placeholder_text = "http://localhost:8080/health (optional)"
	health_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	health_row.add_child(health_edit)
	form.add_child(health_row)
	fields["health_endpoint"] = health_edit

	# GPU optional
	var gpu_check := CheckButton.new()
	gpu_check.text = "Request GPU if available"
	form.add_child(gpu_check)
	fields["gpu_optional"] = gpu_check

	dialog.add_child(form)

	dialog.confirmed.connect(func():
		var dn: String = fields["display_name"].text.strip_edges()
		var img: String = fields["image_name"].text.strip_edges()
		var df: String = fields["dockerfile_path"].text.strip_edges()
		var ctx: String = fields["build_context"].text.strip_edges()
		var hp: String = fields["health_endpoint"].text.strip_edges()
		var gpu: bool = fields["gpu_optional"].button_pressed

		if img == "":
			return  # Need at least image name

		# Parse port
		var ports: Dictionary = {}
		var port_str: String = fields["port"].text.strip_edges()
		if ":" in port_str:
			var parts: PackedStringArray = port_str.split(":")
			if parts.size() == 2 and parts[0].is_valid_int() and parts[1].is_valid_int():
				ports[parts[0].to_int()] = parts[1].to_int()

		if dn == "":
			dn = img

		if ctx == "" and df != "":
			ctx = df.get_base_dir()

		var manager: RefCounted = SingletonObject.get_docker_manager()
		manager.register_custom(dn, img, df, ctx, ports, hp, gpu)
		_rebuild_container_cards()
		dialog.queue_free()
	)

	dialog.canceled.connect(func():
		dialog.queue_free()
	)

	add_child(dialog)
	dialog.popup_centered()


func _on_build_poll() -> void:
	var manager: RefCounted = SingletonObject.get_docker_manager()
	var any_building := false

	for def in manager.get_definitions():
		if manager.get_state(def) == "building":
			any_building = true
			var still_going: bool = manager.poll_build(def)
			if not still_going:
				# Build finished — refresh cards and show result
				_rebuild_container_cards()
				if _build_log_label:
					var state: String = manager.get_state(def)
					if state == "error":
						_build_log_label.text = "Build failed for %s. Check log." % def.display_name
						_build_log_label.add_theme_color_override("font_color", Color(0.9, 0.3, 0.3))
					else:
						_build_log_label.text = "Build complete: %s" % def.display_name
						_build_log_label.add_theme_color_override("font_color", Color(0.2, 0.8, 0.2))

	if not any_building and _build_poll_timer:
		_build_poll_timer.stop()

#endregion Containers Tab

#region Terminal Tab
var _terminal_tab: VBoxContainer
var _term_theme_option: OptionButton
var _term_palette_grid: GridContainer
var _term_fg_picker: ColorPickerButton
var _term_bg_picker: ColorPickerButton
var _term_font_option: OptionButton
var _term_font_size_spin: SpinBox
var _term_scrollback_option: OptionButton
var _term_cursor_option: OptionButton
var _term_cursor_blink: CheckButton
var _term_preview_label: Label
var _term_loading: bool = false

var _available_fonts: Array[Dictionary] = []
const SCROLLBACK_OPTIONS = [500, 1000, 5000, 10000, -1]

func _create_terminal_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_terminal_tab = VBoxContainer.new()
	_terminal_tab.name = "Terminal"

	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_top", 8)
	margin.add_theme_constant_override("margin_bottom", 8)
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_terminal_tab.add_child(margin)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var vbox := VBoxContainer.new()
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_theme_constant_override("separation", 8)
	scroll.add_child(vbox)

	_scan_available_fonts()
	var tc: TerminalConfig = SingletonObject.get_terminal_config()

	# --- Color Theme ---
	var theme_header := Label.new()
	theme_header.text = "Color Theme"
	theme_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(theme_header)

	var theme_row := HBoxContainer.new()
	theme_row.add_theme_constant_override("separation", 8)
	vbox.add_child(theme_row)
	var theme_lbl := Label.new()
	theme_lbl.text = "Theme:"
	theme_lbl.custom_minimum_size = Vector2(140, 0)
	theme_row.add_child(theme_lbl)

	_term_theme_option = OptionButton.new()
	_term_theme_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for theme_name in TerminalThemes.list_themes():
		_term_theme_option.add_item(TerminalThemes.theme_display_name(theme_name))
		_term_theme_option.set_item_metadata(_term_theme_option.item_count - 1, theme_name)
	_term_theme_option.add_item("Custom")
	_term_theme_option.set_item_metadata(_term_theme_option.item_count - 1, "custom")
	theme_row.add_child(_term_theme_option)

	# Palette color grid (2 rows x 8 columns)
	_term_palette_grid = GridContainer.new()
	_term_palette_grid.columns = 8
	_term_palette_grid.add_theme_constant_override("h_separation", 4)
	_term_palette_grid.add_theme_constant_override("v_separation", 4)
	vbox.add_child(_term_palette_grid)
	for i in range(16):
		var cpb := ColorPickerButton.new()
		cpb.custom_minimum_size = Vector2(32, 24)
		cpb.color = Color.BLACK
		cpb.color_changed.connect(_on_term_palette_color_changed.bind(i))
		_term_palette_grid.add_child(cpb)

	# Default fg/bg
	var fgbg_row := HBoxContainer.new()
	fgbg_row.add_theme_constant_override("separation", 8)
	vbox.add_child(fgbg_row)

	var fg_lbl := Label.new()
	fg_lbl.text = "Foreground:"
	fg_lbl.custom_minimum_size = Vector2(140, 0)
	fgbg_row.add_child(fg_lbl)
	_term_fg_picker = ColorPickerButton.new()
	_term_fg_picker.custom_minimum_size = Vector2(48, 24)
	_term_fg_picker.color = tc.default_fg
	_term_fg_picker.color_changed.connect(func(c): if not _term_loading: tc.default_fg = c)
	fgbg_row.add_child(_term_fg_picker)

	var bg_lbl := Label.new()
	bg_lbl.text = "Background:"
	bg_lbl.custom_minimum_size = Vector2(100, 0)
	fgbg_row.add_child(bg_lbl)
	_term_bg_picker = ColorPickerButton.new()
	_term_bg_picker.custom_minimum_size = Vector2(48, 24)
	_term_bg_picker.color = tc.default_bg
	_term_bg_picker.color_changed.connect(func(c): if not _term_loading: tc.default_bg = c)
	fgbg_row.add_child(_term_bg_picker)

	# Separator
	vbox.add_child(HSeparator.new())

	# --- Font ---
	var font_header := Label.new()
	font_header.text = "Font"
	font_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(font_header)

	var font_row := HBoxContainer.new()
	font_row.add_theme_constant_override("separation", 8)
	vbox.add_child(font_row)
	var font_lbl := Label.new()
	font_lbl.text = "Family:"
	font_lbl.custom_minimum_size = Vector2(140, 0)
	font_row.add_child(font_lbl)

	_term_font_option = OptionButton.new()
	_term_font_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for i in range(_available_fonts.size()):
		_term_font_option.add_item(_available_fonts[i].name)
		_term_font_option.set_item_metadata(i, _available_fonts[i].path)
	font_row.add_child(_term_font_option)

	var size_row := HBoxContainer.new()
	size_row.add_theme_constant_override("separation", 8)
	vbox.add_child(size_row)
	var size_lbl := Label.new()
	size_lbl.text = "Size:"
	size_lbl.custom_minimum_size = Vector2(140, 0)
	size_row.add_child(size_lbl)

	_term_font_size_spin = SpinBox.new()
	_term_font_size_spin.min_value = 8
	_term_font_size_spin.max_value = 32
	_term_font_size_spin.step = 1
	_term_font_size_spin.value = tc.font_size
	size_row.add_child(_term_font_size_spin)

	# Preview
	_term_preview_label = Label.new()
	_term_preview_label.text = "The quick brown fox jumps over the lazy dog 0123456789"
	_term_preview_label.add_theme_font_size_override("font_size", tc.font_size)
	vbox.add_child(_term_preview_label)

	# Separator
	vbox.add_child(HSeparator.new())

	# --- Scrollback ---
	var scroll_header := Label.new()
	scroll_header.text = "Scrollback"
	scroll_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(scroll_header)

	var scroll_row := HBoxContainer.new()
	scroll_row.add_theme_constant_override("separation", 8)
	vbox.add_child(scroll_row)
	var scroll_lbl := Label.new()
	scroll_lbl.text = "Buffer Lines:"
	scroll_lbl.custom_minimum_size = Vector2(140, 0)
	scroll_row.add_child(scroll_lbl)

	_term_scrollback_option = OptionButton.new()
	for val in SCROLLBACK_OPTIONS:
		_term_scrollback_option.add_item("Unlimited" if val == -1 else str(val))
	scroll_row.add_child(_term_scrollback_option)

	# Separator
	vbox.add_child(HSeparator.new())

	# --- Cursor ---
	var cursor_header := Label.new()
	cursor_header.text = "Cursor"
	cursor_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(cursor_header)

	var cursor_row := HBoxContainer.new()
	cursor_row.add_theme_constant_override("separation", 8)
	vbox.add_child(cursor_row)
	var cursor_lbl := Label.new()
	cursor_lbl.text = "Style:"
	cursor_lbl.custom_minimum_size = Vector2(140, 0)
	cursor_row.add_child(cursor_lbl)

	_term_cursor_option = OptionButton.new()
	_term_cursor_option.add_item("Block")
	_term_cursor_option.add_item("Bar")
	_term_cursor_option.add_item("Underline")
	cursor_row.add_child(_term_cursor_option)

	_term_cursor_blink = CheckButton.new()
	_term_cursor_blink.text = "Blink"
	_term_cursor_blink.button_pressed = tc.cursor_blink
	vbox.add_child(_term_cursor_blink)

	tab_container.add_child(_terminal_tab)

	# Wire signals
	_term_theme_option.item_selected.connect(_on_term_theme_selected)
	_term_font_option.item_selected.connect(_on_term_font_selected)
	_term_font_size_spin.value_changed.connect(_on_term_font_size_changed)
	_term_scrollback_option.item_selected.connect(_on_term_scrollback_selected)
	_term_cursor_option.item_selected.connect(_on_term_cursor_selected)
	_term_cursor_blink.toggled.connect(_on_term_cursor_blink_toggled)

	# Populate initial values
	_term_load_values()


func _scan_available_fonts() -> void:
	_available_fonts.clear()
	var font_dir := "res://assets/fonts/CascadiaCode/"
	var dir := DirAccess.open(font_dir)
	if not dir:
		_available_fonts.append({"name": "CascadiaMono", "path": font_dir + "CascadiaMono.ttf"})
		return
	dir.list_dir_begin()
	var file := dir.get_next()
	while file != "":
		if file.ends_with(".ttf") and not file.ends_with(".import"):
			var display := file.get_basename()
			_available_fonts.append({"name": display, "path": font_dir + file})
		file = dir.get_next()
	_available_fonts.sort_custom(func(a, b): return a.name < b.name)


func _term_load_values() -> void:
	_term_loading = true
	var tc: TerminalConfig = SingletonObject.get_terminal_config()

	# Theme dropdown
	for i in range(_term_theme_option.item_count):
		if _term_theme_option.get_item_metadata(i) == tc.theme_name:
			_term_theme_option.selected = i
			break

	# Palette grid
	_term_update_palette_display()

	# fg/bg
	var fgbg := tc.get_theme_fg_bg()
	_term_fg_picker.color = fgbg.fg
	_term_bg_picker.color = fgbg.bg

	# Font
	for i in range(_available_fonts.size()):
		if _available_fonts[i].path == tc.font_family:
			_term_font_option.selected = i
			break
	_term_font_size_spin.value = tc.font_size
	_term_update_preview()

	# Scrollback
	for i in range(SCROLLBACK_OPTIONS.size()):
		if SCROLLBACK_OPTIONS[i] == tc.scrollback_lines:
			_term_scrollback_option.selected = i
			break

	# Cursor
	_term_cursor_option.selected = tc.cursor_style
	_term_cursor_blink.button_pressed = tc.cursor_blink

	_term_loading = false


func _term_update_palette_display() -> void:
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	var palette := tc.get_active_palette()
	var is_custom := tc.theme_name == "custom"
	for i in range(mini(16, _term_palette_grid.get_child_count())):
		var cpb: ColorPickerButton = _term_palette_grid.get_child(i)
		if i < palette.size():
			cpb.color = palette[i]
		cpb.disabled = not is_custom


func _term_update_preview() -> void:
	if _term_preview_label:
		var tc: TerminalConfig = SingletonObject.get_terminal_config()
		var f := tc.get_font()
		if f:
			_term_preview_label.add_theme_font_override("font", f)
		_term_preview_label.add_theme_font_size_override("font_size", tc.font_size)


func _on_term_theme_selected(idx: int) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	var theme_name: String = _term_theme_option.get_item_metadata(idx)
	tc.theme_name = theme_name
	# Update fg/bg from theme
	var fgbg := tc.get_theme_fg_bg()
	tc.default_fg = fgbg.fg
	tc.default_bg = fgbg.bg
	_term_fg_picker.color = fgbg.fg
	_term_bg_picker.color = fgbg.bg
	_term_update_palette_display()


func _on_term_palette_color_changed(color: Color, idx: int) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	if tc.theme_name != "custom":
		return
	var pal := tc.custom_palette
	if pal.size() != 16:
		pal = tc.get_active_palette()
	pal[idx] = color
	tc.custom_palette = pal


func _on_term_font_selected(idx: int) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	tc.font_family = _available_fonts[idx].path
	_term_update_preview()


func _on_term_font_size_changed(val: float) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	tc.font_size = int(val)
	_term_update_preview()


func _on_term_scrollback_selected(idx: int) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	tc.scrollback_lines = SCROLLBACK_OPTIONS[idx]


func _on_term_cursor_selected(idx: int) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	tc.cursor_style = idx


func _on_term_cursor_blink_toggled(pressed: bool) -> void:
	if _term_loading:
		return
	var tc: TerminalConfig = SingletonObject.get_terminal_config()
	tc.cursor_blink = pressed

#endregion Terminal Tab


#region Agent Context Tab

var _agent_context_tab: VBoxContainer
var _agent_primary_model_picker: ProviderOptionButton
var _agent_fallback_model_picker: ProviderOptionButton
var _agent_fallback_enabled_check: CheckButton
var _agent_summary_prompt_edit: TextEdit
var _agent_reasoning_option: OptionButton
var _agent_temperature_spin: SpinBox
var _agent_context_spin: SpinBox
var _agent_summary_timeout_spin: SpinBox
var _agent_context_pref_loading: bool = false
var _agent_debug_log_edit: LineEdit

# ToolMemoryManager controls
var _tmm_enabled_check: CheckButton
var _tmm_dehydrate_spin: SpinBox
var _tmm_max_summary_spin: SpinBox
var _tmm_drop_refs_spin: SpinBox
var _tmm_max_tool_schema_spin: SpinBox
var _tmm_max_index_spin: SpinBox

func _create_agent_context_tab() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	_agent_context_tab = VBoxContainer.new()
	_agent_context_tab.name = "Agent Context"

	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_top", 8)
	margin.add_theme_constant_override("margin_bottom", 8)
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_agent_context_tab.add_child(margin)

	var scroll := ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var vbox := VBoxContainer.new()
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_theme_constant_override("separation", 8)
	scroll.add_child(vbox)

	# --- ToolMemoryManager section ---
	var tmm_header := Label.new()
	tmm_header.text = "Tool Memory Manager"
	tmm_header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(tmm_header)

	var tmm_enable_row := HBoxContainer.new()
	tmm_enable_row.add_theme_constant_override("separation", 8)
	vbox.add_child(tmm_enable_row)
	_tmm_enabled_check = CheckButton.new()
	_tmm_enabled_check.text = "Enable Tool Memory Optimization"
	_tmm_enabled_check.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	tmm_enable_row.add_child(_tmm_enabled_check)

	var _tmm_make_spin_row := func(label_text: String, default_val: float, min_val: float, max_val: float, step_val: float) -> SpinBox:
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 8)
		vbox.add_child(row)
		var lbl := Label.new()
		lbl.text = label_text
		lbl.custom_minimum_size = Vector2(260, 0)
		row.add_child(lbl)
		var spin := SpinBox.new()
		spin.min_value = min_val
		spin.max_value = max_val
		spin.step = step_val
		spin.value = default_val
		spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		spin.value_changed.connect(func(_v: float): _save_agent_context_summary_preferences())
		row.add_child(spin)
		return spin

	_tmm_dehydrate_spin = _tmm_make_spin_row.call("Tool Context Window (batch size)", 1, 1, 50, 1)
	_tmm_max_summary_spin = _tmm_make_spin_row.call("Max summary length (chars)", 2000, 500, 20000, 100)
	_tmm_drop_refs_spin = _tmm_make_spin_row.call("Drop refs after N rounds (-1=never)", -1, -1, 100, 1)
	_tmm_max_tool_schema_spin = _tmm_make_spin_row.call("Max active tool schemas (0=unlimited)", 0, 0, 50, 1)
	_tmm_max_index_spin = _tmm_make_spin_row.call("Max recovery index entries", 50, 10, 500, 10)

	var _tmm_spins: Array[SpinBox] = [
		_tmm_dehydrate_spin, _tmm_max_summary_spin, _tmm_drop_refs_spin,
		_tmm_max_tool_schema_spin, _tmm_max_index_spin
	]
	_tmm_enabled_check.toggled.connect(func(on: bool) -> void:
		for sp in _tmm_spins:
			sp.editable = on
		# Also disable summary controls when master switch is off
		if _agent_primary_model_picker:
			_agent_primary_model_picker.disabled = not on
		if _agent_fallback_model_picker:
			_agent_fallback_model_picker.disabled = not on
		if _agent_fallback_enabled_check:
			_agent_fallback_enabled_check.disabled = not on
		if _agent_summary_prompt_edit:
			_agent_summary_prompt_edit.editable = on
		if _agent_temperature_spin:
			_agent_temperature_spin.editable = on
		if _agent_summary_timeout_spin:
			_agent_summary_timeout_spin.editable = on
		if _agent_reasoning_option:
			_agent_reasoning_option.disabled = not on
		if _agent_context_spin:
			_agent_context_spin.editable = on
		_save_agent_context_summary_preferences()
	)
	# Apply initial greyed state (off by default)
	for sp in _tmm_spins:
		sp.editable = false

	vbox.add_child(HSeparator.new())

	# --- Floating Tool Summary section ---
	var header := Label.new()
	header.text = "Floating Tool Summary"
	header.add_theme_font_size_override("font_size", 16)
	vbox.add_child(header)

	var help := Label.new()
	help.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	help.text = "This summary pipeline stays disabled until you configure a primary provider, primary model, and system prompt."
	vbox.add_child(help)

	var primary_provider_row := HBoxContainer.new()
	primary_provider_row.add_theme_constant_override("separation", 8)
	vbox.add_child(primary_provider_row)
	var primary_provider_label := Label.new()
	primary_provider_label.text = "Primary Model:"
	primary_provider_label.custom_minimum_size = Vector2(160, 0)
	primary_provider_row.add_child(primary_provider_label)
	_agent_primary_model_picker = ProviderOptionButton.new()
	_agent_primary_model_picker.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_primary_model_picker.item_selected.connect(func(_idx: int): _save_agent_context_summary_preferences())
	primary_provider_row.add_child(_agent_primary_model_picker)

	var fallback_provider_row := HBoxContainer.new()
	fallback_provider_row.add_theme_constant_override("separation", 8)
	vbox.add_child(fallback_provider_row)
	var fallback_provider_label := Label.new()
	fallback_provider_label.text = "Fallback Model:"
	fallback_provider_label.custom_minimum_size = Vector2(160, 0)
	fallback_provider_row.add_child(fallback_provider_label)
	_agent_fallback_model_picker = ProviderOptionButton.new()
	_agent_fallback_model_picker.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_fallback_model_picker.visible = false
	_agent_fallback_model_picker.item_selected.connect(func(_idx: int): _save_agent_context_summary_preferences())
	fallback_provider_row.add_child(_agent_fallback_model_picker)
	_agent_fallback_enabled_check = CheckButton.new()
	_agent_fallback_enabled_check.text = "Enabled"
	_agent_fallback_enabled_check.toggled.connect(func(toggled: bool):
		_agent_fallback_model_picker.visible = toggled
		_save_agent_context_summary_preferences()
	)
	fallback_provider_row.add_child(_agent_fallback_enabled_check)

	var reasoning_row := HBoxContainer.new()
	reasoning_row.add_theme_constant_override("separation", 8)
	vbox.add_child(reasoning_row)
	var reasoning_label := Label.new()
	reasoning_label.text = "Reasoning Effort:"
	reasoning_label.custom_minimum_size = Vector2(160, 0)
	reasoning_row.add_child(reasoning_label)
	_agent_reasoning_option = OptionButton.new()
	_agent_reasoning_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_reasoning_option.add_item("Default", -1)
	_agent_reasoning_option.add_item("Minimal", 0)
	_agent_reasoning_option.add_item("Low", 1)
	_agent_reasoning_option.add_item("Medium", 2)
	_agent_reasoning_option.add_item("High", 3)
	_agent_reasoning_option.add_item("XHigh", 4)
	_agent_reasoning_option.item_selected.connect(func(_idx: int): _save_agent_context_summary_preferences())
	reasoning_row.add_child(_agent_reasoning_option)

	var temperature_row := HBoxContainer.new()
	temperature_row.add_theme_constant_override("separation", 8)
	vbox.add_child(temperature_row)
	var temperature_label := Label.new()
	temperature_label.text = "Temperature:"
	temperature_label.custom_minimum_size = Vector2(160, 0)
	temperature_row.add_child(temperature_label)
	_agent_temperature_spin = SpinBox.new()
	_agent_temperature_spin.min_value = 0.0
	_agent_temperature_spin.max_value = 2.0
	_agent_temperature_spin.step = 0.1
	_agent_temperature_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_temperature_spin.value_changed.connect(func(_value: float): _save_agent_context_summary_preferences())
	temperature_row.add_child(_agent_temperature_spin)

	var context_row := HBoxContainer.new()
	context_row.add_theme_constant_override("separation", 8)
	vbox.add_child(context_row)
	var context_label := Label.new()
	context_label.text = "Context Size:"
	context_label.custom_minimum_size = Vector2(160, 0)
	context_row.add_child(context_label)
	_agent_context_spin = SpinBox.new()
	_agent_context_spin.min_value = 0
	_agent_context_spin.max_value = 1000000
	_agent_context_spin.step = 1024
	_agent_context_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_context_spin.value_changed.connect(func(_value: float): _save_agent_context_summary_preferences())
	context_row.add_child(_agent_context_spin)

	var timeout_row := HBoxContainer.new()
	timeout_row.add_theme_constant_override("separation", 8)
	vbox.add_child(timeout_row)
	var timeout_label := Label.new()
	timeout_label.text = "Summary Timeout:"
	timeout_label.custom_minimum_size = Vector2(160, 0)
	timeout_row.add_child(timeout_label)
	_agent_summary_timeout_spin = SpinBox.new()
	_agent_summary_timeout_spin.min_value = 5.0
	_agent_summary_timeout_spin.max_value = 300.0
	_agent_summary_timeout_spin.step = 5.0
	_agent_summary_timeout_spin.suffix = "s"
	_agent_summary_timeout_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_summary_timeout_spin.value_changed.connect(func(_value: float): _save_agent_context_summary_preferences())
	timeout_row.add_child(_agent_summary_timeout_spin)

	var prompt_label := Label.new()
	prompt_label.text = "System Prompt:"
	vbox.add_child(prompt_label)
	_agent_summary_prompt_edit = TextEdit.new()
	_agent_summary_prompt_edit.custom_minimum_size = Vector2(0, 180)
	_agent_summary_prompt_edit.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_agent_summary_prompt_edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_agent_summary_prompt_edit.text_changed.connect(_save_agent_context_summary_preferences)
	vbox.add_child(_agent_summary_prompt_edit)

	vbox.add_child(HSeparator.new())

	var debug_header := Label.new()
	debug_header.text = "Debug Logging"
	debug_header.add_theme_font_size_override("font_size", 14)
	vbox.add_child(debug_header)

	var debug_row := HBoxContainer.new()
	debug_row.add_theme_constant_override("separation", 8)
	vbox.add_child(debug_row)
	var debug_label := Label.new()
	debug_label.text = "Anthropic Log File:"
	debug_label.custom_minimum_size = Vector2(160, 0)
	debug_row.add_child(debug_label)
	_agent_debug_log_edit = LineEdit.new()
	_agent_debug_log_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_agent_debug_log_edit.placeholder_text = "Empty = no logging. e.g. /tmp/anthropic_debug.jsonl"
	_agent_debug_log_edit.text_changed.connect(func(new_text: String):
		AnthropicProvider.debug_log_path = new_text.strip_edges()
	)
	debug_row.add_child(_agent_debug_log_edit)

	tab_container.add_child(_agent_context_tab)
	_sync_agent_context_model_pickers()
	call_deferred("_load_agent_context_summary_preferences")


func _set_model_picker_to_spec(option: ProviderOptionButton, spec: Dictionary) -> void:
	if option.select_provider_spec(spec):
		return
	if spec.get("kind") in ["builtin", "dynamic"]:
		option.show_unavailable_model(MCPToolUtils.coerce_int(spec["model_id"], -1))
		return
	if not spec.is_empty():
		option.select(-1)
		return
	if option.get_item_count() > 0:
		option.select(0)


func _set_option_to_id(option: OptionButton, selected_id: int) -> void:
	for i in range(option.item_count):
		if option.get_item_id(i) == selected_id:
			option.select(i)
			return
	if option.item_count > 0:
		option.select(0)


func _sync_agent_context_model_pickers() -> void:
	if not _agent_primary_model_picker or not _agent_fallback_model_picker:
		return
	# Use Core.services (already discovered) instead of service_selection helper
	var chat_services: Array[Service] = [Service.create_chat_service()]
	for service in Core.services:
		if Core.get_service_history_type(service) != ServiceHistory.ServiceType.CHAT:
			continue
		if service.client_id == Service.INTERNAL_CHAT_SERVICE_ID:
			continue
		chat_services.append(service)

	_agent_primary_model_picker.switch_to_provider_set_for_services(chat_services)
	_agent_fallback_model_picker.switch_to_provider_set_for_services(chat_services)


func _restore_agent_context_model_picker_selections() -> void:
	if not _agent_primary_model_picker:
		return
	_agent_context_pref_loading = true
	var cfg := get_agent_context_summary_config()
	_set_model_picker_to_spec(_agent_primary_model_picker, cfg.get("primary_provider", {}))
	_set_model_picker_to_spec(_agent_fallback_model_picker, cfg.get("fallback_provider", {}))
	_agent_context_pref_loading = false


func _load_agent_context_summary_preferences() -> void:
	if not _agent_primary_model_picker:
		return
	_agent_context_pref_loading = true
	_sync_agent_context_model_pickers()
	var cfg := get_agent_context_summary_config()
	_set_model_picker_to_spec(_agent_primary_model_picker, cfg.get("primary_provider", {}))
	_set_model_picker_to_spec(_agent_fallback_model_picker, cfg.get("fallback_provider", {}))
	_agent_fallback_enabled_check.button_pressed = bool(cfg.get("fallback_enabled", false))
	_agent_fallback_model_picker.visible = _agent_fallback_enabled_check.button_pressed
	_agent_summary_prompt_edit.text = str(cfg.get("system_prompt", ""))
	_agent_temperature_spin.value = float(cfg.get("temperature", 0.2))
	_agent_context_spin.value = int(cfg.get("context_size", 0))
	_agent_summary_timeout_spin.value = float(cfg.get("summary_timeout", 30.0))
	if _agent_debug_log_edit:
		var log_path: String = str(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "debug_log_path") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "debug_log_path") != null else "")
		_agent_debug_log_edit.text = log_path
		AnthropicProvider.debug_log_path = log_path
	var reasoning := str(cfg.get("reasoning_effort", ""))
	var selected_reasoning := -1
	match reasoning:
		"minimal":
			selected_reasoning = 0
		"low":
			selected_reasoning = 1
		"medium":
			selected_reasoning = 2
		"high":
			selected_reasoning = 3
		"xhigh":
			selected_reasoning = 4
	_set_option_to_id(_agent_reasoning_option, selected_reasoning)
	if _tmm_enabled_check:
		var tmm_enabled := bool(SingletonObject.get_config_file_value("ToolMemoryManager", "enabled") if SingletonObject.get_config_file_value("ToolMemoryManager", "enabled") != null else false)
		_tmm_enabled_check.button_pressed = tmm_enabled
		_tmm_dehydrate_spin.value = int(SingletonObject.get_config_file_value("ToolMemoryManager", "dehydrate_after_n_rounds") if SingletonObject.get_config_file_value("ToolMemoryManager", "dehydrate_after_n_rounds") != null else 1)
		_tmm_max_summary_spin.value = int(SingletonObject.get_config_file_value("ToolMemoryManager", "max_floating_summary_chars") if SingletonObject.get_config_file_value("ToolMemoryManager", "max_floating_summary_chars") != null else 2000)
		_tmm_drop_refs_spin.value = int(SingletonObject.get_config_file_value("ToolMemoryManager", "drop_refs_after_n_rounds") if SingletonObject.get_config_file_value("ToolMemoryManager", "drop_refs_after_n_rounds") != null else -1)
		_tmm_max_tool_schema_spin.value = int(SingletonObject.get_config_file_value("ToolMemoryManager", "max_tool_schema_count") if SingletonObject.get_config_file_value("ToolMemoryManager", "max_tool_schema_count") != null else 0)
		_tmm_max_index_spin.value = int(SingletonObject.get_config_file_value("ToolMemoryManager", "max_index_entries") if SingletonObject.get_config_file_value("ToolMemoryManager", "max_index_entries") != null else 50)
		var tmm_spins_load: Array[SpinBox] = [
			_tmm_dehydrate_spin, _tmm_max_summary_spin, _tmm_drop_refs_spin,
			_tmm_max_tool_schema_spin, _tmm_max_index_spin
		]
		for sp in tmm_spins_load:
			sp.editable = tmm_enabled
		# Also apply greyed state to summary controls
		if _agent_primary_model_picker:
			_agent_primary_model_picker.disabled = not tmm_enabled
		if _agent_fallback_model_picker:
			_agent_fallback_model_picker.disabled = not tmm_enabled
		if _agent_fallback_enabled_check:
			_agent_fallback_enabled_check.disabled = not tmm_enabled
		if _agent_summary_prompt_edit:
			_agent_summary_prompt_edit.editable = tmm_enabled
		if _agent_temperature_spin:
			_agent_temperature_spin.editable = tmm_enabled
		if _agent_summary_timeout_spin:
			_agent_summary_timeout_spin.editable = tmm_enabled
		if _agent_reasoning_option:
			_agent_reasoning_option.disabled = not tmm_enabled
		if _agent_context_spin:
			_agent_context_spin.editable = tmm_enabled
	_agent_context_pref_loading = false


func _save_agent_context_summary_preferences() -> void:
	if not _agent_primary_model_picker:
		return
	if _agent_context_pref_loading:
		return

	var reasoning_effort := ""
	match _agent_reasoning_option.get_selected_id():
		0:
			reasoning_effort = "minimal"
		1:
			reasoning_effort = "low"
		2:
			reasoning_effort = "medium"
		3:
			reasoning_effort = "high"
		4:
			reasoning_effort = "xhigh"

	var primary_spec := _agent_primary_model_picker.get_selected_provider_spec()
	if not primary_spec.is_empty():
		SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "primary_provider", primary_spec)
	var fallback_enabled := _agent_fallback_enabled_check.button_pressed
	SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "fallback_enabled", fallback_enabled)
	var fallback_spec := _agent_fallback_model_picker.get_selected_provider_spec()
	if not fallback_enabled or not fallback_spec.is_empty():
		SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "fallback_provider", fallback_spec if fallback_enabled else {})
	SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "system_prompt", _agent_summary_prompt_edit.text.strip_edges())
	SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "reasoning_effort", reasoning_effort)
	SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "temperature", _agent_temperature_spin.value)
	SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "context_size", int(_agent_context_spin.value))
	SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "summary_timeout", _agent_summary_timeout_spin.value)
	if _tmm_enabled_check:
		SingletonObject.save_to_config_file("ToolMemoryManager", "enabled", _tmm_enabled_check.button_pressed)
		SingletonObject.save_to_config_file("ToolMemoryManager", "dehydrate_after_n_rounds", int(_tmm_dehydrate_spin.value))
		SingletonObject.save_to_config_file("ToolMemoryManager", "max_floating_summary_chars", int(_tmm_max_summary_spin.value))
		SingletonObject.save_to_config_file("ToolMemoryManager", "drop_refs_after_n_rounds", int(_tmm_drop_refs_spin.value))
		SingletonObject.save_to_config_file("ToolMemoryManager", "max_tool_schema_count", int(_tmm_max_tool_schema_spin.value))
		SingletonObject.save_to_config_file("ToolMemoryManager", "max_index_entries", int(_tmm_max_index_spin.value))
	if _agent_debug_log_edit:
		SingletonObject.save_to_config_file(AGENT_CONTEXT_SECTION, "debug_log_path", _agent_debug_log_edit.text.strip_edges())
		AnthropicProvider.debug_log_path = _agent_debug_log_edit.text.strip_edges()


func get_agent_context_summary_config() -> Dictionary:
	var primary_provider_value = SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "primary_provider")
	var fallback_provider_value = SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "fallback_provider")
	return {
		"primary_provider": _normalize_agent_context_provider_spec(primary_provider_value if primary_provider_value != null else _get_legacy_agent_context_provider_spec("primary")),
		"fallback_enabled": bool(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "fallback_enabled") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "fallback_enabled") != null else false),
		"fallback_provider": _normalize_agent_context_provider_spec(fallback_provider_value if fallback_provider_value != null else _get_legacy_agent_context_provider_spec("fallback")),
		"system_prompt": str(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "system_prompt") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "system_prompt") != null else ""),
		"reasoning_effort": str(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "reasoning_effort") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "reasoning_effort") != null else ""),
		"temperature": float(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "temperature") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "temperature") != null else 0.2),
		"context_size": int(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "context_size") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "context_size") != null else 0),
		"summary_timeout": float(SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "summary_timeout") if SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "summary_timeout") != null else 30.0),
		"tool_memory_manager": {
			"enabled": bool(SingletonObject.get_config_file_value("ToolMemoryManager", "enabled") if SingletonObject.get_config_file_value("ToolMemoryManager", "enabled") != null else false),
			"dehydrate_after_n_rounds": int(SingletonObject.get_config_file_value("ToolMemoryManager", "dehydrate_after_n_rounds") if SingletonObject.get_config_file_value("ToolMemoryManager", "dehydrate_after_n_rounds") != null else 1),
			"max_floating_summary_chars": int(SingletonObject.get_config_file_value("ToolMemoryManager", "max_floating_summary_chars") if SingletonObject.get_config_file_value("ToolMemoryManager", "max_floating_summary_chars") != null else 2000),
			"drop_refs_after_n_rounds": int(SingletonObject.get_config_file_value("ToolMemoryManager", "drop_refs_after_n_rounds") if SingletonObject.get_config_file_value("ToolMemoryManager", "drop_refs_after_n_rounds") != null else -1),
			"max_tool_schema_count": int(SingletonObject.get_config_file_value("ToolMemoryManager", "max_tool_schema_count") if SingletonObject.get_config_file_value("ToolMemoryManager", "max_tool_schema_count") != null else 0),
			"max_index_entries": int(SingletonObject.get_config_file_value("ToolMemoryManager", "max_index_entries") if SingletonObject.get_config_file_value("ToolMemoryManager", "max_index_entries") != null else 50),
		},
	}


func _normalize_agent_context_provider_spec(value: Variant) -> Dictionary:
	if value is Dictionary:
		return value
	return {}


func _get_legacy_agent_context_provider_spec(prefix: String) -> Dictionary:
	var model_id_value = SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "%s_model_id" % prefix)
	if model_id_value != null:
		return {
			"kind": "builtin" if int(model_id_value) < SingletonObject.DYNAMIC_MODEL_ID_BASE else "dynamic",
			"model_id": int(model_id_value),
		}
	var provider_value = SingletonObject.get_config_file_value(AGENT_CONTEXT_SECTION, "%s_provider" % prefix)
	if provider_value == null:
		return {}
	var provider_id := int(provider_value)
	match provider_id:
		SingletonObject.API_PROVIDER.OPENAI:
			return {"kind": "builtin", "model_id": SingletonObject.API_MODEL_PROVIDERS.GPT_STANDARD}
		SingletonObject.API_PROVIDER.ANTHROPIC:
			return {"kind": "provider_only", "provider": "anthropic"}
		SingletonObject.API_PROVIDER.GOOGLE:
			return {"kind": "builtin", "model_id": SingletonObject.API_MODEL_PROVIDERS.GEMINI_FLASH}
		SingletonObject.API_PROVIDER.LOCAL:
			return {"kind": "builtin", "model_id": SingletonObject.API_MODEL_PROVIDERS.NEMOTRON_NANO}
	return {}


func is_agent_context_summary_configured() -> bool:
	var cfg := get_agent_context_summary_config()
	return not (cfg.get("primary_provider", {}) as Dictionary).is_empty() \
		and not str(cfg.get("system_prompt", "")).is_empty()

#endregion Agent Context Tab


#region Preference Tabs

var _settings_tab_loading: bool = false

## Build the Preferences tabs from the settings store. Scopes are grouped by their
## declared tab (so several settings groups can share one tab); within a tab each
## group renders an optional section header followed by its fields. All reads and
## writes flow through the store.
func _create_preference_tabs() -> void:
	var tab_container = get_node("MarginContainer/VBoxContainer/TabContainer")
	if not tab_container:
		return

	var store = SingletonObject.plugin_settings_store
	if store == null:
		return

	# Group scopes by tab, preserving first-seen order.
	var tab_order: Array[String] = []
	var groups_by_tab: Dictionary = {}
	for scope in store.list_scopes():
		var listing: Dictionary = store.list_settings(scope)
		if not listing.get("success", false):
			continue
		var fields: Array = listing.get("fields", [])
		if fields.is_empty():
			continue
		var tab_name := str(listing.get("tab", scope))
		if not groups_by_tab.has(tab_name):
			groups_by_tab[tab_name] = []
			tab_order.append(tab_name)
		groups_by_tab[tab_name].append({
			"scope": scope,
			"section": str(listing.get("section", "")),
			"fields": fields,
		})

	_settings_tab_loading = true
	for tab_name in tab_order:
		_build_preference_tab(tab_container, tab_name, groups_by_tab[tab_name])
	_settings_tab_loading = false


## Build one named tab holding its settings groups, each an optional section
## header followed by labeled field rows.
func _build_preference_tab(tab_container, tab_name: String, groups: Array) -> void:
	var tab := VBoxContainer.new()
	tab.name = tab_name

	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_top", 8)
	margin.add_theme_constant_override("margin_bottom", 8)
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tab.add_child(margin)

	var scroll := ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var vbox := VBoxContainer.new()
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_theme_constant_override("separation", 8)
	scroll.add_child(vbox)

	var first := true
	for group in groups:
		if not first:
			vbox.add_child(HSeparator.new())
		first = false
		var section_name := str(group.get("section", ""))
		if not section_name.is_empty():
			var header := Label.new()
			header.text = section_name
			header.add_theme_font_size_override("font_size", 16)
			vbox.add_child(header)
		var field_widgets: Dictionary = {}
		for field in group.get("fields", []):
			if field is Dictionary:
				_add_setting_field(vbox, str(group.get("scope", "")), field, "_settings_tab_loading", field_widgets)

	tab_container.add_child(tab)
	# Set the displayed title explicitly so an arbitrary provider name survives
	# any node-name sanitization.
	tab_container.set_tab_title(tab_container.get_tab_idx_from_control(tab), tab_name)


## Render one labeled settings row for a field and wire its change signal back
## through the store. The widget is chosen from field.type; the reentrancy guard
## named by loading_flag suppresses writes while initial values are applied.
func _add_setting_field(vbox: VBoxContainer, scope: String, field: Dictionary, loading_flag: String, field_widgets: Dictionary = {}) -> void:
	var store = SingletonObject.plugin_settings_store
	if store == null:
		return
	var key := str(field.get("key", ""))
	var type := str(field.get("type", "string"))
	var label_text := str(field.get("label", key))
	var value: Variant = field.get("value", field.get("default", null))

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	vbox.add_child(row)

	var lbl := Label.new()
	lbl.text = label_text
	lbl.custom_minimum_size = Vector2(160, 0)
	row.add_child(lbl)

	match type:
		"string":
			var line := LineEdit.new()
			line.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(line)
			line.text = str(value) if value != null else ""
			# Save on Enter and on focus-exit, so a typed value isn't lost by
			# clicking away (consistent with the multiline field below).
			var save_line := func() -> void:
				if get(loading_flag):
					return
				store.set_value(scope, key, line.text)
			line.text_submitted.connect(func(_text: String) -> void: save_line.call())
			line.focus_exited.connect(save_line)
		"multiline":
			var edit := TextEdit.new()
			edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			edit.custom_minimum_size.y = 90
			edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
			row.add_child(edit)
			edit.text = str(value) if value != null else ""
			edit.focus_exited.connect(func() -> void:
				if get(loading_flag):
					return
				store.set_value(scope, key, edit.text)
			)
		"enum":
			var option := OptionButton.new()
			option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(option)
			var options: Array = field.get("options", [])
			for opt in options:
				option.add_item(str(opt))
			for i in range(option.item_count):
				if option.get_item_text(i) == str(value):
					option.selected = i
					break
			option.item_selected.connect(func(idx: int) -> void:
				if get(loading_flag):
					return
				store.set_value(scope, key, option.get_item_text(idx))
			)
		"bool":
			var check := CheckButton.new()
			check.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(check)
			check.button_pressed = bool(value)
			check.toggled.connect(func(pressed: bool) -> void:
				if get(loading_flag):
					return
				store.set_value(scope, key, pressed)
			)
		"number":
			var spin := SpinBox.new()
			spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			spin.min_value = -1000000.0
			spin.max_value = 1000000.0
			spin.step = 1.0
			spin.allow_greater = true
			spin.allow_lesser = true
			row.add_child(spin)
			spin.value = float(value) if value != null else 0.0
			spin.value_changed.connect(func(val: float) -> void:
				if get(loading_flag):
					return
				store.set_value(scope, key, val)
			)
		"provider":
			var prov := OptionButton.new()
			prov.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(prov)
			field_widgets[key] = prov
			_populate_provider_options(prov, str(value) if value != null else "")
			prov.item_selected.connect(func(idx: int) -> void:
				if get(loading_flag):
					return
				store.set_value(scope, key, str(prov.get_item_metadata(idx)))
			)
		"model":
			var model_opt := OptionButton.new()
			model_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(model_opt)
			field_widgets[key] = model_opt
			var prov_widget = field_widgets.get(str(field.get("provider_key", "")), null)
			var cur_provider := ""
			if prov_widget != null and prov_widget.selected >= 0:
				cur_provider = str(prov_widget.get_item_metadata(prov_widget.selected))
			_populate_model_options(model_opt, cur_provider, str(value) if value != null else "")
			model_opt.item_selected.connect(func(idx: int) -> void:
				if get(loading_flag):
					return
				var meta = model_opt.get_item_metadata(idx)
				if meta != null and str(meta) != "":
					store.set_value(scope, key, str(meta))
			)
			# When the provider field changes, repopulate models and persist the
			# new selection so the stored model stays valid for the chosen provider.
			if prov_widget != null:
				prov_widget.item_selected.connect(func(_pidx: int) -> void:
					var pk := ""
					if prov_widget.selected >= 0:
						pk = str(prov_widget.get_item_metadata(prov_widget.selected))
					_populate_model_options(model_opt, pk, "")
					if get(loading_flag):
						return
					var meta = model_opt.get_item_metadata(model_opt.selected) if model_opt.selected >= 0 else null
					if meta != null and str(meta) != "":
						store.set_value(scope, key, str(meta))
				)
		_:
			var unknown := Label.new()
			unknown.text = "(unsupported type '%s')" % type
			unknown.modulate.a = 0.5
			row.add_child(unknown)

	var help_text := str(field.get("help", ""))
	if not help_text.is_empty():
		var help_lbl := Label.new()
		help_lbl.text = help_text
		help_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		help_lbl.add_theme_font_size_override("font_size", 11)
		help_lbl.modulate.a = 0.6
		vbox.add_child(help_lbl)


## Fill a provider OptionButton from the brokered catalog; item metadata = key.
func _populate_provider_options(opt: OptionButton, current_key: String) -> void:
	opt.clear()
	var providers: Array = SingletonObject.list_enabled_providers()
	if providers.is_empty():
		opt.add_item("(no providers enabled)")
		opt.set_item_disabled(0, true)
		return
	var sel := 0
	for i in providers.size():
		var p: Dictionary = providers[i]
		opt.add_item(str(p.get("display", p.get("key", ""))))
		opt.set_item_metadata(i, str(p.get("key", "")))
		if str(p.get("key", "")) == current_key:
			sel = i
	opt.selected = sel


## Fill a model OptionButton from the brokered catalog for a provider key;
## item metadata = model_name.
func _populate_model_options(opt: OptionButton, provider_key: String, current_model: String) -> void:
	opt.clear()
	var models: Array = SingletonObject.list_enabled_models(provider_key) if not provider_key.is_empty() else []
	if models.is_empty():
		opt.add_item("(no models)")
		opt.set_item_disabled(0, true)
		return
	var sel := 0
	for i in models.size():
		var m: Dictionary = models[i]
		opt.add_item(str(m.get("display", m.get("model_name", ""))))
		opt.set_item_metadata(i, str(m.get("model_name", "")))
		if str(m.get("model_name", "")) == current_model:
			sel = i
	opt.selected = sel

#endregion Preference Tabs


func _refresh_voice_devices() -> void:
	var devices: PluginAudioDevices = SingletonObject.plugin_audio_devices
	if devices == null:
		return
	_refresh_voice_direction(devices, "input", _voice_input_devices, devices.selected_input())
	_refresh_voice_direction(devices, "output", _voice_output_devices, devices.selected_output())
	_refresh_voice_direction(devices, "input", microphones, devices.selected_input())
	_refresh_voice_direction(devices, "output", output_device_button, devices.selected_output())


func _refresh_voice_direction(devices: PluginAudioDevices, direction: String, option: OptionButton, selected: String) -> void:
	if not is_instance_valid(option):
		return
	option.clear()
	var selected_index: int = -1
	for device: Dictionary in devices.devices(direction):
		var index: int = option.item_count
		var available: bool = device.available
		option.add_item(str(device.label) + (" (unreachable)" if not available else ""))
		option.set_item_metadata(index, str(device.id))
		if str(device.id) == selected:
			selected_index = index
	if selected_index < 0:
		selected_index = option.item_count
		option.add_item(selected + " (unavailable)")
		option.set_item_metadata(selected_index, selected)
	option.select(selected_index)

func _select_voice_device(index: int, direction: String, option: OptionButton) -> void:
	var devices: PluginAudioDevices = SingletonObject.plugin_audio_devices
	if devices == null:
		return
	var result: Dictionary = devices.select(direction, str(option.get_item_metadata(index)))
	if not result.success:
		SingletonObject.create_toast_notification(str(result.error_message), ToastNotification.Type.ERROR)

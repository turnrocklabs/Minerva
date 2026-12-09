class_name AgentManagerWindow
extends Window
## Window for managing agent definitions or triggers.

enum ManagerMode { AGENTS, TRIGGERS }

#region Agent Tab Controls
var agent_list: ItemList
var agent_name_edit: LineEdit
var agent_provider_dropdown: OptionButton
var agent_model_dropdown: OptionButton
var agent_system_prompt_edit: TextEdit
var agent_temp_spin: SpinBox
var agent_top_p_spin: SpinBox
var agent_freq_penalty_spin: SpinBox
var agent_pres_penalty_spin: SpinBox
var agent_max_rounds_spin: SpinBox
var agent_tools_all_check: CheckButton
var agent_tools_container: VBoxContainer
var agent_tool_add_edit: LineEdit
var agent_memory_tab_edit: LineEdit
var agent_drawer_tab_edit: LineEdit
var agent_new_btn: Button
var agent_save_btn: Button
var agent_delete_btn: Button
var agent_test_btn: Button
var agent_instance_btn: Button
#endregion

#region Trigger Tab Controls
var trigger_list: ItemList
var trigger_name_edit: LineEdit
var trigger_agent_option: OptionButton
var trigger_destination_option: OptionButton
var trigger_delivery_label: Label
## Terminal id -> the harness the destination picker showed for it.
var _listed_harness: Dictionary = {}
var trigger_type_option: OptionButton
var trigger_interval_spin: SpinBox
var trigger_event_option: OptionButton
var trigger_action_type_option: OptionButton
var trigger_watched_label: Label
var trigger_watched_container: VBoxContainer
var trigger_message_edit: TextEdit
var trigger_batch_params_edit: TextEdit
var trigger_batch_label_edit: LineEdit
var trigger_chain_option: OptionButton
var trigger_enabled_check: CheckButton
var trigger_new_btn: Button
var trigger_save_btn: Button
var trigger_delete_btn: Button
## Schedule controls
var trigger_schedule_type_option: OptionButton
var trigger_schedule_time_hour: SpinBox
var trigger_schedule_time_min: SpinBox
var trigger_schedule_days_container: HBoxContainer
var trigger_schedule_day_of_month: SpinBox
var trigger_schedule_month: SpinBox
var trigger_fire_if_missed_check: CheckButton
var trigger_schedule_preview: Label
var trigger_last_fired_label: Label
## Labels that need visibility toggling
var trigger_interval_label: Label
var trigger_schedule_type_label: Label
var trigger_schedule_time_label: Label
var trigger_schedule_days_label: Label
var trigger_schedule_day_of_month_label: Label
var trigger_schedule_month_label: Label
## Docket poll controls
var trigger_docket_project_edit: LineEdit
var trigger_docket_filter_tags_edit: LineEdit
var trigger_docket_filter_parent_edit: LineEdit
var trigger_docket_filter_item_ids_edit: LineEdit
var trigger_docket_filter_types_edit: LineEdit
var trigger_docket_poll_interval_spin: SpinBox
var trigger_docket_wake_check: CheckButton
var trigger_docket_container: VBoxContainer
## Hook controls
var trigger_hook_container: VBoxContainer
var trigger_hook_fire_probability_spin: SpinBox
var trigger_hook_tool_pattern_edit: LineEdit
var trigger_hook_route_table_edit: TextEdit
var trigger_hook_route_table_label: Label
var trigger_hook_pending_label: Label
#endregion

var _selected_agent_idx: int = -1
var _selected_trigger_idx: int = -1
var _manager_mode: ManagerMode = ManagerMode.AGENTS

## Mapping from model dropdown index to model enum id (changes when provider changes)
var _model_id_map: Array[int] = []
## For Core models: parallel array of [Service, Action] pairs (same indices as _model_id_map)
var _core_model_map: Array = []


func _init(manager_mode: ManagerMode = ManagerMode.AGENTS):
	_manager_mode = manager_mode
	title = "Agent Manager" if _manager_mode == ManagerMode.AGENTS else "Trigger Manager"
	size = Vector2i(720, 520)
	min_size = Vector2i(560, 400)
	transient = true
	exclusive = false
	wrap_controls = true
	close_requested.connect(hide)


func _ready() -> void:
	content_scale_factor = get_tree().root.content_scale_factor
	_build_ui()
	ModelResolver.watch_core_changes(_refresh_core_models)
	SingletonObject.provider_enabled_changed.connect(_refresh_core_models.unbind(2))
	if _manager_mode == ManagerMode.AGENTS:
		_refresh_agent_list()
	else:
		_refresh_trigger_list()


func _build_ui() -> void:
	var panel = PanelContainer.new()
	panel.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(panel)

	var margin = MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 10)
	margin.add_theme_constant_override("margin_right", 10)
	margin.add_theme_constant_override("margin_top", 10)
	margin.add_theme_constant_override("margin_bottom", 10)
	panel.add_child(margin)

	var tabs = TabContainer.new()
	tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	if _manager_mode == ManagerMode.AGENTS:
		margin.add_child(_build_agents_tab())
	else:
		margin.add_child(_build_triggers_tab())


#region Agents Tab

func _build_agents_tab() -> Control:
	var hsplit = HSplitContainer.new()
	hsplit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hsplit.size_flags_vertical = Control.SIZE_EXPAND_FILL

	# Left: Agent list
	var left_vbox = VBoxContainer.new()
	left_vbox.custom_minimum_size = Vector2(180, 0)
	left_vbox.size_flags_vertical = Control.SIZE_EXPAND_FILL

	var list_label = Label.new()
	list_label.text = "Agent Definitions"
	left_vbox.add_child(list_label)

	agent_list = ItemList.new()
	agent_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	agent_list.item_selected.connect(_on_agent_selected)
	left_vbox.add_child(agent_list)

	hsplit.add_child(left_vbox)

	# Right: Editor panel (scrollable)
	var scroll = ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED

	var right_vbox = VBoxContainer.new()
	right_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_theme_constant_override("separation", 6)

	# Name
	right_vbox.add_child(_label("Name:"))
	agent_name_edit = LineEdit.new()
	agent_name_edit.placeholder_text = "Agent name"
	agent_name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(agent_name_edit)

	# Provider dropdown
	right_vbox.add_child(_label("Provider:"))
	agent_provider_dropdown = OptionButton.new()
	agent_provider_dropdown.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	agent_provider_dropdown.item_selected.connect(_on_provider_selected)
	_populate_provider_dropdown()
	right_vbox.add_child(agent_provider_dropdown)

	# Model dropdown (populated when provider changes)
	right_vbox.add_child(_label("Model:"))
	agent_model_dropdown = OptionButton.new()
	agent_model_dropdown.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(agent_model_dropdown)

	# Populate models for initially selected provider
	if agent_provider_dropdown.item_count > 0:
		_on_provider_selected(0)

	# System Prompt
	right_vbox.add_child(_label("System Prompt:"))
	agent_system_prompt_edit = TextEdit.new()
	agent_system_prompt_edit.custom_minimum_size = Vector2(0, 120)
	agent_system_prompt_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	agent_system_prompt_edit.placeholder_text = "Instructions for the agent..."
	right_vbox.add_child(agent_system_prompt_edit)

	# Parameters in a grid
	var params_grid = GridContainer.new()
	params_grid.columns = 4
	params_grid.add_theme_constant_override("h_separation", 10)

	params_grid.add_child(_label("Temp:"))
	agent_temp_spin = _spin(0.0, 2.0, 1.0, 0.1)
	params_grid.add_child(agent_temp_spin)

	params_grid.add_child(_label("Top P:"))
	agent_top_p_spin = _spin(0.0, 1.0, 1.0, 0.05)
	params_grid.add_child(agent_top_p_spin)

	params_grid.add_child(_label("Freq Pen:"))
	agent_freq_penalty_spin = _spin(-2.0, 2.0, 0.0, 0.1)
	params_grid.add_child(agent_freq_penalty_spin)

	params_grid.add_child(_label("Pres Pen:"))
	agent_pres_penalty_spin = _spin(-2.0, 2.0, 0.0, 0.1)
	params_grid.add_child(agent_pres_penalty_spin)

	params_grid.add_child(_label("Max Rounds:"))
	agent_max_rounds_spin = _spin(1, 50, 10, 1)
	params_grid.add_child(agent_max_rounds_spin)

	right_vbox.add_child(params_grid)

	# Tools section
	right_vbox.add_child(_label("Tools:"))
	agent_tools_all_check = CheckButton.new()
	agent_tools_all_check.text = "Allow all tools"
	agent_tools_all_check.button_pressed = true
	agent_tools_all_check.toggled.connect(_on_tools_all_toggled)
	right_vbox.add_child(agent_tools_all_check)

	var tools_btn_hbox = HBoxContainer.new()
	tools_btn_hbox.add_theme_constant_override("separation", 4)
	var select_all_btn = Button.new()
	select_all_btn.text = "Select All"
	select_all_btn.pressed.connect(_on_tools_select_all)
	tools_btn_hbox.add_child(select_all_btn)
	var select_none_btn = Button.new()
	select_none_btn.text = "Select None"
	select_none_btn.pressed.connect(_on_tools_select_none)
	tools_btn_hbox.add_child(select_none_btn)
	right_vbox.add_child(tools_btn_hbox)

	agent_tools_container = VBoxContainer.new()
	right_vbox.add_child(agent_tools_container)

	# Manual tool entry
	var tool_add_hbox = HBoxContainer.new()
	tool_add_hbox.add_theme_constant_override("separation", 4)
	agent_tool_add_edit = LineEdit.new()
	agent_tool_add_edit.placeholder_text = "Tool name to add..."
	agent_tool_add_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	tool_add_hbox.add_child(agent_tool_add_edit)
	var tool_add_btn = Button.new()
	tool_add_btn.text = "Add"
	tool_add_btn.pressed.connect(_on_add_tool_pressed)
	tool_add_hbox.add_child(tool_add_btn)
	right_vbox.add_child(tool_add_hbox)

	# Memory tabs
	right_vbox.add_child(_label("Memory Tab (project notes):"))
	agent_memory_tab_edit = LineEdit.new()
	agent_memory_tab_edit.placeholder_text = "Leave empty for no project memory tab"
	agent_memory_tab_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(agent_memory_tab_edit)

	right_vbox.add_child(_label("Memory Tab (drawer notes):"))
	agent_drawer_tab_edit = LineEdit.new()
	agent_drawer_tab_edit.placeholder_text = "Leave empty for no drawer memory tab"
	agent_drawer_tab_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(agent_drawer_tab_edit)

	# Buttons
	var btn_hbox = HBoxContainer.new()
	btn_hbox.add_theme_constant_override("separation", 8)

	agent_new_btn = Button.new()
	agent_new_btn.text = "New"
	agent_new_btn.pressed.connect(_on_agent_new)
	btn_hbox.add_child(agent_new_btn)

	agent_save_btn = Button.new()
	agent_save_btn.text = "Save"
	agent_save_btn.pressed.connect(_on_agent_save)
	btn_hbox.add_child(agent_save_btn)

	agent_delete_btn = Button.new()
	agent_delete_btn.text = "Delete"
	agent_delete_btn.pressed.connect(_on_agent_delete)
	btn_hbox.add_child(agent_delete_btn)

	var spacer = Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	btn_hbox.add_child(spacer)

	agent_instance_btn = Button.new()
	agent_instance_btn.text = "Instance"
	agent_instance_btn.pressed.connect(_on_agent_instance)
	btn_hbox.add_child(agent_instance_btn)

	agent_test_btn = Button.new()
	agent_test_btn.text = "Test Spawn"
	agent_test_btn.pressed.connect(_on_agent_test_spawn)
	btn_hbox.add_child(agent_test_btn)

	right_vbox.add_child(btn_hbox)

	scroll.add_child(right_vbox)
	hsplit.add_child(scroll)

	return hsplit

#endregion Agents Tab


#region Triggers Tab

func _build_triggers_tab() -> Control:
	var hsplit = HSplitContainer.new()
	hsplit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hsplit.size_flags_vertical = Control.SIZE_EXPAND_FILL

	# Left: Trigger list
	var left_vbox = VBoxContainer.new()
	left_vbox.custom_minimum_size = Vector2(200, 0)
	left_vbox.size_flags_vertical = Control.SIZE_EXPAND_FILL

	var list_label = Label.new()
	list_label.text = "Triggers"
	left_vbox.add_child(list_label)

	trigger_list = ItemList.new()
	trigger_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	trigger_list.item_selected.connect(_on_trigger_selected)
	left_vbox.add_child(trigger_list)

	hsplit.add_child(left_vbox)

	# Right: Scrollable editor panel
	var scroll = ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED

	var right_vbox = VBoxContainer.new()
	right_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_theme_constant_override("separation", 6)

	# Trigger name
	right_vbox.add_child(_label("Name:"))
	trigger_name_edit = LineEdit.new()
	trigger_name_edit.placeholder_text = "e.g. LLM Tweet Scanner"
	trigger_name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(trigger_name_edit)

	# Agent selection
	right_vbox.add_child(_label("Agent:"))
	trigger_agent_option = OptionButton.new()
	trigger_agent_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(trigger_agent_option)

	# Destination: the agent above, or an existing harness session.
	right_vbox.add_child(_label("Deliver to:"))
	trigger_destination_option = OptionButton.new()
	trigger_destination_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(trigger_destination_option)
	trigger_delivery_label = Label.new()
	trigger_delivery_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	right_vbox.add_child(trigger_delivery_label)

	# Trigger type
	right_vbox.add_child(_label("Trigger Type:"))
	trigger_type_option = OptionButton.new()
	trigger_type_option.add_item("Event", TriggerDefinition.TriggerType.EVENT)
	trigger_type_option.add_item("Time", TriggerDefinition.TriggerType.TIME)
	trigger_type_option.add_item("Timer", TriggerDefinition.TriggerType.TIMER)
	trigger_type_option.add_item("Docket Poll", TriggerDefinition.TriggerType.DOCKET_POLL)
	trigger_type_option.item_selected.connect(_on_trigger_type_changed)
	right_vbox.add_child(trigger_type_option)

	# Schedule type (shown only when trigger_type == TIME)
	trigger_schedule_type_label = _label("Recurrence:")
	right_vbox.add_child(trigger_schedule_type_label)
	trigger_schedule_type_option = OptionButton.new()
	trigger_schedule_type_option.item_selected.connect(_on_schedule_type_changed)
	right_vbox.add_child(trigger_schedule_type_option)

	# Timer interval (visible only for INTERVAL schedule)
	trigger_interval_label = _label("Interval (seconds):")
	right_vbox.add_child(trigger_interval_label)
	trigger_interval_spin = _spin(5, 86400, 300, 10)
	right_vbox.add_child(trigger_interval_spin)

	# Time picker (visible for TIME triggers, local time)
	trigger_schedule_time_label = _label("Time (local, 24h):")
	right_vbox.add_child(trigger_schedule_time_label)
	var time_hbox := HBoxContainer.new()
	time_hbox.add_theme_constant_override("separation", 4)
	trigger_schedule_time_hour = _spin(0, 23, 9, 1)
	trigger_schedule_time_hour.suffix = "h"
	trigger_schedule_time_hour.value_changed.connect(func(_v): _update_schedule_preview())
	time_hbox.add_child(trigger_schedule_time_hour)
	trigger_schedule_time_min = _spin(0, 59, 0, 5)
	trigger_schedule_time_min.suffix = "m"
	trigger_schedule_time_min.value_changed.connect(func(_v): _update_schedule_preview())
	time_hbox.add_child(trigger_schedule_time_min)
	right_vbox.add_child(time_hbox)

	# Day-of-week checkboxes (visible for WEEKLY)
	trigger_schedule_days_label = _label("Days:")
	right_vbox.add_child(trigger_schedule_days_label)
	trigger_schedule_days_container = HBoxContainer.new()
	trigger_schedule_days_container.add_theme_constant_override("separation", 2)
	var day_names := ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
	for i in day_names.size():
		var cb := CheckButton.new()
		cb.text = day_names[i]
		cb.set_meta("day_index", i)
		cb.toggled.connect(func(_on): _update_schedule_preview())
		trigger_schedule_days_container.add_child(cb)
	right_vbox.add_child(trigger_schedule_days_container)

	# Day-of-month picker (visible for MONTHLY/YEARLY)
	trigger_schedule_day_of_month_label = _label("Day of Month:")
	right_vbox.add_child(trigger_schedule_day_of_month_label)
	trigger_schedule_day_of_month = _spin(1, 31, 1, 1)
	trigger_schedule_day_of_month.value_changed.connect(func(_v): _update_schedule_preview())
	right_vbox.add_child(trigger_schedule_day_of_month)

	# Month picker (visible for YEARLY)
	trigger_schedule_month_label = _label("Month:")
	right_vbox.add_child(trigger_schedule_month_label)
	trigger_schedule_month = _spin(1, 12, 1, 1)
	trigger_schedule_month.value_changed.connect(func(_v): _update_schedule_preview())
	right_vbox.add_child(trigger_schedule_month)

	# Fire if missed
	trigger_fire_if_missed_check = CheckButton.new()
	trigger_fire_if_missed_check.text = "Run on startup if missed"
	trigger_fire_if_missed_check.button_pressed = true
	right_vbox.add_child(trigger_fire_if_missed_check)

	# Schedule preview
	trigger_schedule_preview = Label.new()
	trigger_schedule_preview.add_theme_font_size_override("font_size", 12)
	trigger_schedule_preview.add_theme_color_override("font_color", Color(0.6, 0.8, 1.0))
	right_vbox.add_child(trigger_schedule_preview)

	# Last fired
	trigger_last_fired_label = Label.new()
	trigger_last_fired_label.add_theme_font_size_override("font_size", 11)
	trigger_last_fired_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	right_vbox.add_child(trigger_last_fired_label)

	# Docket poll controls (shown only when trigger_type == DOCKET_POLL)
	trigger_docket_container = VBoxContainer.new()
	trigger_docket_container.add_theme_constant_override("separation", 6)
	var docket_project_label = _label("Docket Project:")
	trigger_docket_container.add_child(docket_project_label)
	trigger_docket_project_edit = LineEdit.new()
	trigger_docket_project_edit.placeholder_text = "e.g. MyProject"
	trigger_docket_project_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_docket_container.add_child(trigger_docket_project_edit)
	trigger_docket_container.add_child(_label("Parent Item ID (optional):"))
	trigger_docket_filter_parent_edit = LineEdit.new()
	trigger_docket_filter_parent_edit.placeholder_text = "e.g. project:item-id"
	trigger_docket_filter_parent_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_docket_container.add_child(trigger_docket_filter_parent_edit)
	trigger_docket_container.add_child(_label("Watch Item IDs (optional, comma-separated):"))
	trigger_docket_filter_item_ids_edit = LineEdit.new()
	trigger_docket_filter_item_ids_edit.placeholder_text = "e.g. DKT-0001, DKT-0002"
	trigger_docket_filter_item_ids_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_docket_container.add_child(trigger_docket_filter_item_ids_edit)
	trigger_docket_container.add_child(_label("Item Types (optional, comma-separated):"))
	trigger_docket_filter_types_edit = LineEdit.new()
	trigger_docket_filter_types_edit.placeholder_text = "e.g. work_item, bug"
	trigger_docket_filter_types_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_docket_container.add_child(trigger_docket_filter_types_edit)
	var docket_tags_label = _label("Tags (optional, comma-separated):")
	trigger_docket_container.add_child(docket_tags_label)
	trigger_docket_filter_tags_edit = LineEdit.new()
	trigger_docket_filter_tags_edit.placeholder_text = "e.g. urgent, review"
	trigger_docket_filter_tags_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_docket_container.add_child(trigger_docket_filter_tags_edit)
	trigger_docket_wake_check = CheckButton.new()
	trigger_docket_wake_check.text = "Wake the sessions each item is assigned or directed to"
	trigger_docket_wake_check.tooltip_text = "Instead of an agent or destination: notify every registered session whose identity or role is the item's assigned_to or directed_to. A control:* tag change is sent at once."
	trigger_docket_container.add_child(trigger_docket_wake_check)
	var docket_interval_label = _label("Wake-up window (s):")
	trigger_docket_container.add_child(docket_interval_label)
	trigger_docket_poll_interval_spin = _spin(30, 3600, 60, 10)
	trigger_docket_container.add_child(trigger_docket_poll_interval_spin)
	right_vbox.add_child(trigger_docket_container)

	# Hook controls (shown only when trigger_type == EVENT and event_type is MCP_TOOL_*)
	trigger_hook_container = VBoxContainer.new()
	trigger_hook_container.add_theme_constant_override("separation", 6)
	trigger_hook_container.add_child(_label("Fire Probability (0.0-1.0):"))
	trigger_hook_fire_probability_spin = _spin(0.0, 1.0, 1.0, 0.05)
	trigger_hook_fire_probability_spin.allow_greater = false
	trigger_hook_fire_probability_spin.allow_lesser = false
	trigger_hook_container.add_child(trigger_hook_fire_probability_spin)
	trigger_hook_container.add_child(_label("Tool Name Pattern (regex, optional):"))
	trigger_hook_tool_pattern_edit = LineEdit.new()
	trigger_hook_tool_pattern_edit.placeholder_text = "e.g. minerva_file_.*"
	trigger_hook_tool_pattern_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_hook_container.add_child(trigger_hook_tool_pattern_edit)
	trigger_hook_route_table_label = _label("Route Table (JSON, for About To Execute):")
	trigger_hook_container.add_child(trigger_hook_route_table_label)
	trigger_hook_route_table_edit = TextEdit.new()
	trigger_hook_route_table_edit.custom_minimum_size = Vector2(0, 80)
	trigger_hook_route_table_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_hook_route_table_edit.placeholder_text = "[[\"tool_regex\", \"arg_name\", \"arg_match\", \"hint\"], ...]"
	trigger_hook_container.add_child(trigger_hook_route_table_edit)
	trigger_hook_pending_label = Label.new()
	trigger_hook_pending_label.text = "\u23f3 Pending human approval"
	trigger_hook_pending_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.0))
	trigger_hook_pending_label.visible = false
	trigger_hook_container.add_child(trigger_hook_pending_label)
	trigger_hook_container.visible = false
	right_vbox.add_child(trigger_hook_container)

	# Event type
	right_vbox.add_child(_label("Event Type:"))
	trigger_event_option = OptionButton.new()
	trigger_event_option.add_item("Note Created", TriggerDefinition.EventType.NOTE_CREATED)
	trigger_event_option.add_item("Note Changed", TriggerDefinition.EventType.NOTE_CHANGED)
	trigger_event_option.add_item("Chat Completed", TriggerDefinition.EventType.CHAT_COMPLETED)
	trigger_event_option.add_item("MCP Tool Executed", TriggerDefinition.EventType.MCP_TOOL_EXECUTED)
	trigger_event_option.add_item("MCP Tool About To Execute", TriggerDefinition.EventType.MCP_TOOL_ABOUT_TO_EXECUTE)
	trigger_event_option.item_selected.connect(_on_event_type_changed)
	right_vbox.add_child(trigger_event_option)

	# Action type (Spawn New vs Message Existing)
	right_vbox.add_child(_label("Action:"))
	trigger_action_type_option = OptionButton.new()
	trigger_action_type_option.add_item("Spawn New Chat", TriggerDefinition.ActionType.SPAWN_NEW)
	trigger_action_type_option.add_item("Message Existing Chat", TriggerDefinition.ActionType.MESSAGE_EXISTING)
	trigger_action_type_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(trigger_action_type_option)

	# Watched agents (visible only for CHAT_COMPLETED)
	trigger_watched_label = _label("Watch Agents (filter):")
	right_vbox.add_child(trigger_watched_label)
	trigger_watched_container = VBoxContainer.new()
	right_vbox.add_child(trigger_watched_container)

	# Initial message
	right_vbox.add_child(_label("Initial Message:"))
	trigger_message_edit = TextEdit.new()
	trigger_message_edit.custom_minimum_size = Vector2(0, 80)
	trigger_message_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_message_edit.placeholder_text = "Message sent when trigger fires.\nVars: {agent_name}, {last_response}, {history_name}, {param}, {batch_index}, {batch_total}"
	right_vbox.add_child(trigger_message_edit)

	# Batch parameters
	right_vbox.add_child(_label("Batch Parameters (one per line):"))
	trigger_batch_params_edit = TextEdit.new()
	trigger_batch_params_edit.custom_minimum_size = Vector2(0, 60)
	trigger_batch_params_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trigger_batch_params_edit.placeholder_text = "AAPL\nMSFT\nGOOGL\n(leave empty for single fire)"
	right_vbox.add_child(trigger_batch_params_edit)

	# Parameter label
	right_vbox.add_child(_label("Parameter Label (optional):"))
	trigger_batch_label_edit = LineEdit.new()
	trigger_batch_label_edit.placeholder_text = "e.g. Ticker Symbols"
	trigger_batch_label_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(trigger_batch_label_edit)

	# Chain to trigger
	right_vbox.add_child(_label("Chain To (after completion):"))
	trigger_chain_option = OptionButton.new()
	trigger_chain_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(trigger_chain_option)

	# Enabled toggle
	trigger_enabled_check = CheckButton.new()
	trigger_enabled_check.text = "Enabled"
	right_vbox.add_child(trigger_enabled_check)

	# Buttons
	var btn_hbox = HBoxContainer.new()
	btn_hbox.add_theme_constant_override("separation", 8)

	trigger_new_btn = Button.new()
	trigger_new_btn.text = "New"
	trigger_new_btn.pressed.connect(_on_trigger_new)
	btn_hbox.add_child(trigger_new_btn)

	trigger_save_btn = Button.new()
	trigger_save_btn.text = "Save"
	trigger_save_btn.pressed.connect(_on_trigger_save)
	btn_hbox.add_child(trigger_save_btn)

	trigger_delete_btn = Button.new()
	trigger_delete_btn.text = "Delete"
	trigger_delete_btn.pressed.connect(_on_trigger_delete)
	btn_hbox.add_child(trigger_delete_btn)

	right_vbox.add_child(btn_hbox)

	# Push remaining space down
	var bottom_spacer = Control.new()
	bottom_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	right_vbox.add_child(bottom_spacer)

	scroll.add_child(right_vbox)
	hsplit.add_child(scroll)

	return hsplit

#endregion Triggers Tab


#region Helper Builders

func _label(text: String) -> Label:
	var lbl = Label.new()
	lbl.text = text
	return lbl


func _spin(min_val: float, max_val: float, default_val: float, step: float) -> SpinBox:
	var sb = SpinBox.new()
	sb.min_value = min_val
	sb.max_value = max_val
	sb.value = default_val
	sb.step = step
	sb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return sb


func _select_option_by_id(option: OptionButton, item_id: int) -> void:
	for i in option.item_count:
		if option.get_item_id(i) == item_id:
			option.select(i)
			return
	if option.item_count > 0:
		option.select(0)


func _populate_provider_dropdown() -> void:
	agent_provider_dropdown.clear()
	# Collect which API_PROVIDER values actually have models registered
	var seen_providers: Array[int] = []
	for model_key in SingletonObject.MODEL_TO_PROVIDER:
		if model_key == SingletonObject.API_MODEL_PROVIDERS.HUMAN:
			continue
		var prov: int = SingletonObject.MODEL_TO_PROVIDER[model_key]
		if prov not in seen_providers and SingletonObject.is_provider_enabled(prov):
			seen_providers.append(prov)

	for prov in seen_providers:
		var display = SingletonObject.PROVIDER_DISPLAY_NAMES.get(prov, "Provider %d" % prov)
		agent_provider_dropdown.add_item(display)
		agent_provider_dropdown.set_item_metadata(agent_provider_dropdown.item_count - 1, prov)


func _on_provider_selected(index: int) -> void:
	if index < 0 or index >= agent_provider_dropdown.item_count:
		return
	var selected_provider: int = agent_provider_dropdown.get_item_metadata(index)
	_populate_model_dropdown(selected_provider)


func _populate_model_dropdown(provider_id: int) -> void:
	agent_model_dropdown.clear()
	_model_id_map.clear()
	_core_model_map.clear()

	# Core/TurnRock: models are runtime-discovered Service/Action pairs
	if provider_id == SingletonObject.API_PROVIDER.TURNROCK:
		_populate_core_models()
		if agent_model_dropdown.item_count > 0:
			agent_model_dropdown.select(0)
		return

	for model in ModelResolver.catalog_models(SingletonObject.provider_key(provider_id)):
		if SingletonObject.is_model_enabled(int(model.id)):
			agent_model_dropdown.add_item(str(model.display))
			_model_id_map.append(int(model.id))

	if agent_model_dropdown.item_count > 0:
		agent_model_dropdown.select(0)


func _populate_core_models() -> void:
	for entry in CoreModelCatalog.list_models():
		agent_model_dropdown.add_item(entry.display)
		_model_id_map.append(SingletonObject.API_MODEL_PROVIDERS.TURNROCK)
		_core_model_map.append(entry.model_spec)


func _select_core_model(spec: Dictionary) -> void:
	for index in _core_model_map.size():
		if CoreModelCatalog.settings_key(_core_model_map[index]) == CoreModelCatalog.settings_key(spec):
			agent_model_dropdown.select(index)
			return
	var reason := CoreModelCatalog.resolve(spec)
	agent_model_dropdown.add_item("%s (unavailable)" % str(spec.get("action_name", "TurnRock")))
	var index := agent_model_dropdown.item_count - 1
	_core_model_map.append(spec.duplicate(true))
	_model_id_map.append(SingletonObject.API_MODEL_PROVIDERS.TURNROCK)
	agent_model_dropdown.set_item_disabled(index, true)
	agent_model_dropdown.set_item_tooltip(index, reason.get("error_message", "Model unavailable"))
	agent_model_dropdown.select(index)


func _refresh_core_models() -> void:
	if agent_provider_dropdown == null or agent_provider_dropdown.selected < 0 \
			or agent_provider_dropdown.get_item_metadata(agent_provider_dropdown.selected) != SingletonObject.API_PROVIDER.TURNROCK:
		return
	var index := agent_model_dropdown.selected
	var spec: Dictionary = _core_model_map[index] if index >= 0 and index < _core_model_map.size() else {}
	_populate_model_dropdown(SingletonObject.API_PROVIDER.TURNROCK)
	if not spec.is_empty():
		_select_core_model(spec)


## "The agent above", then every terminal with a harness in the foreground
## (metadata: its terminal id, resolved to a TriggerDestination on save), then
## `current` when the trigger already has a destination (metadata "keep"),
## marked when it is unavailable now.
func _populate_destination_options(current: TriggerDestination) -> void:
	trigger_destination_option.clear()
	trigger_destination_option.add_item("The agent above")
	trigger_destination_option.set_item_metadata(0, "")
	var terminals: Array = TriggerDestination.terminal_tools().list_terminals()
	_listed_harness.clear()
	for entry: Dictionary in terminals:
		if entry.get("alive", false) and not str(entry.get("harness", "")).is_empty():
			trigger_destination_option.add_item("%s@%s" % [entry.harness, entry.name])
			trigger_destination_option.set_item_metadata(trigger_destination_option.item_count - 1, str(entry.id))
			_listed_harness[str(entry.id)] = str(entry.harness)
	trigger_delivery_label.text = ""
	if current == null:
		return
	var available: Dictionary = current.availability(terminals)
	var text: String = "Current: %s" % current.label
	if not available.ok:
		text += " (unavailable: %s)" % available.reason
	trigger_destination_option.add_item(text)
	trigger_destination_option.set_item_metadata(trigger_destination_option.item_count - 1, "keep")
	trigger_destination_option.select(trigger_destination_option.item_count - 1)


func _populate_agent_options() -> void:
	trigger_agent_option.clear()
	var registry = SingletonObject.agent_registry
	if not registry:
		return
	for agent in registry.agents:
		trigger_agent_option.add_item(agent.name)
		trigger_agent_option.set_item_metadata(trigger_agent_option.item_count - 1, agent.id)


func _populate_tools_checkboxes(enabled_tools: Array[String]) -> void:
	# Clear existing checkboxes
	for child in agent_tools_container.get_children():
		child.queue_free()

	var is_all = enabled_tools.is_empty()
	agent_tools_all_check.button_pressed = is_all

	# Collect all known tool names: MCP tools + saved agent tools
	var known_tools: Array[String] = []

	var mcp = SingletonObject.mcp_manager
	if mcp:
		var tools = mcp.get_available_tools()
		for tool_def in tools:
			var tool_name: String = tool_def.name if tool_def is MCPToolDefinition else str(tool_def)
			if not tool_name.is_empty() and tool_name not in known_tools:
				known_tools.append(tool_name)

	# Include saved tool names not currently in MCP (e.g. from disconnected servers)
	for t in enabled_tools:
		if t not in known_tools:
			known_tools.append(t)

	if known_tools.is_empty():
		var lbl = Label.new()
		lbl.text = "(No tools discovered yet — add manually below)"
		agent_tools_container.add_child(lbl)
	else:
		for tool_name in known_tools:
			var cb = CheckBox.new()
			cb.text = tool_name
			cb.button_pressed = is_all or (tool_name in enabled_tools)
			agent_tools_container.add_child(cb)

	_update_tools_interactive(not is_all)


func _get_selected_tools() -> Array[String]:
	# "Allow all" means empty array (no restrictions)
	if agent_tools_all_check.button_pressed:
		return []

	var result: Array[String] = []
	for child in agent_tools_container.get_children():
		if child is CheckBox and child.button_pressed:
			result.append(child.text)
	return result


func _on_tools_all_toggled(toggled_on: bool) -> void:
	_update_tools_interactive(not toggled_on)


func _on_tools_select_all() -> void:
	if agent_tools_all_check.button_pressed:
		agent_tools_all_check.button_pressed = false
	for child in agent_tools_container.get_children():
		if child is CheckBox:
			child.button_pressed = true


func _on_tools_select_none() -> void:
	if agent_tools_all_check.button_pressed:
		agent_tools_all_check.button_pressed = false
	for child in agent_tools_container.get_children():
		if child is CheckBox:
			child.button_pressed = false


func _update_tools_interactive(interactive: bool) -> void:
	for child in agent_tools_container.get_children():
		if child is CheckBox:
			child.disabled = not interactive
	agent_tool_add_edit.editable = interactive


func _on_add_tool_pressed() -> void:
	var tool_name = agent_tool_add_edit.text.strip_edges()
	if tool_name.is_empty():
		return

	# If "Allow all" is on, turn it off since user is specifying tools
	if agent_tools_all_check.button_pressed:
		agent_tools_all_check.button_pressed = false

	# Check if already exists
	for child in agent_tools_container.get_children():
		if child is CheckBox and child.text == tool_name:
			child.button_pressed = true
			agent_tool_add_edit.text = ""
			return

	# Remove the "(No tools discovered)" label if present
	for child in agent_tools_container.get_children():
		if child is Label:
			child.queue_free()

	# Add new checkbox
	var cb = CheckBox.new()
	cb.text = tool_name
	cb.button_pressed = true
	agent_tools_container.add_child(cb)
	agent_tool_add_edit.text = ""

func _select_agent_by_id(agent_id: String) -> void:
	var registry = SingletonObject.agent_registry
	if not registry:
		return
	for i in registry.agents.size():
		if registry.agents[i].id == agent_id:
			_selected_agent_idx = i
			agent_list.select(i)
			return
	_selected_agent_idx = -1


func _clear_agent_form() -> void:
	agent_name_edit.text = ""
	agent_system_prompt_edit.text = ""
	agent_temp_spin.value = 1.0
	agent_top_p_spin.value = 1.0
	agent_freq_penalty_spin.value = 0.0
	agent_pres_penalty_spin.value = 0.0
	agent_max_rounds_spin.value = 10
	if agent_provider_dropdown.item_count > 0:
		agent_provider_dropdown.select(0)
		_on_provider_selected(0)
	var empty_tools: Array[String] = []
	_populate_tools_checkboxes(empty_tools)
	agent_memory_tab_edit.text = ""
	agent_drawer_tab_edit.text = ""

#endregion Helper Builders


#region Agent Callbacks

func _on_agent_selected(index: int) -> void:
	_selected_agent_idx = index
	var registry = SingletonObject.agent_registry
	if not registry or index < 0 or index >= registry.agents.size():
		return

	var agent = registry.agents[index]
	agent_name_edit.text = agent.name
	agent_system_prompt_edit.text = agent.system_prompt
	agent_temp_spin.value = agent.temperature
	agent_top_p_spin.value = agent.top_p
	agent_freq_penalty_spin.value = agent.frequency_penalty
	agent_pres_penalty_spin.value = agent.presence_penalty
	agent_max_rounds_spin.value = agent.max_tool_call_rounds

	_select_saved_agent_model(agent)

	_populate_tools_checkboxes(agent.enabled_tools)

	agent_memory_tab_edit.text = agent.memory_tab_name
	agent_drawer_tab_edit.text = agent.drawer_tab_name


func _select_saved_agent_model(agent: AgentDefinition) -> void:
	# Select provider dropdown, then populate and select model
	var model_provider: int = SingletonObject.MODEL_TO_PROVIDER.get(agent.provider_enum_id, -1)
	var provider_found := false
	for i in agent_provider_dropdown.item_count:
		if agent_provider_dropdown.get_item_metadata(i) == model_provider:
			provider_found = true
			agent_provider_dropdown.select(i)
			_populate_model_dropdown(model_provider)
			break
	if not provider_found:
		agent_provider_dropdown.add_item("Saved provider (unavailable)")
		var unavailable_provider := agent_provider_dropdown.item_count - 1
		agent_provider_dropdown.set_item_metadata(unavailable_provider, model_provider)
		agent_provider_dropdown.set_item_disabled(unavailable_provider, true)
		agent_provider_dropdown.select(unavailable_provider)
		_populate_model_dropdown(model_provider)
	# Never let an unavailable saved selection become the first available model.
	agent_model_dropdown.select(-1)
	# Select model in model dropdown
	if agent.provider_enum_id == SingletonObject.API_MODEL_PROVIDERS.TURNROCK:
		_select_core_model({"kind": "core_action", "service_client_id": agent.core_service_id, "action_name": agent.core_action_name})
	else:
		for i in _model_id_map.size():
			if _model_id_map[i] == agent.provider_enum_id:
				agent_model_dropdown.select(i)
				break

	if agent_model_dropdown.selected < 0:
		var label := "Saved model" if agent.provider_enum_id == SingletonObject.API_MODEL_PROVIDERS.TURNROCK else UnavailableModelProvider.model_label(agent.provider_enum_id)
		agent_model_dropdown.add_item(label + " (unavailable)")
		var missing_index := agent_model_dropdown.item_count - 1
		_model_id_map.append(agent.provider_enum_id)
		if agent.provider_enum_id == SingletonObject.API_MODEL_PROVIDERS.TURNROCK:
			_core_model_map.append({"kind": "core_action", "service_client_id": agent.core_service_id, "action_name": agent.core_action_name})
		agent_model_dropdown.set_item_disabled(missing_index, true)
		agent_model_dropdown.select(missing_index)


func _on_agent_new() -> void:
	_selected_agent_idx = -1
	agent_list.deselect_all()
	_clear_agent_form()
	agent_name_edit.grab_focus()


func _on_agent_save() -> void:
	var registry = SingletonObject.agent_registry
	if not registry:
		return

	if agent_name_edit.text.strip_edges().is_empty():
		SingletonObject.create_toast_notification("Agent name is required", ToastNotification.Type.WARNING)
		return

	var model_idx = agent_model_dropdown.selected
	if model_idx < 0 or model_idx >= _model_id_map.size():
		SingletonObject.create_toast_notification("Select an available model before saving the agent", ToastNotification.Type.WARNING)
		return
	var provider_enum_id = _model_id_map[model_idx] if model_idx >= 0 and model_idx < _model_id_map.size() else 0

	# Extract Core service/action info if this is a TurnRock model
	var core_svc_id := ""
	var core_act_name := ""
	if provider_enum_id == SingletonObject.API_MODEL_PROVIDERS.TURNROCK and model_idx >= 0 and model_idx < _core_model_map.size():
		var spec: Dictionary = _core_model_map[model_idx]
		core_svc_id = spec.get("service_client_id", "")
		core_act_name = spec.get("action_name", "")

	var saved_id: String = ""

	if _selected_agent_idx >= 0 and _selected_agent_idx < registry.agents.size():
		# Update existing
		var agent = registry.agents[_selected_agent_idx]
		saved_id = agent.id
		agent.name = agent_name_edit.text.strip_edges()
		agent.system_prompt = agent_system_prompt_edit.text
		agent.provider_enum_id = provider_enum_id
		agent.core_service_id = core_svc_id
		agent.core_action_name = core_act_name
		agent.temperature = agent_temp_spin.value
		agent.top_p = agent_top_p_spin.value
		agent.frequency_penalty = agent_freq_penalty_spin.value
		agent.presence_penalty = agent_pres_penalty_spin.value
		agent.max_tool_call_rounds = int(agent_max_rounds_spin.value)
		agent.enabled_tools = _get_selected_tools()
		agent.memory_tab_name = agent_memory_tab_edit.text.strip_edges()
		agent.drawer_tab_name = agent_drawer_tab_edit.text.strip_edges()
		registry.update_agent(agent.id, agent)
		SingletonObject.create_toast_notification("Agent updated: %s" % agent.name, ToastNotification.Type.SUCCESS)
	else:
		# Create new
		var agent = AgentDefinition.new()
		saved_id = agent.id
		agent.name = agent_name_edit.text.strip_edges()
		agent.system_prompt = agent_system_prompt_edit.text
		agent.provider_enum_id = provider_enum_id
		agent.core_service_id = core_svc_id
		agent.core_action_name = core_act_name
		agent.temperature = agent_temp_spin.value
		agent.top_p = agent_top_p_spin.value
		agent.frequency_penalty = agent_freq_penalty_spin.value
		agent.presence_penalty = agent_pres_penalty_spin.value
		agent.max_tool_call_rounds = int(agent_max_rounds_spin.value)
		agent.enabled_tools = _get_selected_tools()
		agent.memory_tab_name = agent_memory_tab_edit.text.strip_edges()
		agent.drawer_tab_name = agent_drawer_tab_edit.text.strip_edges()
		registry.add_agent(agent)
		SingletonObject.create_toast_notification("Agent created: %s" % agent.name, ToastNotification.Type.SUCCESS)

	_refresh_agent_list()
	_populate_agent_options()
	# Re-select the saved agent so subsequent saves update rather than duplicate
	_select_agent_by_id(saved_id)


func _on_agent_delete() -> void:
	var registry = SingletonObject.agent_registry
	if not registry or _selected_agent_idx < 0 or _selected_agent_idx >= registry.agents.size():
		SingletonObject.create_toast_notification("Select an agent first", ToastNotification.Type.WARNING)
		return

	var agent = registry.agents[_selected_agent_idx]
	var agent_name = agent.name
	registry.remove_agent(agent.id)
	_selected_agent_idx = -1
	_refresh_agent_list()
	_populate_agent_options()
	_clear_agent_form()
	SingletonObject.create_toast_notification("Agent deleted: %s" % agent_name, ToastNotification.Type.SUCCESS)


func _on_agent_instance() -> void:
	var registry = SingletonObject.agent_registry
	if not registry or _selected_agent_idx < 0 or _selected_agent_idx >= registry.agents.size():
		SingletonObject.create_toast_notification("Select an agent first", ToastNotification.Type.WARNING)
		return

	var agent = registry.agents[_selected_agent_idx]
	_spawn_selected_agent(agent, "")


func _on_agent_test_spawn() -> void:
	var registry = SingletonObject.agent_registry
	if not registry or _selected_agent_idx < 0 or _selected_agent_idx >= registry.agents.size():
		SingletonObject.create_toast_notification("Select an agent first", ToastNotification.Type.WARNING)
		return

	var agent = registry.agents[_selected_agent_idx]
	_spawn_selected_agent(agent, "Hello, I'm testing your agent configuration.")

func _spawn_selected_agent(agent: AgentDefinition, prompt: String) -> void:
	var spawned: Dictionary = await AgentSpawner.spawn_agent(agent, prompt)
	if not spawned.has("history"):
		SingletonObject.create_toast_notification("Agent could not start: %s" % spawned.error, ToastNotification.Type.WARNING)
		return
	hide()


#endregion Agent Callbacks


#region Trigger Callbacks

func _on_trigger_selected(index: int) -> void:
	_selected_trigger_idx = index
	var tm = SingletonObject.trigger_manager
	if not tm or index < 0 or index >= tm.triggers.size():
		return

	var trig = tm.triggers[index]

	trigger_name_edit.text = trig.name

	# Select agent in option button
	for i in trigger_agent_option.item_count:
		if trigger_agent_option.get_item_metadata(i) == trig.agent_id:
			trigger_agent_option.select(i)
			break
	_populate_destination_options(trig.destination)
	if trig.destination != null:
		var receipt: Dictionary = tm.harness_delivery.receipt(trig.id)
		if not receipt.is_empty():
			trigger_delivery_label.text = "Last delivery: %s %s" % [receipt.get("status", ""), receipt.get("reason", "")]

	# A type the picker does not list (a plugin event) is left unselected;
	# the save keeps it.
	trigger_type_option.select(trigger_type_option.get_item_index(trig.trigger_type))
	_populate_schedule_type_options(trig.trigger_type, trig.schedule_type)
	trigger_interval_spin.value = trig.interval_seconds
	_select_option_by_id(trigger_schedule_type_option, trig.schedule_type)
	# Parse schedule_time "HH:MM"
	var parts = trig.schedule_time.split(":")
	trigger_schedule_time_hour.value = int(parts[0]) if parts.size() > 0 else 9
	trigger_schedule_time_min.value = int(parts[1]) if parts.size() > 1 else 0
	# Set day-of-week checkboxes
	for cb in trigger_schedule_days_container.get_children():
		if cb is CheckButton:
			cb.button_pressed = cb.get_meta("day_index") in trig.schedule_days
	trigger_schedule_day_of_month.value = trig.schedule_day_of_month
	trigger_schedule_month.value = trig.schedule_month
	trigger_fire_if_missed_check.button_pressed = trig.fire_if_missed
	trigger_last_fired_label.text = "Last ran: %s" % trig.last_fired_at if not trig.last_fired_at.is_empty() else ""
	_select_option_by_id(trigger_event_option, trig.event_type)
	_select_option_by_id(trigger_action_type_option, trig.action_type)
	trigger_message_edit.text = trig.initial_message
	trigger_batch_params_edit.text = "\n".join(trig.batch_params)
	trigger_batch_label_edit.text = trig.batch_label
	_populate_chain_options(trig.id)
	_select_chain_option(trig.chain_trigger_id)
	trigger_enabled_check.button_pressed = trig.enabled
	# Load docket poll fields
	trigger_docket_project_edit.text = trig.docket_project
	trigger_docket_filter_parent_edit.text = trig.docket_filter_parent
	trigger_docket_filter_item_ids_edit.text = trig.docket_filter_item_ids
	trigger_docket_filter_types_edit.text = trig.docket_filter_types
	trigger_docket_filter_tags_edit.text = trig.docket_filter_tags
	trigger_docket_poll_interval_spin.value = trig.docket_poll_interval
	trigger_docket_wake_check.button_pressed = trig.docket_wake_sessions
	# Load hook fields
	trigger_hook_fire_probability_spin.value = trig.hook_fire_probability
	trigger_hook_tool_pattern_edit.text = trig.hook_tool_name_pattern
	trigger_hook_route_table_edit.text = trig.hook_route_table
	trigger_hook_pending_label.visible = trig.pending_approval
	_show_fields_for_type(trig.trigger_type)
	_populate_watched_agents(trig.watched_agent_ids)
	_update_watched_visibility(trig.trigger_type, trig.event_type)
	_update_schedule_preview()


func _on_trigger_type_changed(index: int) -> void:
	_show_fields_for_type(trigger_type_option.get_item_id(index))


## Show the form fields for `trigger_type` (a TriggerDefinition.TriggerType).
func _show_fields_for_type(trigger_type: int) -> void:
	var is_timer = (trigger_type == TriggerDefinition.TriggerType.TIMER)
	var is_time = (trigger_type == TriggerDefinition.TriggerType.TIME)
	var is_docket_poll = (trigger_type == TriggerDefinition.TriggerType.DOCKET_POLL)
	var is_event = (trigger_type == TriggerDefinition.TriggerType.EVENT)
	_populate_schedule_type_options(trigger_type, trigger_schedule_type_option.get_selected_id())
	trigger_schedule_type_label.visible = is_time
	trigger_schedule_type_option.visible = is_time
	trigger_event_option.visible = is_event
	trigger_fire_if_missed_check.visible = is_time
	trigger_docket_container.visible = is_docket_poll
	if is_timer or is_time:
		_on_schedule_type_changed(trigger_schedule_type_option.get_selected_id())
	else:
		trigger_schedule_time_label.visible = false
		trigger_schedule_time_hour.get_parent().visible = false
		trigger_schedule_days_label.visible = false
		trigger_schedule_days_container.visible = false
		trigger_schedule_day_of_month_label.visible = false
		trigger_schedule_day_of_month.visible = false
		trigger_schedule_month_label.visible = false
		trigger_schedule_month.visible = false
		trigger_interval_label.visible = false
		trigger_interval_spin.visible = false
		trigger_schedule_preview.visible = false
		trigger_last_fired_label.visible = false
	var event_type = trigger_event_option.get_selected_id() if is_event else -1
	_update_watched_visibility(trigger_type, event_type)


func _on_event_type_changed(index: int) -> void:
	var trigger_type = trigger_type_option.get_selected_id()
	_update_watched_visibility(trigger_type, trigger_event_option.get_item_id(index))


func _update_watched_visibility(trigger_type: int, event_type: int) -> void:
	var show_watched = (trigger_type == TriggerDefinition.TriggerType.EVENT \
			and event_type == TriggerDefinition.EventType.CHAT_COMPLETED)
	trigger_watched_label.visible = show_watched
	trigger_watched_container.visible = show_watched
	_update_hook_visibility(trigger_type, event_type)


func _update_hook_visibility(trigger_type: int, event_type: int) -> void:
	var is_mcp_event = (trigger_type == TriggerDefinition.TriggerType.EVENT \
			and (event_type == TriggerDefinition.EventType.MCP_TOOL_EXECUTED \
			or event_type == TriggerDefinition.EventType.MCP_TOOL_ABOUT_TO_EXECUTE))
	trigger_hook_container.visible = is_mcp_event
	var is_about_to_execute = (trigger_type == TriggerDefinition.TriggerType.EVENT \
			and event_type == TriggerDefinition.EventType.MCP_TOOL_ABOUT_TO_EXECUTE)
	trigger_hook_route_table_label.visible = is_about_to_execute
	trigger_hook_route_table_edit.visible = is_about_to_execute


func _on_schedule_type_changed(index: int) -> void:
	index = trigger_schedule_type_option.get_item_id(index)
	var trigger_type: int = trigger_type_option.get_selected_id()
	var is_timer = (trigger_type == TriggerDefinition.TriggerType.TIMER)
	var is_time = (trigger_type == TriggerDefinition.TriggerType.TIME)
	var is_weekly = (index == TriggerDefinition.ScheduleType.WEEKLY)
	var is_monthly = (index == TriggerDefinition.ScheduleType.MONTHLY)
	var is_yearly = (index == TriggerDefinition.ScheduleType.YEARLY)
	trigger_interval_label.visible = is_timer
	trigger_interval_spin.visible = is_timer
	trigger_schedule_time_label.visible = is_time
	trigger_schedule_time_hour.get_parent().visible = is_time
	trigger_schedule_days_label.visible = is_time and is_weekly
	trigger_schedule_days_container.visible = is_time and is_weekly
	trigger_schedule_day_of_month_label.visible = is_time and (is_monthly or is_yearly)
	trigger_schedule_day_of_month.visible = is_time and (is_monthly or is_yearly)
	trigger_schedule_month_label.visible = is_time and is_yearly
	trigger_schedule_month.visible = is_time and is_yearly
	trigger_fire_if_missed_check.visible = is_time
	trigger_schedule_preview.visible = is_timer or is_time
	trigger_last_fired_label.visible = is_time
	_update_schedule_preview()


func _update_schedule_preview() -> void:
	var trigger_type: int = trigger_type_option.get_selected_id()
	var stype: int = trigger_schedule_type_option.get_selected_id()
	if trigger_type == TriggerDefinition.TriggerType.TIMER:
		trigger_schedule_preview.text = "Every %.0f seconds" % trigger_interval_spin.value
		return
	if trigger_type != TriggerDefinition.TriggerType.TIME:
		trigger_schedule_preview.text = ""
		return
	var hour: int = int(trigger_schedule_time_hour.value)
	var minute: int = int(trigger_schedule_time_min.value)
	# Format as 12h for display
	var ampm := "AM" if hour < 12 else "PM"
	var display_hour := hour % 12
	if display_hour == 0:
		display_hour = 12
	var time_str := "%d:%02d %s" % [display_hour, minute, ampm]

	if stype == TriggerDefinition.ScheduleType.DAILY:
		trigger_schedule_preview.text = "Every day at %s" % time_str
	elif stype == TriggerDefinition.ScheduleType.WEEKLY:
		var day_names := ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
		var selected_days: PackedStringArray = []
		for cb in trigger_schedule_days_container.get_children():
			if cb is CheckButton and cb.button_pressed:
				selected_days.append(day_names[cb.get_meta("day_index")])
		if selected_days.is_empty():
			trigger_schedule_preview.text = "Select at least one day"
		else:
			trigger_schedule_preview.text = "Every %s at %s" % [", ".join(selected_days), time_str]
	elif stype == TriggerDefinition.ScheduleType.MONTHLY:
		trigger_schedule_preview.text = "Every month on day %d at %s" % [int(trigger_schedule_day_of_month.value), time_str]
	elif stype == TriggerDefinition.ScheduleType.YEARLY:
		var month_names := ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
		var month_index := clampi(int(trigger_schedule_month.value) - 1, 0, 11)
		trigger_schedule_preview.text = "Every year on %s %d at %s" % [month_names[month_index], int(trigger_schedule_day_of_month.value), time_str]


func _get_schedule_time() -> String:
	return "%02d:%02d" % [int(trigger_schedule_time_hour.value), int(trigger_schedule_time_min.value)]


func _get_schedule_days() -> Array[int]:
	var result: Array[int] = []
	for cb in trigger_schedule_days_container.get_children():
		if cb is CheckButton and cb.button_pressed:
			result.append(cb.get_meta("day_index"))
	return result


func _populate_schedule_type_options(trigger_type: int, preferred_id: int = -1) -> void:
	var current_id := preferred_id if preferred_id >= 0 else trigger_schedule_type_option.get_selected_id()
	trigger_schedule_type_option.clear()
	if trigger_type == TriggerDefinition.TriggerType.TIME:
		trigger_schedule_type_option.add_item("Daily", TriggerDefinition.ScheduleType.DAILY)
		trigger_schedule_type_option.add_item("Weekly", TriggerDefinition.ScheduleType.WEEKLY)
		trigger_schedule_type_option.add_item("Monthly", TriggerDefinition.ScheduleType.MONTHLY)
		trigger_schedule_type_option.add_item("Yearly", TriggerDefinition.ScheduleType.YEARLY)
		if current_id == TriggerDefinition.ScheduleType.INTERVAL:
			current_id = TriggerDefinition.ScheduleType.DAILY
	else:
		trigger_schedule_type_option.add_item("Every N seconds", TriggerDefinition.ScheduleType.INTERVAL)
		current_id = TriggerDefinition.ScheduleType.INTERVAL
	for i in trigger_schedule_type_option.item_count:
		if trigger_schedule_type_option.get_item_id(i) == current_id:
			trigger_schedule_type_option.select(i)
			return
	if trigger_schedule_type_option.item_count > 0:
		trigger_schedule_type_option.select(0)


func _populate_watched_agents(selected_ids: Array[String]) -> void:
	for child in trigger_watched_container.get_children():
		child.queue_free()

	var registry = SingletonObject.agent_registry
	if not registry or registry.agents.is_empty():
		var lbl = Label.new()
		lbl.text = "(No agents defined)"
		trigger_watched_container.add_child(lbl)
		return

	var hint_label = Label.new()
	hint_label.text = "Empty = all agent chats"
	hint_label.add_theme_font_size_override("font_size", 11)
	hint_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	trigger_watched_container.add_child(hint_label)

	for agent in registry.agents:
		var cb = CheckBox.new()
		cb.text = agent.name
		cb.set_meta("agent_id", agent.id)
		cb.button_pressed = agent.id in selected_ids
		trigger_watched_container.add_child(cb)


func _get_watched_agent_ids() -> Array[String]:
	var result: Array[String] = []
	for child in trigger_watched_container.get_children():
		if child is CheckBox and child.button_pressed:
			result.append(child.get_meta("agent_id"))
	return result


func _on_trigger_new() -> void:
	_selected_trigger_idx = -1
	trigger_name_edit.text = ""
	if trigger_agent_option.item_count > 0:
		trigger_agent_option.select(0)
	_populate_destination_options(null)
	_select_option_by_id(trigger_type_option, TriggerDefinition.TriggerType.TIMER)
	trigger_interval_spin.value = 300
	_populate_schedule_type_options(TriggerDefinition.TriggerType.TIMER, TriggerDefinition.ScheduleType.INTERVAL)
	trigger_schedule_time_hour.value = 9
	trigger_schedule_time_min.value = 0
	for cb in trigger_schedule_days_container.get_children():
		if cb is CheckButton:
			cb.button_pressed = false
	trigger_schedule_day_of_month.value = 1
	trigger_schedule_month.value = 1
	trigger_fire_if_missed_check.button_pressed = true
	trigger_last_fired_label.text = ""
	_select_option_by_id(trigger_event_option, TriggerDefinition.EventType.NOTE_CREATED)
	_select_option_by_id(trigger_action_type_option, TriggerDefinition.ActionType.SPAWN_NEW)
	trigger_message_edit.text = ""
	trigger_batch_params_edit.text = ""
	trigger_batch_label_edit.text = ""
	_populate_chain_options("")
	trigger_enabled_check.button_pressed = false
	trigger_docket_project_edit.text = ""
	trigger_docket_filter_parent_edit.text = ""
	trigger_docket_filter_item_ids_edit.text = ""
	trigger_docket_filter_types_edit.text = ""
	trigger_docket_filter_tags_edit.text = ""
	trigger_docket_poll_interval_spin.value = 60
	trigger_docket_wake_check.button_pressed = false
	trigger_hook_fire_probability_spin.value = 1.0
	trigger_hook_tool_pattern_edit.text = ""
	trigger_hook_route_table_edit.text = ""
	trigger_hook_pending_label.visible = false
	_show_fields_for_type(TriggerDefinition.TriggerType.TIMER)
	var empty_ids: Array[String] = []
	_populate_watched_agents(empty_ids)


func _on_trigger_save() -> void:
	var tm = SingletonObject.trigger_manager
	if not tm:
		return
	var existing: TriggerDefinition = tm.triggers[_selected_trigger_idx] \
		if _selected_trigger_idx >= 0 and _selected_trigger_idx < tm.triggers.size() else null
	var read_revision: int = tm.revision(existing.id) if existing != null else -1
	# The form is read now: it may show another trigger by the time the
	# destination below is resolved.
	var trig := _trigger_from_form(existing)
	if trig.trigger_type == TriggerDefinition.TriggerType.TIME and trig.schedule_type == TriggerDefinition.ScheduleType.WEEKLY \
			and trig.schedule_days.is_empty():
		SingletonObject.create_toast_notification("Weekly time triggers need at least one day", ToastNotification.Type.WARNING)
		return
	var chosen: String = "" if trigger_destination_option.selected < 0 \
		else str(trigger_destination_option.get_item_metadata(trigger_destination_option.selected))
	if chosen == "keep" and existing != null:
		trig.destination = existing.destination
	elif not chosen.is_empty() and chosen != "keep":
		var made: Dictionary = await TriggerDestination.from_address(chosen)
		if made.has("error"):
			SingletonObject.create_toast_notification(str(made.error), ToastNotification.Type.WARNING)
			return
		# The session found now must be the one the picker showed.
		if made.destination.harness != str(_listed_harness.get(chosen, "")):
			SingletonObject.create_toast_notification("%s now runs %s, not the %s you picked; nothing was saved" % [
				made.destination.label.get_slice("@", 1), made.destination.harness, _listed_harness.get(chosen, "")],
				ToastNotification.Type.WARNING)
			return
		trig.destination = made.destination
	if existing != null and (read_revision == -1 or tm.revision(existing.id) != read_revision):
		SingletonObject.create_toast_notification("That trigger was changed, enabled/disabled or deleted meanwhile; nothing was saved", ToastNotification.Type.WARNING)
		return
	if existing != null:
		# Times the manager records as it runs, and the project a Docket
		# trigger was bound to, are taken as they stand now.
		trig.last_fired_at = existing.last_fired_at
		trig.docket_last_poll_at = existing.docket_last_poll_at
		trig.keep_docket_binding(existing)
	var problem: String = trig.target_problem()
	if not problem.is_empty():
		SingletonObject.create_toast_notification(problem, ToastNotification.Type.WARNING)
		return
	if existing != null:
		tm.update_trigger(existing.id, trig)
		SingletonObject.create_toast_notification("Trigger updated", ToastNotification.Type.SUCCESS)
	else:
		tm.add_trigger(trig)
		SingletonObject.create_toast_notification("Trigger created", ToastNotification.Type.SUCCESS)
	_refresh_trigger_list()


## A definition from the form: a new trigger, or `existing` as edited here.
## What the form does not show is carried over from `existing` unchanged:
## plugin event and fire limit, and a trigger type the picker cannot display
## (the save takes the run-time timestamps once it knows it may apply). A
## trigger awaiting approval stays so until it is saved enabled from here,
## which is a person approving it.
func _trigger_from_form(existing: TriggerDefinition) -> TriggerDefinition:
	var trig := TriggerDefinition.new(existing.id if existing != null else "")
	trig.name = trigger_name_edit.text
	trig.agent_id = "" if trigger_agent_option.selected < 0 \
		else str(trigger_agent_option.get_item_metadata(trigger_agent_option.selected))
	trig.trigger_type = trigger_type_option.get_selected_id() as TriggerDefinition.TriggerType
	if existing != null and trigger_type_option.get_item_index(existing.trigger_type) == -1:
		trig.trigger_type = existing.trigger_type
	trig.schedule_type = TriggerDefinition.ScheduleType.INTERVAL if trig.trigger_type == TriggerDefinition.TriggerType.TIMER \
		else trigger_schedule_type_option.get_selected_id()
	trig.interval_seconds = trigger_interval_spin.value
	trig.schedule_time = _get_schedule_time()
	trig.schedule_days = _get_schedule_days()
	trig.schedule_day_of_month = int(trigger_schedule_day_of_month.value)
	trig.schedule_month = int(trigger_schedule_month.value)
	trig.fire_if_missed = trigger_fire_if_missed_check.button_pressed
	trig.event_type = trigger_event_option.get_selected_id() as TriggerDefinition.EventType
	trig.action_type = trigger_action_type_option.get_selected_id() as TriggerDefinition.ActionType
	trig.watched_agent_ids = _get_watched_agent_ids()
	trig.initial_message = trigger_message_edit.text
	trig.batch_params = _parse_batch_params()
	trig.batch_label = trigger_batch_label_edit.text.strip_edges()
	trig.chain_trigger_id = _get_selected_chain_trigger_id()
	trig.enabled = trigger_enabled_check.button_pressed
	trig.docket_project = trigger_docket_project_edit.text.strip_edges()
	trig.docket_filter_parent = trigger_docket_filter_parent_edit.text.strip_edges()
	trig.docket_filter_item_ids = trigger_docket_filter_item_ids_edit.text.strip_edges()
	trig.docket_filter_types = trigger_docket_filter_types_edit.text.strip_edges()
	trig.docket_filter_tags = trigger_docket_filter_tags_edit.text.strip_edges()
	trig.docket_poll_interval = trigger_docket_poll_interval_spin.value
	trig.docket_wake_sessions = trigger_docket_wake_check.button_pressed
	trig.hook_fire_probability = trigger_hook_fire_probability_spin.value
	trig.hook_tool_name_pattern = trigger_hook_tool_pattern_edit.text.strip_edges()
	trig.hook_route_table = trigger_hook_route_table_edit.text.strip_edges()
	if existing != null:
		trig.plugin_id = existing.plugin_id
		trig.plugin_event_name = existing.plugin_event_name
		trig.consecutive_fire_limit = existing.consecutive_fire_limit
		trig.pending_approval = existing.pending_approval and not trig.enabled
	return trig


func _on_trigger_delete() -> void:
	var tm = SingletonObject.trigger_manager
	if not tm or _selected_trigger_idx < 0 or _selected_trigger_idx >= tm.triggers.size():
		return

	tm.remove_trigger(tm.triggers[_selected_trigger_idx].id)
	_selected_trigger_idx = -1
	_refresh_trigger_list()
	SingletonObject.create_toast_notification("Trigger deleted", ToastNotification.Type.SUCCESS)


func _parse_batch_params() -> Array[String]:
	var result: Array[String] = []
	var lines = trigger_batch_params_edit.text.split("\n")
	for line in lines:
		var trimmed = line.strip_edges()
		if not trimmed.is_empty():
			result.append(trimmed)
	return result


func _populate_chain_options(exclude_trigger_id: String) -> void:
	trigger_chain_option.clear()
	trigger_chain_option.add_item("(None)")
	trigger_chain_option.set_item_metadata(0, "")

	var tm = SingletonObject.trigger_manager
	if not tm:
		return

	for trig in tm.triggers:
		if trig.id == exclude_trigger_id:
			continue
		var display = trig.name if not trig.name.is_empty() else trig.id
		trigger_chain_option.add_item(display)
		trigger_chain_option.set_item_metadata(trigger_chain_option.item_count - 1, trig.id)


func _select_chain_option(chain_id: String) -> void:
	if chain_id.is_empty():
		trigger_chain_option.select(0)
		return
	for i in trigger_chain_option.item_count:
		if trigger_chain_option.get_item_metadata(i) == chain_id:
			trigger_chain_option.select(i)
			return
	trigger_chain_option.select(0)


func _get_selected_chain_trigger_id() -> String:
	if trigger_chain_option.selected < 0:
		return ""
	return trigger_chain_option.get_item_metadata(trigger_chain_option.selected)

#endregion Trigger Callbacks


#region List Refresh

func _refresh_agent_list() -> void:
	agent_list.clear()
	var registry = SingletonObject.agent_registry
	if not registry:
		return

	for agent in registry.agents:
		agent_list.add_item(agent.name)

	# Also refresh trigger agent options
	_populate_agent_options()


func _refresh_trigger_list() -> void:
	trigger_list.clear()
	var tm = SingletonObject.trigger_manager
	if not tm:
		return

	var registry = SingletonObject.agent_registry
	for trig in tm.triggers:
		var agent_name = ""
		if registry:
			var agent = registry.get_agent(trig.agent_id)
			if agent:
				agent_name = agent.name

		var type_str := "Event"
		if trig.trigger_type == TriggerDefinition.TriggerType.TIMER:
			type_str = "Timer"
		elif trig.trigger_type == TriggerDefinition.TriggerType.TIME:
			type_str = "Time"
		elif trig.trigger_type == TriggerDefinition.TriggerType.DOCKET_POLL:
			type_str = "Docket Poll"
		var action_str = " (msg)" if trig.action_type == TriggerDefinition.ActionType.MESSAGE_EXISTING else ""
		var enabled_str = " [ON]" if trig.enabled else " [OFF]"
		var batch_str = " [%d params]" % trig.batch_params.size() if not trig.batch_params.is_empty() else ""
		var chain_str = " -> chain" if not trig.chain_trigger_id.is_empty() else ""
		var pending_str = " [PENDING]" if trig.pending_approval else ""
		if trig.trigger_type == TriggerDefinition.TriggerType.DOCKET_POLL:
			var docket_problem := str(tm.docket_feed.status(trig.id).problem)
			if not docket_problem.is_empty():
				pending_str += " [Docket: %s]" % docket_problem
		var display_name = trig.name if not trig.name.is_empty() else agent_name
		trigger_list.add_item("%s%s: %s%s%s%s%s" % [type_str, action_str, display_name, batch_str, chain_str, pending_str, enabled_str])

#endregion List Refresh

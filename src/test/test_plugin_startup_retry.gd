extends SceneTree
## One autostart attempt exhausts its probe budget, then a new native child
## completes the legacy handshake and serves a real tool call.

const MANAGER := "res://test/helpers/plugin_startup_retry_manager.gd"
const FIXTURE := "res://test/fixtures/stdio_timing_probe/stdio_timing_probe.py"
const PLUGIN_ID := "startup_retry_fixture"

var failed: int = 0
var passed: int = 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	if OS.get_environment("MINERVA_TEST_PROFILE_ROOT").is_empty():
		printerr("FAIL: isolated functional-test profile is required")
		quit(1)
		return
	create_timer(25.0, true, false, true).timeout.connect(_timed_out)
	var manager = load(MANAGER).new()
	manager._db = PluginDB.new()
	manager._db._plugins.clear()
	var definition := PluginDefinition.new()
	definition.id = PLUGIN_ID
	definition.name = "Startup retry fixture"
	definition.version = "0.1.0"
	definition.host_api_version = "2"
	definition.autostart = true
	definition.entrypoint = "python3"
	definition.args.assign([ProjectSettings.globalize_path(FIXTURE), "--profile", "probe_timeout"])
	manager._db._plugins[PLUGIN_ID] = definition

	var singleton = root.get_node("SingletonObject")
	# Complete the deferred production bootstrap before replacing its registry.
	singleton.get_mcp_manager().connect_minerva_server()
	singleton.initialize_plugins()
	var prior_registry = singleton.plugin_tool_registry
	var registry = load("res://Scripts/Services/Plugins/PluginToolRegistry.gd").new(manager)
	singleton.plugin_tool_registry = registry
	var failures: Array[Dictionary] = []
	manager.plugin_state_changed.connect(func(id: String, _old_state: int, state: int) -> void:
		if id == PLUGIN_ID and state == PluginDefinition.State.ERROR:
			failures.append(manager.get_plugin_status(id))
			manager.observe_first_retirement()
	)

	await manager.start_autostart_plugins()
	var report: Dictionary = failures[0] if failures.size() == 1 else {}
	var startup: Dictionary = report.get("startup", {})
	check("first attempt failed before legacy initialize with a visible reason",
		startup.get("phase") == "before_legacy_initialize" \
		and startup.get("error_code") == "stdio_pre_initialize_deadline" \
		and startup.get("probe_outcome") == "deadline_exceeded" \
		and int(startup.get("elapsed_ms", 0)) >= int(manager.FIRST_BUDGET_SEC * 1000.0) \
		and "MCP startup budget expired before legacy initialization" in str(report.get("notice", "")))
	check("native child finalized before the sole replacement was created",
		manager.starts == 2 and manager.retirement_before_retry)
	var status: Dictionary = manager.get_plugin_status(PLUGIN_ID)
	var conn = manager.get_connection(PLUGIN_ID)
	var registered_name: String = registry.tool_for(PLUGIN_ID, "echo")
	var echo: Dictionary = {}
	if conn != null and not registered_name.is_empty():
		echo = await conn.call_tool("echo", {"marker": PLUGIN_ID}, 2.0)
	check("replacement reached legacy readiness and serves its discovered tool",
		status.get("ready", false) and status.get("state_name") == "RUNNING" \
		and conn != null and conn.protocol_profile.protocol_version == "2024-11-05" \
		and echo.get("echo", {}).get("marker") == PLUGIN_ID)
	await process_frame
	check("autostart completed with exactly two attempts", manager.starts == 2)
	manager.stop_plugin(PLUGIN_ID)
	singleton.plugin_tool_registry = prior_registry
	manager.free()
	print("=== Results: %d passed, %d failed ===" % [passed, failed])
	quit(1 if failed > 0 else 0)


func check(label: String, condition: bool) -> void:
	if condition:
		passed += 1
		print("PASS: " + label)
	else:
		failed += 1
		printerr("FAIL: " + label)


func _timed_out() -> void:
	printerr("FAIL: autostart recovery did not settle within 25 seconds")
	quit(1)

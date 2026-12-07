extends "res://Scripts/Services/Plugins/PluginManager.gd"

const FIRST_BUDGET_SEC := 1.5
var starts: int = 0
var first_connection: ObservedConnection
var retirement_before_retry: bool = false
var observed_retirement: bool = false


class ObservedConnection extends MCPServerConnection:
	var child: Object

	func _negotiate_stdio(generation: int, startup_deadline_ms: int) -> Dictionary:
		child = _subprocess
		return await super._negotiate_stdio(generation, startup_deadline_ms)


func _create_connection(id: String, url: String, transport: int) -> MCPServerConnection:
	starts += 1
	if starts == 1:
		first_connection = ObservedConnection.new(id, url, transport)
		first_connection.stdio_startup_budget_sec = FIRST_BUDGET_SEC
		first_connection.stdio_discovery_budget_sec = FIRST_BUDGET_SEC + 1.0
		return first_connection
	retirement_before_retry = observed_retirement
	return super._create_connection(id, url, transport)


func observe_first_retirement() -> void:
	if starts == 1 and is_instance_valid(first_connection.child):
		var child: Object = first_connection.child
		var evidence: Dictionary = child.call("get_io_diagnostics", false)
		observed_retirement = not bool(child.call("is_running")) \
			and evidence.get("evidence_state") in ["complete", "cutoff"] \
			and evidence.get("exit_kind") in ["exit", "signal"]

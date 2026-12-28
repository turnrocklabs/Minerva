#!/usr/bin/env python3
"""Measure Minerva tool overhead in a network-isolated Linux container.

Mount a disposable source copy, its export templates and an empty results
directory. Prepare the copy with the `prepare` command, import and export it
normally, then run `measure` under a private X server with the pinned local
Docket and Music Studio packages. Do not run from a live app's profile or its
display. Timings are wall-clock milliseconds, with no paid model traffic.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import threading
import time


REPO = Path(__file__).resolve().parents[1]
PLUGIN_TOOL = "minerva_music_studio_context"
POLICY_FILTER = {"conditions": [
    {"field": "type", "op": "eq", "value": "policy"},
    {"conj": "and", "field": "status", "op": "in", "value": ["proposed", "active"]},
]}

# This autoload is added only to the disposable export used by the benchmark.
PROBE = r'''
extends Node

class ScriptedProvider extends PluginProvider:
	var target: String
	var args: Dictionary
	var requests := 0

	func generate_content(_prompt: Array[Variant], _params: Dictionary = {}) -> BotResponse:
		var response := BotResponse.new()
		response.provider = self
		response.text = "Benchmark"
		if requests == 0:
			response.tool_calls.append({"id": "bench-call", "name": target, "arguments": args})
		requests += 1
		return response

var collecting := false
var tool_start := 0
var tool_usec := 0
var docket_usec := 0
var prompt_usec := 0
var frames: Array[float] = []
var previous_frame := 0
var chart: Array[Dictionary] = []
var _command := ""

func _ready() -> void:
	if not OS.has_environment("MINERVA_BENCH_OUTPUT"):
		push_error("Benchmark requires a disposable profile and an output directory")
		get_tree().quit(2)
		return
	var timer := Timer.new()
	timer.wait_time = 0.2
	timer.timeout.connect(_check_command)
	add_child(timer)
	timer.start()

func _check_command() -> void:
	var root := OS.get_environment("MINERVA_BENCH_OUTPUT")
	var path := root.path_join("command.json")
	if not FileAccess.file_exists(path):
		return
	var text := FileAccess.get_file_as_string(path)
	if text == _command:
		return
	_command = text
	var command: Dictionary = JSON.parse_string(text)
	var server: Object = SingletonObject.get_mcp_manager().minerva_server
	if command.type == "without_policy":
		var engine: Variant = server.policy_engine
		server.policy_engine = null
		FileAccess.open(root.path_join("without-policy.ready"), FileAccess.WRITE).close()
		while not FileAccess.file_exists(root.path_join("without-policy.done")):
			await get_tree().create_timer(0.1).timeout
		server.policy_engine = engine
		FileAccess.open(root.path_join("policy-restored.ready"), FileAccess.WRITE).close()
	elif command.type == "in_app":
		await _in_app(command)
		var output := FileAccess.open(root.path_join("in-app.json"), FileAccess.WRITE)
		output.store_string(JSON.stringify(chart))
	elif command.type == "frames":
		frames.clear()
		previous_frame = Time.get_ticks_usec()
		set_process(true)
		await get_tree().create_timer(float(command.seconds)).timeout
		set_process(false)
		FileAccess.open(root.path_join("frames.json"), FileAccess.WRITE).store_string(JSON.stringify(frames))

func _process(_delta: float) -> void:
	if previous_frame == 0:
		return
	var now := Time.get_ticks_usec()
	frames.append((now - previous_frame) / 1000.0)
	previous_frame = now

func _in_app(command: Dictionary) -> void:
	var pane: ChatPane = SingletonObject.Chats
	for tool: String in ["minerva_clock", command.plugin]:
		for sample in int(command.count):
			var provider := ScriptedProvider.new()
			provider.target = tool
			provider.args = {} if tool == "minerva_clock" else command.locator
			var history := ChatHistory.new(provider)
			history.HistoryName = "Tool overhead"
			history.AgentModeEnabled = true
			history.AgenticSystemPromptEnabled = true
			history.AgenticSystemPrompt = ""
			SingletonObject.ChatList.append(history)
			pane.render_history(history)
			pane.current_tab = SingletonObject.ChatList.find(history)
			tool_usec = 0
			docket_usec = 0
			prompt_usec = 0
			collecting = true
			await pane.execute_regular_chat("Run the scripted benchmark tool once.")
			collecting = false
			var reply := ""
			for item: ChatHistoryItem in history.HistoryItemList:
				if item.Role == ChatHistoryItem.ChatRole.TOOL and item.ToolCallId == "bench-call":
					reply = item.Message
			chart.append({"tool": tool, "tool_usec": tool_usec, "docket_usec": docket_usec,
				"prompt_usec": prompt_usec, "valid": provider.requests == 2 and not reply.is_empty(),
				"reply": reply})
			var tab: Node = history.VBox.get_parent().get_parent()
			SingletonObject.ChatList.erase(history)
			tab.get_parent().remove_child(tab)
			tab.queue_free()
'''


def splice(path: Path, anchor: str, replacement: str) -> None:
    source = path.read_text()
    if source.count(anchor) != 1:
        raise ValueError(f"Expected one timing point in {path.name}: {anchor!r}")
    path.write_text(source.replace(anchor, replacement))


def prepare(source: Path) -> None:
    """Add ephemeral timestamps to a copy of a complete project."""
    source = source.resolve()
    production = REPO / "src"
    if production == source or production in source.parents or (source / "ToolBench.gd").exists():
        raise ValueError("Pass a fresh disposable Godot project copy")
    splice(source / "project.godot", "[autoload]\n", '[autoload]\n\nToolBench="*res://ToolBench.gd"\n')
    (source / "ToolBench.gd").write_text(PROBE)
    chat = source / "Scripts/UI/Views/ChatPane.gd"
    splice(chat, '\tprint("[Agent] Round %d: Processing %d tool calls"', (
        '\tif ToolBench.collecting:\n\t\tToolBench.tool_start = Time.get_ticks_usec()\n'
        '\tprint("[Agent] Round %d: Processing %d tool calls"'))
    splice(chat, '\thistory.HistoryItemList.append(tool_result_item)\n\t\thistory.tool_memory_manager.record_telemetry',
           '\thistory.HistoryItemList.append(tool_result_item)\n'
           '\t\tif ToolBench.collecting:\n\t\t\tToolBench.tool_usec = Time.get_ticks_usec() - ToolBench.tool_start\n'
           '\t\thistory.tool_memory_manager.record_telemetry')
    anchor = "\tvar continuation_list := await _prepare_context(history, null, false, turn_token, Callable(), recovery_note)"
    splice(chat, anchor,
           "\tvar bench_prompt_start := Time.get_ticks_usec()\n\tif ToolBench.collecting:\n"
           "\t\tToolBench.docket_usec = 0\n" + anchor + "\n\tif ToolBench.collecting:\n"
           "\t\tToolBench.prompt_usec = Time.get_ticks_usec() - bench_prompt_start")
    anchor = '\t\treturn await host.system_prompt("agentic-base")'
    splice(chat, anchor, '\t\tvar bench_docket_start := Time.get_ticks_usec()\n'
           '\t\tvar result := await host.system_prompt("agentic-base")\n'
           '\t\tif ToolBench.collecting:\n'
           '\t\t\tToolBench.docket_usec += Time.get_ticks_usec() - bench_docket_start\n\t\treturn result')
    server = source / "Scripts/Services/MCP/MinervaMCPServer.gd"
    anchor = "\t\tpolicy_result = await policy_engine.admit(tool_name, arguments, context.caller_chat_id, context.origin)"
    splice(server, anchor, "\t\tvar bench_policy_start := Time.get_ticks_usec()\n" + anchor
           + '\n\t\tif tool_name == "minerva_clock":\n'
           '\t\t\tprint("TOOL_BENCH_POLICY ", Time.get_ticks_usec() - bench_policy_start)')


def load_helpers():
    spec = importlib.util.spec_from_file_location("packaged_sheets", REPO / "scripts/verify-packaged-sheets.py")
    host = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = host
    spec.loader.exec_module(host)
    return host, host.helpers(REPO)


def timed(operation):
    start = time.perf_counter_ns()
    result = operation()
    return (time.perf_counter_ns() - start) / 1e6, result


def describe(values: list[float]) -> dict:
    ordered = sorted(values)
    return {"count": len(ordered), "median_ms": round(statistics.median(ordered), 3),
            "p90_ms": round(ordered[math.ceil(len(ordered) * 0.9) - 1], 3),
            "max_ms": round(ordered[-1], 3)}


def seed_projects(base: Path, count: int) -> list[Path]:
    paths = []
    for number in range(count):
        name = f"bench-{number:02}"
        path = base / f"{name}.dct"
        meta = {"_type": "meta", "version": "1.0.0", "counter": 0, "id_prefix": "BEN", "project": name}
        path.write_text(json.dumps(meta) + "\n")
        paths.append(path)
    return paths


def seed_policy(docket, master: str) -> int:
    arguments = {"project": master, "detail": "full", "filter": POLICY_FILTER}
    result = docket.call("docket_query", arguments)
    size = sum(len(item["description"].encode()) for item in result["items"])
    sample = ('---policy-rule---\n{"tool_pattern":"minerva_benchmark_unused",'
              '"effect":"observe","priority":10}\n---end-rule---\n')
    total = 74000
    for offset in range(0, max(0, total - size), 5120):
        extra = min(5120, total - size - offset)
        description = (sample + "A synthetic policy paragraph. " * 200)[:extra]
        created = docket.call("docket_create", {"project": master, "type": "policy",
                                               "title": f"Timing fixture {offset}", "description": description})
        docket.call("docket_transition", {"project": master, "id": created["id"], "to": "proposed"})
    result = docket.call("docket_query", arguments)
    size = sum(len(item["description"].encode()) for item in result["items"])
    if abs(size - total) > 1000:
        raise RuntimeError(f"Expected about {total} policy bytes, found {size}")
    return size


def cpu_ticks(pid: int) -> int:
    columns = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return int(columns[11]) + int(columns[12])


def measure(args) -> None:
    host, support = load_helpers()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    support._seed_profile(root / "profile", env)
    profile = Path(env["XDG_DATA_HOME"]) / "godot/app_userdata/Minerva"
    env["MINERVA_REQUIRED_RELEASES_URL"] = "http://127.0.0.1:9"
    env["MINERVA_BENCH_OUTPUT"] = str(root)
    docket_prefs = profile.with_name("Docket") / "docket_prefs.json"
    docket_port = json.loads(docket_prefs.read_text())["mcp_port"]
    plugins = profile / "plugins"
    shutil.copytree(args.docket, plugins / "docket")
    shutil.copy2(args.docket_record, plugins / "plugins.json")
    projects = seed_projects(root, 20)
    (profile / "docket_host_session.json").write_text(json.dumps({"version": 1, "paths": list(map(str, projects))}))
    song = root / "Benchmark.minsong"
    song.touch(exist_ok=False)
    host.require_free_port(host.MCP_PORT)
    host.require_free_port(docket_port)
    log = root / "app.log"
    with log.open("w") as output:
        app = args.app.resolve()
        process = subprocess.Popen(["stdbuf", "-oL", "-eL", str(app), "--rendering-method", "gl_compatibility",
                                    "--display-driver", "x11", "--resolution", "1440x900"],
                                   env=env, cwd=app.parent, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        try:
            run_measurements(args, root, host, support, profile, docket_port, process, song)
        finally:
            if process.poll() is None:
                support._terminate_tree(process)
                host.wait_for_exit(process)
            support._stop_private_docket(root / "profile")


def run_measurements(args, root, host, support, profile, docket_port, process, song) -> None:
    deadline = time.monotonic() + 1800
    client = host.hello(process, deadline)
    host.wait_for(lambda: host.policy_ready(client), process, "private Docket policy", deadline)
    docket = host.MCPClient(docket_port, deadline)
    projects = docket.call("docket_project_list", {})["projects"]
    master, = (item for item in projects if item["path"] == str(profile / "master.dct"))
    if len(projects) != 21 or not all(Path(item["path"]).is_relative_to(root) for item in projects):
        raise RuntimeError("Expected 21 projects in the private profile")

    policy_bytes = seed_policy(docket, master["name"])
    print(f"Private policy descriptions total {policy_bytes} bytes", flush=True)
    installed = client.call("minerva_plugin_install", {
        "manifest_path": str(args.music_studio.resolve() / "manifest.json"), "auto_confirm_skills": True})
    if not installed["ok"]:
        raise RuntimeError(installed)
    client.call("minerva_plugin_start", {"id": "music_studio"})
    client.call("minerva_open_file", {"path": str(song)})
    panel, = (tab for tab in client.call("minerva_list_editors", {})["editors"]
              if tab["name"].endswith(" · Music Studio"))
    locator = {"editor_name": panel["name"]}
    host.wait_for(lambda: "revision" in client.call(PLUGIN_TOOL, locator, allow_error=True),
                  process, "Music Studio panel", deadline)
    metrics = {}

    def series(name, function):
        values = [timed(function)[0] for _ in range(args.samples)]
        metrics[name] = describe(values)
        print(name, metrics[name], flush=True)

    def command(payload):
        staging = root / "command.next"
        staging.write_text(json.dumps(payload))
        staging.replace(root / "command.json")

    def await_file(filename):
        path = root / filename
        host.wait_for(path.exists, process, filename, deadline)
        return path

    initialize = {"protocolVersion": "2025-06-18", "capabilities": {},
                  "clientInfo": {"name": "tool-overhead-benchmark", "version": "1"}}
    series("HTTP initialize", lambda: client.rpc("initialize", initialize))
    policy_log_start = (root / "app.log").stat().st_size
    series("HTTP clock", lambda: client.call("minerva_clock", {}))
    policy_lines = (root / "app.log").read_bytes()[policy_log_start:].decode(errors="replace").splitlines()
    policy_usec = [int(line.split()[-1]) for line in policy_lines if line.startswith("TOOL_BENCH_POLICY ")]
    if len(policy_usec) != args.samples:
        raise RuntimeError("Expected a policy timing for every clock call")
    metrics["HTTP clock policy only"] = describe([value / 1000 for value in policy_usec])
    command({"type": "without_policy"})
    await_file("without-policy.ready")
    try:
        series("HTTP clock without admission", lambda: client.call("minerva_clock", {}))
    finally:
        (root / "without-policy.done").touch()
    await_file("policy-restored.ready")
    series("HTTP plugin context", lambda: client.call(PLUGIN_TOOL, locator))
    series("HTTP project list", lambda: client.call("minerva_docket_project_list", {}))
    series("HTTP skill list", lambda: client.call("minerva_list_skills", {}))

    command({"type": "in_app", "count": args.samples, "plugin": PLUGIN_TOOL, "locator": locator})
    in_app = json.loads(await_file("in-app.json").read_text())
    for tool in ("minerva_clock", PLUGIN_TOOL):
        rows = [row for row in in_app if row["tool"] == tool]
        if len(rows) != args.samples or not all(row["valid"] and row["tool_usec"] > 0 and row["prompt_usec"] > 0
                                                and 0 <= row["docket_usec"] <= row["prompt_usec"] for row in rows):
            raise RuntimeError(f"In-app timings incomplete for {tool}: {rows[:1]}")
        if any(json.loads(row["reply"]).get("error") for row in rows):
            raise RuntimeError(f"Scripted tool returned an error: {tool}")
        metrics[f"In-app {tool}"] = describe([row["tool_usec"] / 1000 for row in rows])
        metrics[f"Prompt Docket {tool}"] = describe([row["docket_usec"] / 1000 for row in rows])
        metrics[f"Prompt other {tool}"] = describe([(row["prompt_usec"] - row["docket_usec"]) / 1000 for row in rows])

    def project_query(docket_client, project):
        return docket_client.call("docket_query", {"project": project["name"], "limit": 1})

    series("Docket single project query", lambda: project_query(docket, projects[-1]))
    series("Docket project list", lambda: docket.call("docket_project_list", {}))
    with ThreadPoolExecutor(max_workers=21) as workers:
        def concurrent_queries():
            barrier = threading.Barrier(21)

            def query(project):
                lane = host.MCPClient(docket_port, deadline)
                barrier.wait(timeout=10)
                try:
                    return timed(lambda: project_query(lane, project))[0]
                except OSError as error:
                    return type(error).__name__

            return list(workers.map(query, projects))

        bursts = [concurrent_queries() for _ in range(args.samples)]
        replies = [[time_ms for time_ms in burst if isinstance(time_ms, float)] for burst in bursts]
        complete = [burst for burst in replies if len(burst) == 21]
        observed = [burst for burst in replies if burst]
        metrics["Docket 21 concurrent queries (last successful reply)"] = describe([max(burst) for burst in observed])
        metrics["Docket concurrent first-to-last successful spread"] = describe([max(burst) - min(burst) for burst in observed])
        metrics["Docket concurrent reliability"] = {
            "complete_bursts": len(complete), "attempted_bursts": len(bursts),
            "successful_requests": sum(map(len, replies)), "attempted_requests": len(bursts) * 21,
            "transport_errors": sorted({item for burst in bursts for item in burst if isinstance(item, str)}),
        }

    registration, = (path for path in (root / "profile").rglob("instance.json") if path.parent.name == "Docket")
    docket_pid = json.loads(registration.read_text())["pid"]
    if not support._private_docket_running(docket_pid, root):
        raise RuntimeError("Expected a Docket process inside this disposable root")
    time.sleep(args.idle_seconds + 1)
    pids = {"Minerva": process.pid, "Docket": docket_pid}
    start = {name: cpu_ticks(pid) for name, pid in pids.items()}
    start_time = time.monotonic()
    time.sleep(args.idle_seconds)
    cpu_seconds = (time.monotonic() - start_time) * os.sysconf("SC_CLK_TCK")
    cpu = {name: round((cpu_ticks(pid) - start[name]) * 100 / cpu_seconds, 3) for name, pid in pids.items()}

    command({"type": "frames", "seconds": args.idle_seconds})
    active_start = {name: cpu_ticks(pid) for name, pid in pids.items()}
    active_time = time.monotonic()
    frame_end = time.monotonic() + args.idle_seconds
    while time.monotonic() < frame_end:
        client.call("minerva_clock", {})
    active_cpu_seconds = (time.monotonic() - active_time) * os.sysconf("SC_CLK_TCK")
    active_cpu = {name: round((cpu_ticks(pid) - active_start[name]) * 100 / active_cpu_seconds, 3)
                  for name, pid in pids.items()}
    frames = json.loads(await_file("frames.json").read_text())
    report = {"commit": args.commit, "projects": len(projects), "policy_bytes": policy_bytes,
              "measurements": metrics, "idle_cpu_percent_one_core": cpu, "active_cpu_percent_one_core": active_cpu,
              "full_rate_frames": describe(frames)}
    (root / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2), flush=True)

    windows = subprocess.check_output(["wmctrl", "-lp"], text=True).splitlines()
    window, = (line.split()[0] for line in windows if int(line.split()[2]) == process.pid)
    subprocess.run(["wmctrl", "-ic", window], check=True)
    if process.wait(timeout=25) != 0:
        raise RuntimeError("Private Minerva did not quit normally")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    setup = commands.add_parser("prepare")
    setup.add_argument("source", type=Path)
    run = commands.add_parser("measure")
    for flag in ("app", "output", "docket", "docket-record", "music-studio"):
        run.add_argument(f"--{flag}", type=Path, required=True)
    run.add_argument("--commit", required=True)
    run.add_argument("--samples", type=int, default=30)
    run.add_argument("--idle-seconds", type=int, default=60)
    opts = parser.parse_args()
    if opts.action == "prepare":
        prepare(opts.source)
    elif opts.samples < 1 or opts.idle_seconds < 1:
        parser.error("sample count and idle duration must be positive")
    else:
        measure(opts)


if __name__ == "__main__":
    main()

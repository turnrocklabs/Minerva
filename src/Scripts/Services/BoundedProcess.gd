class_name BoundedProcess
extends RefCounted
## Runs an external command without blocking a frame, with optional deadline
## and cancellation.
## Await run(); the caller's frames keep going while it waits.


## Each frame drains the child's pipes and checks whether it has exited.
## A positive `timeout_s` or a true `stopped` check ends a running child.
## Returns {exit_code, output, stdout, stderr, pid} with UTF-8 streams and
## their combined output. The exit code is non-zero when it could not start (-1
## when not even spawned, and then pid is -1) or was killed (-1).
static func run(command: String, args: PackedStringArray, timeout_s: float,
		stopped: Callable = Callable()) -> Dictionary:
	var spawned: Dictionary = OS.execute_with_pipe(command, args, false)
	if spawned.is_empty():
		return {"exit_code": -1, "output": "", "stdout": "", "stderr": "", "pid": -1}
	var pid: int = spawned.pid
	var stdout := PackedByteArray()
	var stderr := PackedByteArray()
	var tree := Engine.get_main_loop() as SceneTree
	var deadline := Time.get_ticks_msec() + int(timeout_s * 1000.0) if timeout_s > 0.0 else 0
	while OS.is_process_running(pid):
		stdout.append_array(_drain(spawned.stdio))
		stderr.append_array(_drain(spawned.stderr))
		if (deadline > 0 and Time.get_ticks_msec() >= deadline) or (stopped.is_valid() and stopped.call()):
			OS.kill(pid)
			return {"exit_code": -1, "output": "", "stdout": "", "stderr": "", "pid": pid}
		await tree.process_frame
	stdout.append_array(_drain(spawned.stdio))
	stderr.append_array(_drain(spawned.stderr))
	var stdout_text := stdout.get_string_from_utf8()
	stdout.append_array(stderr)
	return {"exit_code": OS.get_process_exit_code(pid), "output": stdout.get_string_from_utf8(), "stdout": stdout_text,
		"stderr": stderr.get_string_from_utf8(), "pid": pid}


## Whatever `pipe` holds now, without waiting for more.
static func _drain(pipe: FileAccess) -> PackedByteArray:
	var available := pipe.get_length()
	return pipe.get_buffer(available) if available > 0 else PackedByteArray()

class_name MCPServerUpdater
extends RefCounted
## Brings a known MCP server's git install up to its upstream before it starts.
## Only a clean checkout that is strictly behind is fast-forwarded. Every other
## state leaves the code as it is and says why, so the server still starts.
## Blocking: run it off the main thread.

const DEPENDENCY_FILES: PackedStringArray = [
	"requirements.txt", "src/requirements.txt", "pyproject.toml",
]
const FETCH_TIMEOUT_S := 60
const LOCAL_GIT_TIMEOUT_S := 15


class Result:
	extends RefCounted
	var updated := false
	## HEAD before the update.
	var old_sha := ""
	## HEAD afterwards: the code that will start.
	var new_sha := ""
	var commits := 0
	## Why the installed code was left as it is; empty when nothing went wrong.
	var problem := ""
	## Follow-up steps the update calls for, such as reinstalling an extension.
	var notes: PackedStringArray = []

	func worth_showing() -> bool:
		return updated or not problem.is_empty() or not notes.is_empty()

	func toast_type() -> int:
		return ToastNotification.Type.SUCCESS if problem.is_empty() else ToastNotification.Type.WARNING

	func describe(display_name: String) -> String:
		var text := ""
		if updated:
			text = "%s: updated %s → %s (%d commit%s)" % [
				display_name, old_sha.left(7), new_sha.left(7), commits, "" if commits == 1 else "s"]
		elif not problem.is_empty():
			text = "%s: not updated (%s); starting %s" % [
				display_name, problem, new_sha.left(7) if not new_sha.is_empty() else "the installed copy"]
		else:
			text = "%s: up to date at %s" % [display_name, new_sha.left(7)]
		for note in notes:
			text += "\n" + note
		return text


## client_paths maps a repo-relative path to the note shown when an update
## changes it. reinstall(install_path) -> bool reinstalls dependencies; when it
## is not valid, dependency changes are left to the caller.
static func update(install_path: String, client_paths: Dictionary, reinstall: Callable) -> Result:
	var result := Result.new()
	if not DirAccess.dir_exists_absolute(install_path.path_join(".git")):
		result.problem = "not a git checkout"
		return result

	var head := _git(install_path, ["rev-parse", "HEAD"])
	if head.exit_code != 0:
		result.problem = "git is unavailable: %s" % _first_line(head)
		return result
	result.old_sha = head.stdout.strip_edges()
	result.new_sha = result.old_sha

	if not _git(install_path, ["status", "--porcelain", "--untracked-files=no"]).stdout.strip_edges().is_empty():
		result.problem = "it has local changes"
		return result
	var upstream := _git(install_path, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"])
	if upstream.exit_code != 0:
		result.problem = "its branch tracks no upstream"
		return result

	var fetch := _git(install_path, ["-c", "credential.interactive=false", "fetch", "--quiet"], FETCH_TIMEOUT_S)
	if fetch.exit_code != 0:
		result.problem = "could not check for updates: %s" % (
			"timed out" if fetch.timed_out else _first_line(fetch))
		return result

	var target := _git(install_path, ["rev-parse", "@{u}"]).stdout.strip_edges()
	if target == result.old_sha:
		return result
	if _git(install_path, ["merge-base", "--is-ancestor", "HEAD", "@{u}"]).exit_code != 0:
		result.problem = "it has commits that are not on %s" % upstream.stdout.strip_edges()
		return result

	var range_spec := "%s..%s" % [result.old_sha, target]
	var dependencies_changed := _changed(install_path, range_spec, DEPENDENCY_FILES)
	var merge := _git(install_path, ["merge", "--ff-only", "--quiet", target])
	if merge.exit_code != 0:
		result.problem = "fast-forward failed: %s" % _first_line(merge)
		return result

	if dependencies_changed and reinstall.is_valid() and not reinstall.call(install_path):
		var back := _git(install_path, ["reset", "--keep", result.old_sha])
		result.problem = "its dependencies failed to install, so it stays at the earlier version"
		if back.exit_code != 0:
			result.problem = "its dependencies failed to install and returning to %s failed: %s" % [
				result.old_sha.left(7), _first_line(back)]
			result.new_sha = target
		return result

	result.updated = true
	result.new_sha = target
	result.commits = _git(install_path, ["rev-list", "--count", range_spec]).stdout.strip_edges().to_int()
	for path in client_paths:
		if _changed(install_path, range_spec, PackedStringArray([path])):
			result.notes.append(str(client_paths[path]))
	return result


static func _changed(install_path: String, range_spec: String, paths: PackedStringArray) -> bool:
	var args := PackedStringArray(["diff", "--quiet", range_spec, "--"])
	args.append_array(paths)
	return _git(install_path, args).exit_code == 1


class GitRun:
	var exit_code := -1
	var stdout := ""
	var stderr := ""
	var timed_out := false


static func _git(install_path: String, args: PackedStringArray, timeout_s: int = LOCAL_GIT_TIMEOUT_S) -> GitRun:
	var argv: Array[String] = ["git", "-C", install_path]
	for arg in args:
		argv.append(arg)
	var raw := SetupExecutors.spawn(argv, timeout_s)
	var run := GitRun.new()
	run.exit_code = int(raw.get("exit_code", -1))
	run.stdout = str(raw.get("stdout", ""))
	run.stderr = str(raw.get("stderr", ""))
	run.timed_out = bool(raw.get("timed_out", false))
	return run


static func _first_line(run: GitRun) -> String:
	var text := run.stderr.strip_edges()
	if text.is_empty():
		text = run.stdout.strip_edges()
	if text.is_empty():
		return "exit %d" % run.exit_code
	return text.get_slice("\n", 0)

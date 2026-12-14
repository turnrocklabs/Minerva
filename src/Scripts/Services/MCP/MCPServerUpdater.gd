class_name MCPServerUpdater
extends RefCounted
## Brings a known MCP server's git install up to its upstream before it starts.
## Only a clean checkout that is strictly behind is fast-forwarded. Every other
## state leaves the code as it is and says why, so the server still starts.
## Blocking: run it off the main thread.

const DEPENDENCY_FILES: PackedStringArray = [
	"requirements.txt", "src/requirements.txt", "pyproject.toml",
]
const FETCH_TIMEOUT_S := 30
const LOCAL_GIT_TIMEOUT_S := 15


class Result:
	extends RefCounted
	var updated := false
	## HEAD before the update.
	var old_sha := ""
	## HEAD afterwards: the code that will start.
	var new_sha := ""
	## Commits the update moved forward; -1 when git could not count them.
	var commits := 0
	## Why the installed code was left as it is; empty when nothing went wrong.
	var problem := ""
	## Follow-up steps the update calls for, such as reinstalling an extension.
	var notes: PackedStringArray = []

	func worth_showing() -> bool:
		return updated or not problem.is_empty() or not notes.is_empty()

	func describe(display_name: String) -> String:
		var text := ""
		if updated:
			text = "%s: updated %s → %s" % [display_name, old_sha.left(7), new_sha.left(7)]
			if commits >= 0:
				text += " (%d commit%s)" % [commits, "" if commits == 1 else "s"]
		elif not problem.is_empty():
			text = "%s: not updated (%s); kept at %s" % [
				display_name, problem, new_sha.left(7) if not new_sha.is_empty() else "the installed copy"]
		else:
			text = "%s: up to date at %s" % [display_name, new_sha.left(7)]
		for note in notes:
			text += "\n" + note
		return text


## client_paths maps a repo-relative path to the note shown when an update
## changes it. reinstall(install_path) -> bool reinstalls dependencies; when it
## is not valid, dependency changes are left to the caller. A git step that
## cannot complete stops the update rather than being read as "no change".
static func update(install_path: String, client_paths: Dictionary, reinstall: Callable) -> Result:
	var result := Result.new()
	if not DirAccess.dir_exists_absolute(install_path.path_join(".git")):
		result.problem = "not a git checkout"
		return result

	var head := _git(install_path, ["rev-parse", "HEAD"])
	if head.exit_code != 0:
		result.problem = "git could not read it: %s" % _reason(head)
		return result
	result.old_sha = head.stdout.strip_edges()
	result.new_sha = result.old_sha

	var status := _git(install_path, ["status", "--porcelain", "--untracked-files=no"])
	if status.exit_code != 0:
		result.problem = "could not check it for local changes: %s" % _reason(status)
		return result
	if not status.stdout.strip_edges().is_empty():
		result.problem = "it has local changes"
		return result
	var upstream_run := _git(install_path, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"])
	if upstream_run.exit_code != 0:
		result.problem = "its branch tracks no upstream"
		return result
	var upstream := upstream_run.stdout.strip_edges()

	var fetch := _git(install_path, ["-c", "credential.interactive=false", "fetch", "--quiet"], FETCH_TIMEOUT_S)
	if fetch.exit_code != 0:
		result.problem = "could not check for updates: %s" % _reason(fetch)
		return result

	var target_run := _git(install_path, ["rev-parse", "@{u}"])
	if target_run.exit_code != 0:
		result.problem = "could not read %s: %s" % [upstream, _reason(target_run)]
		return result
	var target := target_run.stdout.strip_edges()
	if target == result.old_sha:
		return result
	var ancestry := _git(install_path, ["merge-base", "--is-ancestor", "HEAD", target])
	if ancestry.exit_code == 1:
		result.problem = "it has commits that are not on %s" % upstream
		return result
	if ancestry.exit_code != 0:
		result.problem = "could not compare it with %s: %s" % [upstream, _reason(ancestry)]
		return result

	var range_spec := "%s..%s" % [result.old_sha, target]
	var comparisons: Array[GitRun] = [_changed(install_path, range_spec, DEPENDENCY_FILES)]
	for path in client_paths:
		comparisons.append(_changed(install_path, range_spec, PackedStringArray([path])))
	for comparison in comparisons:
		if comparison.exit_code != 0 and comparison.exit_code != 1:
			result.problem = "could not list what %s changes: %s" % [upstream, _reason(comparison)]
			return result
	var dependencies_changed := comparisons[0].exit_code == 1
	var notes: PackedStringArray = []
	for i in client_paths.size():
		if comparisons[i + 1].exit_code == 1:
			notes.append(str(client_paths.values()[i]))

	var merge := _git(install_path, ["merge", "--ff-only", "--no-overwrite-ignore", "--quiet", target])
	if merge.exit_code != 0:
		result.problem = "fast-forward failed: %s" % _reason(merge)
		result.new_sha = _observed_head(install_path, result.new_sha)
		return result

	if dependencies_changed and reinstall.is_valid() and not reinstall.call(install_path):
		result.problem = _roll_back(install_path, result.old_sha, target, reinstall)
		result.new_sha = _observed_head(install_path, target)
		if result.new_sha == target:
			result.notes = notes
		return result

	result.updated = true
	result.new_sha = _observed_head(install_path, target)
	var count := _git(install_path, ["rev-list", "--count", range_spec])
	result.commits = count.stdout.strip_edges().to_int() if count.exit_code == 0 else -1
	result.notes = notes
	return result


## Returns the problem to report after a failed dependency install. Only a
## checkout still at the commit this update installed is moved back.
static func _roll_back(install_path: String, old_sha: String, target: String, reinstall: Callable) -> String:
	var status := _git(install_path, ["status", "--porcelain", "--untracked-files=no"])
	if _observed_head(install_path, "") != target or status.exit_code != 0 or not status.stdout.strip_edges().is_empty():
		return "its dependencies failed to install, and the checkout changed meanwhile, so it was left as found"
	var back := _git(install_path, ["reset", "--keep", old_sha])
	if back.exit_code != 0:
		return "its dependencies failed to install and returning to %s failed: %s" % [old_sha.left(7), _reason(back)]
	if not reinstall.call(install_path):
		return "its dependencies failed to install, and reinstalling the earlier version's dependencies also failed"
	return "its dependencies failed to install, so it stays at the earlier version"


static func _observed_head(install_path: String, fallback: String) -> String:
	var head := _git(install_path, ["rev-parse", "HEAD"])
	return head.stdout.strip_edges() if head.exit_code == 0 else fallback


## exit_code 1 means the paths changed in range_spec, 0 that they did not;
## anything else is a failure to compare.
static func _changed(install_path: String, range_spec: String, paths: PackedStringArray) -> GitRun:
	var args := PackedStringArray(["diff", "--quiet", range_spec, "--"])
	args.append_array(paths)
	return _git(install_path, args)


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


static func _reason(run: GitRun) -> String:
	if run.timed_out:
		return "timed out"
	var text := run.stderr.strip_edges()
	if text.is_empty():
		text = run.stdout.strip_edges()
	if text.is_empty():
		return "exit %d" % run.exit_code
	return text.get_slice("\n", 0)

extends SceneTree
## Start server's pre-start update, driven against real git repositories: a
## bare origin, an author clone that publishes commits, and the install clone
## the updater manages. One case per outcome in Docket minerva:01a2724318fd.

const Updater := preload("res://Scripts/Services/MCP/MCPServerUpdater.gd")
const EXTENSION_NOTE := "Reinstall the extension."

var passed: int = 0
var failed: int = 0
var test_root: String = ""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	test_root = ProjectSettings.globalize_path("user://mcp_server_updater_test_%d" % Time.get_ticks_usec())
	_behind_install_fast_forwards_to_upstream()
	_dependency_change_reinstalls()
	_failed_reinstall_returns_to_the_earlier_version()
	_local_changes_are_never_touched()
	_diverged_history_is_not_updated()
	_unreachable_upstream_keeps_the_installed_version()
	_remove_tree(test_root)
	print("=== Results: %d passed, %d failed ===" % [passed, failed])
	quit(1 if failed else 0)


func _behind_install_fast_forwards_to_upstream() -> void:
	var fx := _fixture("behind")
	var before := _head(fx.install)
	_publish(fx, "README.md", "v2")
	_publish(fx, "src/extension-cobrowser/content.js", "// v2")
	var calls: Array = []
	var client_paths := {"docs": "Docs changed.", "src/extension-cobrowser": EXTENSION_NOTE}
	var result := Updater.update(fx.install, client_paths, _recorder(calls, [true]))
	check("behind: updated with no problem", result.updated and result.problem == "")
	check("behind: install is now at the published head", _head(fx.install) == _head(fx.author))
	check("behind: result names both commits", result.old_sha == before and result.new_sha == _head(fx.author))
	check("behind: working files are the new ones", _read(fx.install.path_join("README.md")) == "v2")
	check("behind: unchanged dependencies are not reinstalled", calls.is_empty())
	check("behind: only the changed client path's note is returned", result.notes == PackedStringArray([EXTENSION_NOTE]))
	check("behind: the description names the move and the note",
		result.describe("Cobrowser") == "Cobrowser: updated %s → %s (2 commits)\n%s" % [
			before.left(7), result.new_sha.left(7), EXTENSION_NOTE])


func _dependency_change_reinstalls() -> void:
	var fx := _fixture("deps")
	_publish(fx, "src/requirements.txt", "fastapi==2\n")
	var calls: Array = []
	var result := Updater.update(fx.install, {}, _recorder(calls, [true]))
	check("dependencies changed: updated", result.updated)
	check("dependencies changed: reinstalled once, against the new requirements", calls == ["fastapi==2\n"])


func _failed_reinstall_returns_to_the_earlier_version() -> void:
	var fx := _fixture("deps-fail")
	var before := _head(fx.install)
	_publish(fx, "src/requirements.txt", "fastapi==2\n")
	var calls: Array = []
	var result := Updater.update(fx.install, {}, _recorder(calls, [false, true]))
	check("reinstall failed: not updated, and says the earlier version stays",
		not result.updated and result.problem == "its dependencies failed to install, so it stays at the earlier version")
	check("reinstall failed: install is back at the earlier commit", _head(fx.install) == before)
	check("reinstall failed: result says the earlier commit is kept", result.new_sha == before)
	check("reinstall failed: dependency file is the earlier one",
		_read(fx.install.path_join("src/requirements.txt")) == "fastapi==1\n")
	check("reinstall failed: new requirements tried, then the earlier ones installed again",
		calls == ["fastapi==2\n", "fastapi==1\n"])


func _local_changes_are_never_touched() -> void:
	var fx := _fixture("dirty")
	var before := _head(fx.install)
	_publish(fx, "README.md", "v2")
	_write(fx.install.path_join("README.md"), "my edit")
	var result := Updater.update(fx.install, {}, _recorder([], [true]))
	check("local changes: not updated, and says why", not result.updated and result.problem == "it has local changes")
	check("local changes: still at the installed commit", _head(fx.install) == before)
	check("local changes: the edit is kept", _read(fx.install.path_join("README.md")) == "my edit")

	var ignored := _fixture("ignored")
	var ignored_before := _head(ignored.install)
	_write(ignored.install.path_join("settings.local"), "my secret")
	_write(ignored.author.path_join(".gitignore"), "settings.local\n")
	_write(ignored.author.path_join("settings.local"), "upstream default")
	_git(ignored.author, ["add", "-f", ".gitignore", "settings.local"])
	_git(ignored.author, ["commit", "-q", "-m", "track settings"])
	_git(ignored.author, ["push", "-q"])
	_write(ignored.install.path_join(".git/info/exclude"), "settings.local\n")
	var collision := Updater.update(ignored.install, {}, _recorder([], [true]))
	check("ignored file upstream now tracks: not updated", not collision.updated and collision.problem.begins_with("fast-forward failed: "))
	check("ignored file upstream now tracks: the local file is kept",
		_read(ignored.install.path_join("settings.local")) == "my secret" and _head(ignored.install) == ignored_before)


func _diverged_history_is_not_updated() -> void:
	var fx := _fixture("diverged")
	_write(fx.install.path_join("local.txt"), "mine")
	_git(fx.install, ["add", "local.txt"])
	_git(fx.install, ["commit", "-q", "-m", "local"])
	var local_head := _head(fx.install)
	_publish(fx, "README.md", "v2")
	var result := Updater.update(fx.install, {}, _recorder([], [true]))
	check("diverged: not updated, and names the upstream",
		not result.updated and result.problem == "it has commits that are not on origin/main")
	check("diverged: the local commit stays checked out", _head(fx.install) == local_head)


func _unreachable_upstream_keeps_the_installed_version() -> void:
	var fx := _fixture("offline")
	var before := _head(fx.install)
	_git(fx.install, ["remote", "set-url", "origin", test_root.path_join("missing.git")])
	var result := Updater.update(fx.install, {}, _recorder([], [true]))
	check("unreachable upstream: not updated, and says the check failed",
		not result.updated and result.problem.begins_with("could not check for updates: "))
	check("unreachable upstream: installed commit is kept and reported", _head(fx.install) == before and result.new_sha == before)
	check("unreachable upstream: the description says where it was kept",
		result.describe("Nudge").ends_with("; kept at %s" % before.left(7)))


func _fixture(name: String) -> Dictionary:
	var root := test_root.path_join(name)
	DirAccess.make_dir_recursive_absolute(root)
	var fx := {"origin": root.path_join("origin.git"), "author": root.path_join("author"),
		"install": root.path_join("install")}
	_git(root, ["init", "-q", "--bare", "-b", "main", fx.origin])
	_git(root, ["clone", "-q", fx.origin, fx.author])
	_git(fx.author, ["symbolic-ref", "HEAD", "refs/heads/main"])
	_write(fx.author.path_join("README.md"), "v1")
	_write(fx.author.path_join("src/requirements.txt"), "fastapi==1\n")
	_write(fx.author.path_join("src/extension-cobrowser/content.js"), "// v1")
	_git(fx.author, ["add", "-A"])
	_git(fx.author, ["commit", "-q", "-m", "v1"])
	_git(fx.author, ["push", "-q", "-u", "origin", "main"])
	_git(root, ["clone", "-q", fx.origin, fx.install])
	return fx


func _publish(fx: Dictionary, relative: String, text: String) -> void:
	_write(fx.author.path_join(relative), text)
	_git(fx.author, ["add", "-A"])
	_git(fx.author, ["commit", "-q", "-m", "change " + relative])
	_git(fx.author, ["push", "-q"])


## Each call records the requirements it sees and returns the next of outcomes (the last repeats).
func _recorder(calls: Array, outcomes: Array) -> Callable:
	return func(path: String) -> bool:
		calls.append(_read(path.path_join("src/requirements.txt")))
		return outcomes[mini(calls.size(), outcomes.size()) - 1]


func _head(repo: String) -> String:
	var output: Array = []
	OS.execute("git", ["-C", repo, "rev-parse", "HEAD"], output)
	return str(output[0]).strip_edges() if not output.is_empty() else ""


func _git(dir: String, args: Array) -> void:
	var argv := PackedStringArray(["-C", dir, "-c", "user.name=Updater Test",
		"-c", "user.email=updater-test@example.invalid", "-c", "commit.gpgsign=false"])
	argv.append_array(PackedStringArray(args))
	var output: Array = []
	var code := OS.execute("git", argv, output, true)
	if code != 0:
		check("fixture: git %s" % " ".join(PackedStringArray(args)), false)
		print("\n".join(PackedStringArray(output)))


func _write(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()


func _read(path: String) -> String:
	return FileAccess.get_file_as_string(path)


func _remove_tree(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	for name in dir.get_directories():
		_remove_tree(path.path_join(name))
	for name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(name))
	DirAccess.remove_absolute(path)


func check(label: String, ok: bool) -> void:
	print(("PASS: " if ok else "FAIL: ") + label)
	if ok:
		passed += 1
	else:
		failed += 1

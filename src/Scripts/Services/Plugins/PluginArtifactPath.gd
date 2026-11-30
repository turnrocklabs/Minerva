class_name PluginArtifactPath
extends RefCounted
## Shared cross-platform artifact lookup for setup, verification and launch.

static func resolve(path: String, platform: String = "") -> String:
	if FileAccess.file_exists(path) or FileAccess.file_exists(ProjectSettings.localize_path(path)) or DirAccess.dir_exists_absolute(path):
		return path
	var windows: bool = (OS.get_name() if platform.is_empty() else platform) == "Windows"
	if windows and (FileAccess.file_exists(path + ".exe") or FileAccess.file_exists(ProjectSettings.localize_path(path + ".exe"))):
		return path + ".exe"
	return ""


## Resolve a manifest-relative path within its plugin directory.
static func resolve_relative(data_dir: String, relative: String) -> String:
	if relative.is_empty():
		return ""

	# Reject absolute paths — no leading slash, drive letter, or scheme.
	# res:// and user:// are always absolute from Godot's perspective.
	if relative.begins_with("/") or relative.begins_with("res://") \
			or relative.begins_with("user://"):
		return ""

	# Reject Windows absolute paths (e.g. "C:\..." or "C:/...").
	# A two-char prefix of letter + colon is the minimal drive-letter form.
	if relative.length() >= 2 and relative[1] == ":":
		return ""

	# Construct the joined path and canonicalise.
	var joined: String = data_dir.path_join(relative)
	var canonical: String = joined.simplify_path()

	# Canonicalise data_dir itself for the prefix check.
	var canon_dir: String = data_dir.simplify_path()
	# Ensure trailing slash for the prefix check so "data_dir_evil" doesn't
	# pass when data_dir is "data_dir".
	if not canon_dir.ends_with("/"):
		canon_dir = canon_dir + "/"

	# Reject if the result doesn't live inside data_dir.
	if not canonical.begins_with(canon_dir) and canonical != canon_dir.rstrip("/"):
		return ""

	return canonical

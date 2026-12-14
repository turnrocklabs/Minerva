class_name MCPServerInstaller
extends RefCounted
## Handles installation of MCP servers from GitHub repositories.
## Supports cross-platform installation on macOS, Linux, and Windows.

signal progress_updated(percent: float, message: String)
signal log_message(text: String, is_error: bool)
signal installation_finished(success: bool, results: Dictionary)

## Repository URLs for installable servers (delegates to MCPKnownServers)
static var REPOS: Dictionary:
	get:
		var repos := {}
		for sname in MCPKnownServers.get_names():
			var url := MCPKnownServers.get_repo_url(sname)
			if not url.is_empty():
				repos[sname] = url
		return repos

## Default ports for servers (delegates to MCPKnownServers)
static var PORTS: Dictionary:
	get:
		var ports := {}
		for sname in MCPKnownServers.get_names():
			var port := MCPKnownServers.get_default_port(sname)
			if port > 0:
				ports[sname] = port
		return ports

## Server descriptions (delegates to MCPKnownServers)
static var SERVER_DESCRIPTIONS: Dictionary:
	get:
		var descs := {}
		for sname in MCPKnownServers.get_names():
			var server := MCPKnownServers.get_server(sname)
			if server:
				descs[sname] = "%s - %s" % [server.display_name, server.description]
		return descs

## How long each Python-environment probe may run before it is killed:
## `conda info --envs` reads every environment, the others just print a line.
const CONDA_TIMEOUT_S := 10.0
const PROBE_TIMEOUT_S := 5.0
const PIP_TIMEOUT_S := 900

var _is_installing := false


func is_installing() -> bool:
	return _is_installing


## Check if required prerequisites are available
func check_prerequisites() -> Dictionary:
	var results := {
		"python": {"available": false, "version": "", "path": ""},
		"git": {"available": false, "version": ""},
		"firefox": {"available": false, "path": ""}
	}

	# Check Python
	var python_result := _check_python()
	results.python = python_result

	# Check Git
	var git_result := _check_git()
	results.git = git_result

	# Check Firefox (needed for cobrowser)
	var firefox_result := _check_firefox()
	results.firefox = firefox_result

	return results


func _check_python() -> Dictionary:
	var result := {"available": false, "version": "", "path": ""}

	# Try multiple Python executables, in order of preference
	var python_candidates: Array[String] = _get_python_candidates()

	for python_cmd in python_candidates:
		var output: Array = []
		var exit_code := OS.execute(python_cmd, ["--version"], output, true)

		if exit_code == 0 and output.size() > 0:
			var version_str: String = output[0].strip_edges()
			if version_str.begins_with("Python "):
				var clean_version: String = version_str.replace("Python ", "")

				# Check if version is 3.11+
				var version_parts: PackedStringArray = clean_version.split(".")
				if version_parts.size() >= 2:
					var major: int = version_parts[0].to_int()
					var minor: int = version_parts[1].to_int()
					if major >= 3 and minor >= 11:
						result.available = true
						result.version = clean_version
						result.path = python_cmd
						return result
					elif not result.available:
						# Store first found Python even if too old
						result.version = clean_version + " (need 3.11+)"

	return result


func _get_python_candidates() -> Array[String]:
	var candidates: Array[String] = []

	match OS.get_name():
		"Windows":
			candidates.append("python")
			candidates.append("python3")
			candidates.append("py")
		"macOS":
			# Try versioned Python first (Homebrew installs these)
			candidates.append("python3.13")
			candidates.append("python3.12")
			candidates.append("python3.11")
			# Homebrew paths
			candidates.append("/opt/homebrew/bin/python3")
			candidates.append("/usr/local/bin/python3")
			# Generic
			candidates.append("python3")
		_:  # Linux
			candidates.append("python3.13")
			candidates.append("python3.12")
			candidates.append("python3.11")
			candidates.append("python3")

	return candidates


func _check_git() -> Dictionary:
	var result := {"available": false, "version": ""}

	var output: Array = []
	var exit_code := OS.execute("git", ["--version"], output, true)

	if exit_code == 0 and output.size() > 0:
		result.available = true
		result.version = output[0].strip_edges()

	return result


func _check_firefox() -> Dictionary:
	var result := {"available": false, "path": ""}

	match OS.get_name():
		"Windows":
			# Check common installation paths
			var paths := [
				"C:\\Program Files\\Mozilla Firefox\\firefox.exe",
				"C:\\Program Files (x86)\\Mozilla Firefox\\firefox.exe"
			]
			for path in paths:
				if FileAccess.file_exists(path):
					result.available = true
					result.path = path
					break
		"macOS":
			var app_path := "/Applications/Firefox.app"
			if DirAccess.dir_exists_absolute(app_path):
				result.available = true
				result.path = app_path + "/Contents/MacOS/firefox"
		"Linux":
			var output: Array = []
			var exit_code := OS.execute("which", ["firefox"], output, true)
			if exit_code == 0 and output.size() > 0:
				result.available = true
				result.path = output[0].strip_edges()

	return result


## Install selected MCP servers to the specified base directory
func install_servers(base_path: String, servers: Array) -> Dictionary:
	if _is_installing:
		return {"success": false, "error": "Installation already in progress"}

	_is_installing = true
	var results := {
		"success": true,
		"servers": {},
		"errors": []
	}

	# Ensure base directory exists
	if not DirAccess.dir_exists_absolute(base_path):
		var err := DirAccess.make_dir_recursive_absolute(base_path)
		if err != OK:
			_is_installing = false
			results.success = false
			results.errors.append("Failed to create directory: %s" % base_path)
			installation_finished.emit(false, results)
			return results

	var total_steps := servers.size() * 3  # clone, venv, install per server
	var current_step := 0

	for server: String in servers:
		if not REPOS.has(server):
			results.errors.append("Unknown server: %s" % server)
			continue

		var server_dir := base_path.path_join(_get_server_folder_name(server))
		var server_result := {"installed": false, "path": "", "error": ""}

		# Step 1: Clone repository
		current_step += 1
		progress_updated.emit(float(current_step) / total_steps * 100.0,
			"Cloning %s repository..." % server)
		log_message.emit("Cloning %s from %s" % [server, REPOS[server]], false)

		var clone_success := _clone_repo(REPOS[server], server_dir, server)
		if not clone_success:
			server_result.error = "Failed to clone repository"
			results.servers[server] = server_result
			results.errors.append("%s: Failed to clone" % server)
			log_message.emit("ERROR: Failed to clone %s" % server, true)
			continue

		# Step 2: Create virtual environment
		current_step += 1
		progress_updated.emit(float(current_step) / total_steps * 100.0,
			"Creating virtual environment for %s..." % server)
		log_message.emit("Creating virtual environment in %s" % server_dir, false)

		var venv_success := _create_venv(server_dir)
		if not venv_success:
			server_result.error = "Failed to create virtual environment"
			results.servers[server] = server_result
			results.errors.append("%s: Failed to create venv" % server)
			log_message.emit("ERROR: Failed to create venv for %s" % server, true)
			continue

		# Step 3: Install package
		current_step += 1
		progress_updated.emit(float(current_step) / total_steps * 100.0,
			"Installing %s package..." % server)
		log_message.emit("Installing package with pip...", false)

		var install_success := install_dependencies(server_dir, server)
		if not install_success:
			server_result.error = "Failed to install package"
			results.servers[server] = server_result
			results.errors.append("%s: Failed to install" % server)
			log_message.emit("ERROR: Failed to install %s" % server, true)
			continue

		# Success
		server_result.installed = true
		server_result.path = server_dir
		results.servers[server] = server_result
		log_message.emit("Successfully installed %s" % server, false)

	# Check if any servers failed
	for server in results.servers:
		if not results.servers[server].installed:
			results.success = false
			break

	progress_updated.emit(100.0, "Installation complete")
	_is_installing = false
	installation_finished.emit(results.success, results)

	return results


func _get_server_folder_name(server: String) -> String:
	return MCPKnownServers.get_folder_name(server)


func _clone_repo(repo_url: String, target_dir: String, server_name: String) -> bool:
	if DirAccess.dir_exists_absolute(target_dir.path_join(".git")):
		log_message.emit("Repository already exists, checking for updates...", false)
		var update := MCPServerUpdater.update(target_dir, MCPKnownServers.get_client_paths(server_name), Callable())
		log_message.emit(update.describe(MCPKnownServers.get_display_name(server_name)), not update.problem.is_empty())
		return true

	# Clone fresh
	var output: Array = []
	var exit_code := OS.execute("git", ["clone", repo_url, target_dir], output, true)

	if output.size() > 0:
		for line in output:
			log_message.emit(line.strip_edges(), exit_code != 0)

	return exit_code == 0


func _create_venv(server_dir: String) -> bool:
	var python := _get_python_executable()
	var venv_path := server_dir.path_join(".venv")

	# Check if venv already exists
	if DirAccess.dir_exists_absolute(venv_path):
		log_message.emit("Virtual environment already exists", false)
		return true

	var output: Array = []
	var exit_code := OS.execute(python, ["-m", "venv", venv_path], output, true)

	if output.size() > 0:
		for line in output:
			log_message.emit(line.strip_edges(), exit_code != 0)

	return exit_code == 0


func install_dependencies(server_dir: String, server_name: String = "") -> bool:
	var pip := _get_pip_in_venv(server_dir)
	log_message.emit("Upgrading pip...", false)
	_pip(pip, ["install", "--upgrade", "pip"])

	var args: Array[String] = ["install", "-e", server_dir]
	if server_name == "cobrowser":
		# HumanWeb uses requirements.txt in src/ directory
		var requirements_path := server_dir.path_join("src").path_join("requirements.txt")
		if not FileAccess.file_exists(requirements_path):
			log_message.emit("ERROR: requirements.txt not found at " + requirements_path, true)
			return false
		log_message.emit("Installing from requirements.txt...", false)
		args = ["install", "-r", requirements_path]
	return _pip(pip, args)


func _pip(pip: String, args: Array[String]) -> bool:
	var argv: Array[String] = [pip]
	argv.append_array(args)
	var run: Dictionary = SetupExecutors.spawn(argv, PIP_TIMEOUT_S)
	var ok: bool = run.get("exit_code", -1) == 0
	for stream: String in [str(run.get("stdout", "")), str(run.get("stderr", ""))]:
		for line: String in stream.split("\n", false):
			if not line.strip_edges().is_empty():
				log_message.emit(line.strip_edges(), not ok)
	if run.get("timed_out", false):
		log_message.emit("pip did not finish within %d s" % PIP_TIMEOUT_S, true)
	return ok


func _get_python_executable() -> String:
	# Find a suitable Python 3.11+ executable
	var candidates: Array[String] = _get_python_candidates()

	for python_cmd in candidates:
		var output: Array = []
		var exit_code := OS.execute(python_cmd, ["--version"], output, true)

		if exit_code == 0 and output.size() > 0:
			var version_str: String = output[0].strip_edges()
			if version_str.begins_with("Python "):
				var clean_version: String = version_str.replace("Python ", "")
				var version_parts: PackedStringArray = clean_version.split(".")
				if version_parts.size() >= 2:
					var major: int = version_parts[0].to_int()
					var minor: int = version_parts[1].to_int()
					if major >= 3 and minor >= 11:
						return python_cmd

	# Fallback to generic python3
	match OS.get_name():
		"Windows":
			return "python"
		_:
			return "python3"


func _get_pip_in_venv(server_dir: String) -> String:
	var venv_path := server_dir.path_join(".venv")
	match OS.get_name():
		"Windows":
			return venv_path.path_join("Scripts").path_join("pip.exe")
		_:
			return venv_path.path_join("bin").path_join("pip")


func _get_python_in_venv(server_dir: String) -> String:
	var venv_path := server_dir.path_join(".venv")
	match OS.get_name():
		"Windows":
			return venv_path.path_join("Scripts").path_join("python.exe")
		_:
			return venv_path.path_join("bin").path_join("python")


## Detect available Python environments on the system: conda environments
## (`conda info --envs`) and the system python. Each probe runs an external
## tool, which can hang (an app-execution alias, a slow conda), so each is
## bounded (BoundedProcess.run) and none blocks a frame; await the result.
## Returns Array of {name: String, path: String, type: String ("conda"|"system"|"venv")}
static func detect_python_environments() -> Array[Dictionary]:
	var envs: Array[Dictionary] = []

	# Detect conda environments
	# Try bare "conda" first, then common absolute paths (Godot may not have full PATH)
	var conda: Dictionary = {}
	var conda_candidates: Array[String] = ["conda"]
	match OS.get_name():
		"Linux":
			var home := OS.get_environment("HOME")
			conda_candidates.append_array([
				home.path_join("anaconda3/bin/conda"),
				home.path_join("miniconda3/bin/conda"),
				"/opt/conda/bin/conda",
			])
		"macOS":
			var home := OS.get_environment("HOME")
			conda_candidates.append_array([
				home.path_join("anaconda3/bin/conda"),
				home.path_join("miniconda3/bin/conda"),
				"/opt/homebrew/bin/conda",
			])
	for conda_cmd in conda_candidates:
		conda = await BoundedProcess.run(conda_cmd, ["info", "--envs"], CONDA_TIMEOUT_S)
		if conda.exit_code == 0 and not conda.output.is_empty():
			break
	if conda.get("exit_code", -1) == 0 and not conda.output.is_empty():
		var lines: PackedStringArray = conda.output.split("\n")
		for line in lines:
			var stripped := line.strip_edges()
			if stripped.is_empty() or stripped.begins_with("#"):
				continue
			# Format: "envname    /path/to/env" or "envname  *  /path/to/env"
			var parts := stripped.split(" ", false)
			if parts.size() >= 1:
				var env_name: String = parts[0]
				# Last part is the path (skip * marker)
				var env_path: String = parts[parts.size() - 1]
				var python_bin: String
				if OS.get_name() == "Windows":
					python_bin = env_path.path_join("python.exe")
				else:
					python_bin = env_path.path_join("bin/python")
				if FileAccess.file_exists(python_bin):
					envs.append({
						"name": "conda:%s" % env_name,
						"path": python_bin,
						"type": "conda"
					})

	# Detect system python
	var sys_python: String = await _find_system_python()
	if not sys_python.is_empty():
		envs.append({
			"name": "System python",
			"path": sys_python,
			"type": "system"
		})

	return envs


## Find system python (not in a venv/conda), bounded like detect_python_environments.
static func _find_system_python() -> String:
	var candidates: Array[String] = []
	match OS.get_name():
		"Windows":
			candidates = ["python", "python3"]
		"macOS":
			candidates = ["python3.13", "python3.12", "python3.11",
				"/opt/homebrew/bin/python3", "/usr/local/bin/python3", "python3"]
		_:
			candidates = ["python3.13", "python3.12", "python3.11", "python3"]

	for python_cmd in candidates:
		var version: Dictionary = await BoundedProcess.run(python_cmd, ["--version"], PROBE_TIMEOUT_S)
		if version.exit_code == 0 and not version.output.is_empty():
			var version_str: String = version.output.strip_edges()
			if version_str.begins_with("Python 3."):
				# Get full path via which/where
				var which_cmd := "where" if OS.get_name() == "Windows" else "which"
				var located: Dictionary = await BoundedProcess.run(which_cmd, [python_cmd], PROBE_TIMEOUT_S)
				if located.exit_code == 0 and not located.output.is_empty():
					return located.output.strip_edges()
				return python_cmd
	return ""


## Get the command to start a server
func get_startup_command(server: String, install_path: String) -> Dictionary:
	if install_path.is_empty():
		return {}

	# Resolve python: MCPConfig preference > venv > system
	var config := MCPConfig.new()
	config.load_config()
	var python := config.get_python_for_server(server)
	if python.is_empty():
		python = _get_python_executable()

	# Resolve port from config
	var port: int = config.get_server_port(server)

	var known := MCPKnownServers.get_server(server)
	if not known:
		return {}

	var args: Array = ["-m", known.startup_module]
	args.append_array(known.startup_args)
	# Append port for servers that need it
	if server != "nudge":
		args.append("--port")
		args.append(str(port))

	return {
		"command": python,
		"args": args,
		"cwd": install_path,
		"port": port
	}


## Get platform-specific installation instructions for missing prerequisites
static func get_install_instructions(prerequisite: String) -> String:
	match prerequisite:
		"python":
			match OS.get_name():
				"macOS":
					return "Install Python 3.11+ from python.org or via Homebrew:\n  brew install python@3.11"
				"Linux":
					return "Install Python 3.11+:\n  sudo apt install python3.11 python3.11-venv  (Debian/Ubuntu)\n  sudo dnf install python3.11  (Fedora)"
				"Windows":
					return "Install Python 3.11+ from python.org\nMake sure to check 'Add Python to PATH' during installation"
		"git":
			match OS.get_name():
				"macOS":
					return "Install Git via Xcode Command Line Tools:\n  xcode-select --install\nor via Homebrew:\n  brew install git"
				"Linux":
					return "Install Git:\n  sudo apt install git  (Debian/Ubuntu)\n  sudo dnf install git  (Fedora)"
				"Windows":
					return "Install Git from git-scm.com"
		"firefox":
			match OS.get_name():
				"macOS":
					return "Install Firefox from mozilla.org or:\n  brew install --cask firefox"
				"Linux":
					return "Install Firefox:\n  sudo apt install firefox  (Debian/Ubuntu)\n  sudo dnf install firefox  (Fedora)"
				"Windows":
					return "Install Firefox from mozilla.org"

	return "Please install %s manually" % prerequisite

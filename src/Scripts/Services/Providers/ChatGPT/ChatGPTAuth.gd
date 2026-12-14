class_name ChatGPTAuth
extends RefCounted
## Handles OAuth PKCE authentication against ChatGPT accounts.
## Based on the opencode-openai-codex-auth plugin's OAuth flow.

const CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
const AUTHORIZE_URL = "https://auth.openai.com/oauth/authorize"
const TOKEN_URL = "https://auth.openai.com/oauth/token"
const REDIRECT_URI = "http://localhost:1455/auth/callback"
const SCOPE = "openid profile email offline_access"
const CALLBACK_PORT = 1455

const JWT_CLAIM_PATH = "https://api.openai.com/auth"

class TokenRefresh extends RefCounted:
	signal finished(success: bool)

## Stored auth state
var access_token: String = ""
var refresh_token: String = ""
var expires_at: int = 0  # Unix timestamp in milliseconds
var account_id: String = ""
## Changes on sign-in, disconnect or an identity change. Token rotation alone
## does not change the connection.
var connection_generation: int = 0
var _token_refresh: TokenRefresh

## PKCE state (during auth flow)
var _code_verifier: String = ""
var _state: String = ""
var _tcp_server: TCPServer = null

## Whether we're currently in an auth flow
var _auth_in_progress: bool = false

signal auth_completed(success: bool, error_message: String)
signal auth_status_changed(connected: bool)


func is_authenticated() -> bool:
	return not access_token.is_empty() and not account_id.is_empty()


func get_status_text() -> String:
	if not is_authenticated():
		return "Not connected"
	var expires_str := Time.get_datetime_string_from_unix_time(int(expires_at / 1000.0), true)
	return "Connected (expires %s)" % expires_str


## Load stored tokens from encrypted config file
func load_tokens() -> void:
	var config: ConfigFile = SingletonObject.preferences_popup.config_file
	var saved_access_token: String = config.get_value("CHATGPT_AUTH", "access_token", "")
	var saved_refresh_token: String = config.get_value("CHATGPT_AUTH", "refresh_token", "")
	var saved_account_id: String = config.get_value("CHATGPT_AUTH", "account_id", "")
	var changed := access_token != saved_access_token or refresh_token != saved_refresh_token or account_id != saved_account_id
	access_token = saved_access_token
	refresh_token = saved_refresh_token
	expires_at = config.get_value("CHATGPT_AUTH", "expires_at", 0)
	account_id = saved_account_id
	if changed:
		_connection_changed()


## Save tokens to encrypted config file
func save_tokens() -> void:
	var config: ConfigFile = SingletonObject.preferences_popup.config_file
	config.set_value("CHATGPT_AUTH", "access_token", access_token)
	config.set_value("CHATGPT_AUTH", "refresh_token", refresh_token)
	config.set_value("CHATGPT_AUTH", "expires_at", expires_at)
	config.set_value("CHATGPT_AUTH", "account_id", account_id)
	config.save_encrypted_pass("user://Preferences.agent", OS.get_unique_id())


## Clear stored tokens
func disconnect_account() -> void:
	access_token = ""
	refresh_token = ""
	expires_at = 0
	account_id = ""
	save_tokens()
	_connection_changed()


func _connection_changed() -> void:
	connection_generation += 1
	_token_refresh = null
	auth_status_changed.emit(is_authenticated())


## Start the OAuth PKCE flow: generate PKCE, open browser, listen for callback
func start_auth_flow(scene_tree: SceneTree) -> void:
	if _auth_in_progress:
		return
	_auth_in_progress = true

	# Generate PKCE verifier and challenge
	var crypto := Crypto.new()
	var random_bytes := crypto.generate_random_bytes(32)
	_code_verifier = _base64url_encode(random_bytes)

	var hash_ctx := HashingContext.new()
	hash_ctx.start(HashingContext.HASH_SHA256)
	hash_ctx.update(_code_verifier.to_utf8_buffer())
	var challenge_hash := hash_ctx.finish()
	var code_challenge := _base64url_encode(challenge_hash)

	# Generate random state
	_state = _base64url_encode(crypto.generate_random_bytes(16))

	# Build authorization URL
	var params := {
		"response_type": "code",
		"client_id": CLIENT_ID,
		"redirect_uri": REDIRECT_URI,
		"scope": SCOPE,
		"code_challenge": code_challenge,
		"code_challenge_method": "S256",
		"state": _state,
		"id_token_add_organizations": "true",
		"codex_cli_simplified_flow": "true",
		"originator": "codex_cli_rs",
	}
	var query_parts := PackedStringArray()
	for key in params:
		query_parts.append("%s=%s" % [key, params[key].uri_encode()])
	var auth_url := "%s?%s" % [AUTHORIZE_URL, "&".join(query_parts)]

	# Start TCP server for callback
	_tcp_server = TCPServer.new()
	var err := _tcp_server.listen(CALLBACK_PORT)
	if err != OK:
		print("[ChatGPTAuth] Could not bind to port %d, error: %s" % [CALLBACK_PORT, err])
		_auth_in_progress = false
		auth_completed.emit(false, "Could not bind to port %d. Close any other app using that port and try again." % CALLBACK_PORT)
		return

	# Open browser
	OS.shell_open(auth_url)
	print("[ChatGPTAuth] Opened browser for OAuth login")

	# Poll for callback in background
	_poll_for_callback(scene_tree)


## Poll the TCP server for the OAuth callback
func _poll_for_callback(scene_tree: SceneTree) -> void:
	var timeout_secs := 300.0  # 5 minute timeout
	var elapsed := 0.0

	while elapsed < timeout_secs:
		await scene_tree.process_frame
		elapsed += scene_tree.root.get_process_delta_time()

		if _tcp_server == null:
			break

		if not _tcp_server.is_connection_available():
			continue

		var connection := _tcp_server.take_connection()
		if connection == null:
			continue

		# Wait for data
		var data := ""
		var read_timeout := 0.0
		while read_timeout < 5.0:
			if connection.get_available_bytes() > 0:
				data += connection.get_utf8_string(connection.get_available_bytes())
				if "\r\n\r\n" in data:
					break
			await scene_tree.process_frame
			read_timeout += scene_tree.root.get_process_delta_time()

		# Parse the HTTP request to extract code and state
		var code := ""
		var state := ""
		var first_line := data.split("\n")[0] if not data.is_empty() else ""
		# GET /auth/callback?code=XXX&state=YYY HTTP/1.1
		if "?" in first_line:
			var query_string: String = first_line.split("?")[1].split(" ")[0]
			for param in query_string.split("&"):
				var kv := param.split("=", true, 2)
				if kv.size() == 2:
					if kv[0] == "code":
						code = kv[1].uri_decode()
					elif kv[0] == "state":
						state = kv[1].uri_decode()

		# Send response HTML
		var html := "<html><body><h1>Authentication Successful</h1><p>You can close this tab and return to Minerva.</p></body></html>"
		var response := "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [html.length(), html]
		connection.put_data(response.to_utf8_buffer())
		# Give the browser a moment to receive the response
		await scene_tree.create_timer(0.2).timeout
		connection.disconnect_from_host()

		# Cleanup server
		_tcp_server.stop()
		_tcp_server = null

		# Validate state
		if state != _state:
			_auth_in_progress = false
			auth_completed.emit(false, "OAuth state mismatch. Please try again.")
			return

		if code.is_empty():
			_auth_in_progress = false
			auth_completed.emit(false, "No authorization code received.")
			return

		# Exchange code for tokens
		await _exchange_code(code, scene_tree)
		return

	# Timeout
	if _tcp_server != null:
		_tcp_server.stop()
		_tcp_server = null
	_auth_in_progress = false
	auth_completed.emit(false, "Authentication timed out. Please try again.")


## Exchange authorization code for tokens
func _exchange_code(code: String, scene_tree: SceneTree) -> void:
	var generation := connection_generation
	var http := HTTPRequest.new()
	scene_tree.root.add_child(http)

	var body := "grant_type=authorization_code&client_id=%s&code=%s&code_verifier=%s&redirect_uri=%s" % [
		CLIENT_ID.uri_encode(),
		code.uri_encode(),
		_code_verifier.uri_encode(),
		REDIRECT_URI.uri_encode(),
	]

	var error := http.request(
		TOKEN_URL,
		["Content-Type: application/x-www-form-urlencoded"],
		HTTPClient.METHOD_POST,
		body,
	)

	if error != OK:
		http.queue_free()
		_auth_in_progress = false
		auth_completed.emit(false, "Failed to send token exchange request.")
		return

	var result: Array = await http.request_completed
	http.queue_free()
	if generation != connection_generation:
		_auth_in_progress = false
		auth_completed.emit(false, "ChatGPT connection changed. Please reconnect.")
		return

	var response_code: int = result[1]
	var response_body: PackedByteArray = result[3]

	if response_code < 200 or response_code > 299:
		_token_exchange_failed(response_code, response_body)
		return

	var json = JSON.parse_string(response_body.get_string_from_utf8())
	if json == null or not json is Dictionary:
		_auth_in_progress = false
		auth_completed.emit(false, "Invalid token response.")
		return

	var token_data: Dictionary = json
	var new_access_token := _string_field(token_data, "access_token")
	var new_refresh_token := _string_field(token_data, "refresh_token")

	if new_access_token.is_empty() or new_refresh_token.is_empty():
		_auth_in_progress = false
		auth_completed.emit(false, "Token response missing required fields.")
		return

	# Decode JWT to extract account ID
	var new_account_id := _extract_account_id(new_access_token)
	if new_account_id.is_empty():
		_auth_in_progress = false
		auth_completed.emit(false, "Authentication succeeded but could not extract account ID from token. The token format may have changed.")
		return

	access_token = new_access_token
	refresh_token = new_refresh_token
	account_id = new_account_id
	expires_at = _token_expiry(token_data.get("expires_in"))
	save_tokens()
	_auth_in_progress = false
	_connection_changed()
	auth_completed.emit(true, "")


func _token_exchange_failed(response_code: int, response_body: PackedByteArray) -> void:
	_auth_in_progress = false
	var error_code: String = "unknown_error"
	var response: Variant = JSON.parse_string(response_body.get_string_from_utf8())
	if response is Dictionary:
		var response_data: Dictionary = response
		var raw_code: Variant = response_data.get("error")
		if raw_code is Dictionary:
			var error_data: Dictionary = raw_code
			raw_code = error_data.get("code")
		# Error bodies are untrusted and may contain credentials even in an
		# error field. Only standard OAuth error identifiers reach the log.
		if raw_code is String and raw_code in ["invalid_request", "invalid_client", "invalid_grant",
				"unauthorized_client", "unsupported_grant_type", "invalid_scope", "access_denied",
				"server_error", "temporarily_unavailable"]:
			error_code = raw_code
	print("[ChatGPTAuth] Token exchange failed: HTTP %d (%s)" % [response_code, error_code])
	auth_completed.emit(false, "Token exchange failed (HTTP %d)." % response_code)


## Refresh the access token if it's about to expire (within 5 minutes)
func ensure_valid_token(scene_tree: SceneTree) -> bool:
	if not is_authenticated():
		return false

	var now_ms := int(Time.get_unix_time_from_system() * 1000)
	var five_min_ms := 5 * 60 * 1000

	if now_ms < (expires_at - five_min_ms):
		return true  # Token is still valid

	if refresh_token.is_empty():
		return false
	if _token_refresh != null:
		var pending := _token_refresh
		return await pending.finished

	var generation := connection_generation
	var refresh := TokenRefresh.new()
	_token_refresh = refresh
	var success := await _refresh_access_token(scene_tree, generation)
	if _token_refresh == refresh:
		_token_refresh = null
	refresh.finished.emit(success)
	return success


func _refresh_access_token(scene_tree: SceneTree, generation: int) -> bool:
	var http := HTTPRequest.new()
	http.timeout = 15.0
	scene_tree.root.add_child(http)

	var body := "grant_type=refresh_token&refresh_token=%s&client_id=%s" % [
		refresh_token.uri_encode(),
		CLIENT_ID.uri_encode(),
	]

	var error := http.request(
		TOKEN_URL,
		["Content-Type: application/x-www-form-urlencoded"],
		HTTPClient.METHOD_POST,
		body,
	)

	if error != OK:
		http.queue_free()
		return false

	var result: Array = await http.request_completed
	http.queue_free()
	if generation != connection_generation:
		return false

	var response_code: int = result[1]
	var response_body: PackedByteArray = result[3]

	if response_code < 200 or response_code > 299:
		print("[ChatGPTAuth] Token refresh failed: HTTP %d" % response_code)
		return false

	var json = JSON.parse_string(response_body.get_string_from_utf8())
	if json == null or not json is Dictionary:
		return false

	var token_data: Dictionary = json
	var new_access_token := _string_field(token_data, "access_token")
	if new_access_token.is_empty():
		return false

	var new_account_id := _extract_account_id(new_access_token)
	var old_subject := _string_field(_token_claims(access_token), "sub")
	var new_subject := _string_field(_token_claims(new_access_token), "sub")
	if not old_subject.is_empty() and new_subject != old_subject:
		return false
	var workspace_changed := not new_account_id.is_empty() and new_account_id != account_id
	var new_refresh_token := _string_field(token_data, "refresh_token")
	access_token = new_access_token
	if not new_refresh_token.is_empty():
		refresh_token = new_refresh_token
	expires_at = _token_expiry(token_data.get("expires_in"))
	if not new_account_id.is_empty():
		account_id = new_account_id

	save_tokens()
	if workspace_changed:
		_connection_changed()
		return false
	print("[ChatGPTAuth] Token refreshed successfully")
	return true


func _token_expiry(seconds: Variant) -> int:
	var duration: int = 0
	if seconds is int:
		duration = seconds
	elif seconds is float:
		var numeric_seconds: float = seconds
		duration = int(numeric_seconds)
	return int(Time.get_unix_time_from_system() * 1000) + duration * 1000


## Extract chatgpt_account_id from JWT access token
func _extract_account_id(token: String) -> String:
	var raw_claim: Variant = _token_claims(token).get(JWT_CLAIM_PATH, {})
	if not raw_claim is Dictionary:
		return ""
	var auth_claim: Dictionary = raw_claim
	for field: String in ["chatgpt_account_id", "account_id", "organization_id"]:
		var value := _string_field(auth_claim, field)
		if not value.is_empty():
			return value
	var raw_orgs: Variant = auth_claim.get("organizations", [])
	if raw_orgs is Array:
		var orgs: Array = raw_orgs
		if not orgs.is_empty() and orgs[0] is Dictionary:
			var organization: Dictionary = orgs[0]
			return _string_field(organization, "id")
	return ""


func _string_field(data: Dictionary, key: String) -> String:
	var value: Variant = data.get(key)
	return value if value is String else ""


func _token_claims(token: String) -> Dictionary:
	var parts := token.split(".")
	if parts.size() < 2:
		return {}

	# Base64url decode the payload
	var payload_b64 := parts[1]
	# Add padding if needed
	var remainder := payload_b64.length() % 4
	if remainder > 0:
		payload_b64 += "=".repeat(4 - remainder)
	# Replace URL-safe chars
	payload_b64 = payload_b64.replace("-", "+").replace("_", "/")

	var decoded := Marshalls.base64_to_raw(payload_b64)
	if decoded.is_empty():
		return {}
	var payload: Variant = JSON.parse_string(decoded.get_string_from_utf8())
	return payload if payload is Dictionary else {}


## Base64url encode (no padding, URL-safe)
func _base64url_encode(data: PackedByteArray) -> String:
	var b64 := Marshalls.raw_to_base64(data)
	# Make URL-safe: replace + with -, / with _, remove padding =
	b64 = b64.replace("+", "-").replace("/", "_").rstrip("=")
	return b64

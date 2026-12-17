extends SceneTree
## Exercise the ordinary local chat provider over loopback with no paid calls.

var _passed := 0
var _failed := 0


func _init() -> void:
	await process_frame
	await _run()
	print("=== Results: %d passed, %d failed ===" % [_passed, _failed])
	quit(0 if _failed == 0 else 1)


func _run() -> void:
	var server := TCPServer.new()
	var listen_error := server.listen(0, "127.0.0.1")
	_check(listen_error == OK, "loopback listener started")
	if listen_error != OK:
		return

	var singleton = root.get_node("SingletonObject")
	var provider = load("res://Scripts/Services/Providers/LocalProvider.gd").new()
	provider.BASE_URL = "http://127.0.0.1:%d" % server.get_local_port()
	provider.owner_history_id = "provider-timeout-probe"
	singleton.config_file.set_value("Models", "Timeouts", {provider.model_name: 180.0})
	root.add_child(provider)

	var replies: Array = []
	_turn(provider, replies)
	var peer := await _request_peer(server)
	_check(peer != null, "chat POST reached the listener")
	if peer == null:
		provider.cancel_active_resquests()
		provider.queue_free()
		server.stop()
		return

	var original_scale := Engine.time_scale
	Engine.time_scale = 240.0
	await create_timer(200.0).timeout
	Engine.time_scale = original_scale
	_check(replies.is_empty(), "chat remains pending after 200 simulated seconds with an old 180 s preference")
	var body := JSON.stringify({
		"id": "local-reply",
		"choices": [{"message": {"role": "assistant", "content": "loopback answer"}, "finish_reason": "stop"}],
		"usage": {"prompt_tokens": 1, "completion_tokens": 1},
	})
	peer.put_data(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [
		body.to_utf8_buffer().size(), body]).to_utf8_buffer())
	await _wait_for_reply(replies)
	_check(replies.size() == 1 and replies[0].text == "loopback answer", "the real chat reply completes")
	peer.disconnect_from_host()

	replies.clear()
	_turn(provider, replies)
	peer = await _request_peer(server)
	_check(peer != null, "second chat reached the listener")
	singleton.stop_all_requests.emit(provider.owner_history_id)
	await _wait_for_reply(replies)
	_check(replies.size() == 1 and replies[0].error == "Request cancelled.", "Stop settles an active chat")
	if peer != null:
		peer.disconnect_from_host()

	replies.clear()
	_turn(provider, replies)
	singleton.stop_all_requests.emit(provider.owner_history_id)
	await _wait_for_reply(replies)
	_check(replies.size() == 1 and replies[0].error == "Request cancelled." and not server.is_connection_available(),
		"Stop prevents a queued chat POST from starting")
	provider.queue_free()
	server.stop()


func _turn(provider: Node, replies: Array) -> void:
	replies.append(await provider.call("generate_content", [{"role": "user", "content": "loopback test"}]))


func _request_peer(server: TCPServer) -> StreamPeerTCP:
	var deadline := Time.get_ticks_msec() + 5000
	var peer: StreamPeerTCP
	while Time.get_ticks_msec() < deadline:
		if peer == null and server.is_connection_available():
			peer = server.take_connection()
		if peer != null:
			peer.poll()
			var available := peer.get_available_bytes()
			if available > 0:
				peer.get_data(available)
				return peer
		await process_frame
	return null


func _wait_for_reply(replies: Array) -> void:
	var deadline := Time.get_ticks_msec() + 5000
	while replies.is_empty() and Time.get_ticks_msec() < deadline:
		await process_frame


func _check(ok: bool, label: String) -> void:
	if ok:
		_passed += 1
		print("PASS: " + label)
	else:
		_failed += 1
		printerr("FAIL: " + label)

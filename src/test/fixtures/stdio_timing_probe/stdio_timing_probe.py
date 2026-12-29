#!/usr/bin/env python3
"""Minimal MCP stdio fixture for connection-layer concurrency testing.

This fixture exercises Minerva's MCP-over-stdio connection layer when several
tool calls are in flight on a single connection at once. Its --profile modes
also exercise modern discovery, legacy fallback, late replies, and startup
budget exhaustion. Tools:

  echo         returns its arguments immediately.
  sleep        waits "ms" milliseconds, then replies with a confirmation.
  never_reply  accepts the call and deliberately never sends a response.
  emit_stray   emits an unsolicited JSON-RPC response with an unmatched id,
               then also replies normally to the actual call.

CONCURRENCY MODEL
-----------------
The reader MUST NOT block while a slow tool (sleep) is pending, otherwise the
fixture cannot accept the additional in-flight requests the tests depend on.

This is implemented with asyncio:

  * A single reader task (`reader_loop`) runs `await loop.run_in_executor(...)`
    on each blocking `stdin.readline()`. The blocking read happens on a thread
    pool worker, so the asyncio event loop itself is never blocked. As soon as
    a full JSON-RPC frame is parsed, the request is dispatched as its OWN
    asyncio task (`asyncio.create_task`) and the reader immediately loops back
    to read the next frame.

  * Each request's handler is an independent coroutine. `sleep` uses
    `await asyncio.sleep(...)` (a NON-blocking yield) so it suspends only that
    one task; the reader task and every other request task keep running. As a
    result responses are produced independently and may be written OUT of
    arrival order (instant echoes reply long before a concurrent sleep).

  * stdout is shared mutable state, so every write goes through `send()` which
    holds an `asyncio.Lock` for the duration of the write+flush. This
    serializes frames so concurrent responders cannot interleave/corrupt JSON.

NO blocking sleep ever sits on the reader path: the reader only awaits the
thread-pooled readline, and `sleep` uses `asyncio.sleep`, never `time.sleep`.
"""
import asyncio
import argparse
import json
import os
import sys

# stdout is shared; serialize all writes so frames never interleave.
_write_lock = asyncio.Lock()
_exit_release = asyncio.Event()
MODE = "legacy"
CATALOG_REQUESTS = 0
ECHO_CALLS = 0
_catalog_release = asyncio.Event()
CANCELLED_IDS = []
INITIALIZE_PARAMS = {}


async def send(msg):
    """Write one JSON-RPC frame to stdout under a lock (newline-delimited)."""
    async with _write_lock:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


async def send_raw(line):
    """Write an intentional raw-number fixture without Python float coercion."""
    async with _write_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


TOOLS = [
    {"name": "echo", "description": "Returns its arguments immediately.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "sleep", "description": "Waits 'ms' milliseconds, then confirms.",
     "inputSchema": {"type": "object", "properties": {
         "ms": {"type": "integer", "description": "Delay in milliseconds."}},
      "required": ["ms"]}},
    {"name": "never_reply",
     "description": "Accepts the call and never sends a response.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "emit_stray",
     "description": "Emits an unmatched-id response, then replies normally.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "cancellations",
     "description": "Returns the modern request IDs cancelled by the client.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "stderr_line",
     "description": "Writes paced diagnostic lines before returning normally.",
     "inputSchema": {"type": "object", "properties": {
         "index": {"type": "integer"}, "text": {"type": "string"},
         "count": {"type": "integer"}}, "required": ["index"]}},
    {"name": "session",
     "description": "Returns legacy initialization state.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "precision_loss",
     "description": "Returns a decimal Godot cannot decode losslessly.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "error_precision_loss",
     "description": "Returns an RPC error with a lossy decimal in error data.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "large_numeric",
     "description": "Returns enough numeric data to keep raw validation observable.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "nested_precision_loss",
     "description": "Returns a lossy number only inside a JSON text part.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "canonical_decimal",
     "description": "Returns a canonical decimal Godot rounds by multiple ULPs.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "scalar_precision_loss",
     "description": "Returns an unsafe integer as the entire JSON text part.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "input_required",
     "description": "Returns a modern elicitation result.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "typed_input",
     "description": "Requires a native integer argument.",
     "inputSchema": {"type": "object", "properties": {
         "count": {"type": "integer"}}, "required": ["count"]}},
    {"name": "requires_output",
     "description": "Declares structured output the fixture does not satisfy.",
     "inputSchema": {"type": "object", "properties": {}, "required": []},
     "outputSchema": {"type": "object", "properties": {
         "ok": {"type": "boolean"}}, "required": ["ok"]}},
    {"name": "success_false_valid_output",
     "description": "Returns a successful wire result whose text says success false.",
     "inputSchema": {"type": "object", "properties": {}, "required": []},
     "outputSchema": {"type": "object", "properties": {
         "ok": {"type": "boolean"}}, "required": ["ok"]}},
    {"name": "invalid_input_root",
     "description": "Uses a Boolean root where Tool requires an object schema.",
     "inputSchema": True},
    {"name": "invalid_output_root",
     "description": "Uses a Boolean output root where Tool requires an object schema.",
     "inputSchema": {"type": "object", "properties": {}, "required": []},
     "outputSchema": True},
    {"name": "capability_direct",
     "description": "Returns one directly adapted capability request.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "capability_nested",
     "description": "Returns a capability request inside a second JSON string.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "capability_two",
     "description": "Returns two capability requests for ownership tests.",
     "inputSchema": {"type": "object", "properties": {}, "required": []}},
    {"name": "valid_output",
     "description": "Returns structured output matching its declaration.",
     "inputSchema": {"type": "object", "properties": {}, "required": []},
     "outputSchema": {"type": "object", "properties": {
         "ok": {"type": "boolean"}}, "required": ["ok"]}},
    {"name": "valid_array_output",
     "description": "Returns structured array output allowed by Tool.outputSchema.",
     "inputSchema": {"type": "object", "properties": {}, "required": []},
     "outputSchema": {"type": "array", "items": {"type": "integer"}}},
    {"name": "error_missing_output",
     "description": "Returns isError without structured output.",
     "inputSchema": {"type": "object", "properties": {}, "required": []},
     "outputSchema": {"type": "object", "properties": {
         "ok": {"type": "boolean"}}, "required": ["ok"]}},
]


def _text_result(req_id, payload):
    """Build a standard MCP tools/call result envelope."""
    result = {"content": [{"type": "text", "text": json.dumps(payload)}],
              "structuredContent": {"fixture": "preserved"},
              "futureField": {"kept": True}}
    if MODE == "modern":
        result["resultType"] = "complete"
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


async def handle_tools_call(req_id, name, args):
    """Independent coroutine: produces this request's response after its delay.

    Runs as its own asyncio task, so suspending here (await asyncio.sleep)
    never stalls the reader or any sibling request.
    """
    global ECHO_CALLS
    if name == "catalog_count":
        await send(_text_result(req_id, {"catalog_requests": CATALOG_REQUESTS, "echo_calls": ECHO_CALLS}))
    elif name in ("exit", "stdout_eof_exit"):
        await send(_text_result(req_id, {"exiting": True}))
        if args.get("wait_for_release", False):
            await _exit_release.wait()
        if name == "stdout_eof_exit":
            os.close(sys.stdout.fileno())
        # Keep the early-EOF process alive after stdout closes.
        await asyncio.sleep(0.2)
        os._exit(int(args.get("code", 0)))
    elif name == "overflow_exit":
        sys.stdout.write("x" * (64 * 1024 * 1024))
        sys.stdout.flush()
        os._exit(0)
    elif name == "echo":
        # Reply immediately with the arguments echoed back.
        ECHO_CALLS += 1
        await send(_text_result(req_id, {"success": True, "echo": args}))

    elif name == "sleep":
        ms = args.get("ms", 0)
        try:
            ms = int(ms)
        except (TypeError, ValueError):
            ms = 0
        # Clamp to [0, 600000] ms so a typo'd value can't hang the fixture past any test budget.
        ms = min(max(ms, 0), 600000)
        # NON-blocking yield: suspends only this task for `ms` milliseconds.
        await asyncio.sleep(ms / 1000.0)
        await send(_text_result(req_id, {
            "success": True, "slept_ms": ms, "message": "sleep complete"}))

    elif name == "never_reply":
        # Deliberately send nothing. The task simply ends; the request stays
        # pending forever so the host's timeout path can be exercised.
        return

    elif name == "large_numeric":
        await send(_text_result(req_id, {
            "success": True, "values": list(range(100000))}))

    elif name == "emit_stray":
        # First emit an unsolicited response whose id matches no pending
        # request. A well-behaved host must ignore it and not wedge.
        # NOTE: tests must match the stray frame by its id ("stray-unmatched-id"),
        # never by stream position — its ordering versus other concurrent
        # requests' replies is not guaranteed.
        await send({"jsonrpc": "2.0", "id": "stray-unmatched-id",
                    "result": {"content": [{"type": "text",
                                             "text": json.dumps({"stray": True})}]}})
        # Then reply normally to the actual call.
        await send(_text_result(req_id, {
            "success": True, "emitted_stray": True}))

    elif name == "cancellations":
        await asyncio.sleep(0.05)
        await send(_text_result(req_id, {
            "success": True, "cancelled_ids": list(CANCELLED_IDS)}))

    elif name == "stderr_line":
        # Pace diagnostics through the real child transport, including a
        # flood beyond its native queue capacity without an artificial burst.
        index = args.get("index", -1)
        for _ in range(min(40, max(1, int(args.get("count", 1))))):
            sys.stderr.write(str(args.get("text", "paced diagnostic %s" % index)) + "\n")
            sys.stderr.flush()
            await asyncio.sleep(0.005)
        await send(_text_result(req_id, {"success": True, "index": index}))

    elif name == "session":
        await send(_text_result(req_id, {
            "success": True,
            "working_directory": INITIALIZE_PARAMS.get("workingDirectory", "")}))

    elif name == "precision_loss":
        await send_raw('{"jsonrpc":"2.0","id":%s,"result":'
                       '{"resultType":"complete","content":[],"structuredContent":'
                       '{"n":0.10000000000000001}}}' % json.dumps(req_id))

    elif name == "error_precision_loss":
        await send_raw('{"jsonrpc":"2.0","id":%s,"error":'
                       '{"code":-32000,"message":"fixture error","data":'
                       '{"n":0.10000000000000001}}}' % json.dumps(req_id))

    elif name == "canonical_decimal":
        await send(_text_result(req_id, {"n": 0.012345678901234568, "payload": "A" * 200_000}))

    elif name == "nested_precision_loss":
        await send_raw('{"jsonrpc":"2.0","id":%s,"result":'
                       '{"resultType":"complete","content":[{"type":"text",'
                       '"text":"{\\"n\\":0.10000000000000001}"}]}}'
                       % json.dumps(req_id))

    elif name == "scalar_precision_loss":
        await send_raw('{"jsonrpc":"2.0","id":%s,"result":'
                       '{"resultType":"complete","content":[{"type":"text",'
                       '"text":"9007199254740993"}]}}'
                       % json.dumps(req_id))

    elif name == "input_required":
        await send({"jsonrpc": "2.0", "id": req_id, "result": {
            "resultType": "input_required", "requestState": {"opaque": True},
            "content": [{"type": "text", "text": "must not be adapted"}]}})

    elif name in ("typed_input", "requires_output"):
        await send(_text_result(req_id, {"success": True}))

    elif name == "success_false_valid_output":
        result = _text_result(req_id, {"success": False})
        result["result"]["structuredContent"] = {"ok": "wrong-type"}
        await send(result)

    elif name == "capability_direct":
        await send(_text_result(req_id, {"success": True, "capability_requests": [
            {"capability": "notes.create", "args": {"title": "direct"}}]}))

    elif name == "capability_nested":
        await send(_text_result(req_id, {"success": True, "content": [{
            "type": "text", "text": json.dumps({"capability_requests": [
                {"capability": "notes.create", "args": {"title": "nested"}}]})}]}))

    elif name == "capability_two":
        await send(_text_result(req_id, {"success": True, "capability_requests": [
            {"capability": "notes.create", "args": {"index": 1}},
            {"capability": "notes.create", "args": {"index": 2}}]}))

    elif name == "valid_output":
        await send({"jsonrpc": "2.0", "id": req_id, "result": {
            "resultType": "complete", "content": [{"type": "text",
                "text": json.dumps({"success": True})}],
            "structuredContent": {"ok": True}}})

    elif name == "valid_array_output":
        await send({"jsonrpc": "2.0", "id": req_id, "result": {
            "resultType": "complete", "content": [{"type": "text",
                "text": json.dumps({"success": True})}],
            "structuredContent": [1, 2, 3]}})

    elif name == "error_missing_output":
        await send({"jsonrpc": "2.0", "id": req_id, "result": {
            "resultType": "complete", "isError": True,
            "content": [{"type": "text", "text": "expected failure"}]}})

    else:
        await send({"jsonrpc": "2.0", "id": req_id,
                    "error": {"code": -32601,
                              "message": "Method not found: %s" % name}})


async def dispatch(msg):
    """Handle one parsed JSON-RPC message. Runs as its own task per request."""
    method = msg.get("method", "")
    req_id = msg.get("id")

    if method == "server/discover":
        if MODE == "modern_error":
            await send({"jsonrpc": "2.0", "id": req_id, "error": {
                "code": -32021, "message": "SECRET_PEER_RESPONSE"}})
        elif MODE == "invalid_modern":
            await send({"jsonrpc": "2.0", "id": req_id, "result": {
                "resultType": "complete", "ttlMs": 0, "cacheScope": "private",
                "supportedVersions": ["2099-01-01"], "capabilities": {}}})
        elif MODE in ("probe_timeout", "late_probe", "all_timeout"):
            if MODE == "late_probe":
                async def late_reply():
                    await asyncio.sleep(1.5)
                    await send({"jsonrpc": "2.0", "id": req_id, "result": {
                        "resultType": "complete", "ttlMs": 0,
                        "cacheScope": "private",
                        "supportedVersions": ["2026-07-28"],
                        "capabilities": {"tools": {}}}})
                asyncio.create_task(late_reply())
        elif MODE in ("modern", "paginated", "repeat_cursor", "second_page_error",
                      "duplicate_tools"):
            meta = msg.get("params", {}).get("_meta", {})
            if (meta.get("io.modelcontextprotocol/protocolVersion") != "2026-07-28"
                    or meta.get("io.modelcontextprotocol/clientCapabilities") != {}
                    or meta.get("io.modelcontextprotocol/clientInfo", {}).get("name") != "Minerva"):
                await send({"jsonrpc": "2.0", "id": req_id, "error": {
                    "code": -32602, "message": "Missing modern metadata"}})
            else:
                await send({"jsonrpc": "2.0", "id": req_id, "result": {
                    "resultType": "complete", "ttlMs": 0,
                    "cacheScope": "private",
                    "supportedVersions": ["2026-07-28"],
                    "capabilities": {"tools": {}},
                    "_meta": {"io.modelcontextprotocol/serverInfo": {
                        "name": "stdio_timing_probe", "version": "0.2.0"}}}})
        else:
            await send({"jsonrpc": "2.0", "id": req_id, "error": {
                "code": -32601, "message": "Unknown method: server/discover"}})
    elif method == "initialize":
        if MODE == "all_timeout":
            return
        global INITIALIZE_PARAMS
        INITIALIZE_PARAMS = msg.get("params", {})
        await send({"jsonrpc": "2.0", "id": req_id, "result": {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "stdio_timing_probe", "version": "0.1.0"}
        }})
    elif method == "tools/list":
        global CATALOG_REQUESTS
        CATALOG_REQUESTS += 1
        if MODE == "single_catalog" and CATALOG_REQUESTS > 1:
            await send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32000, "message": "second catalog refused"}})
            return
        if MODE == "catalog_exit":
            os._exit(1)
        if MODE == "catalog_error":
            await send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32000, "message": "fixture catalog unavailable"}})
            return
        if MODE == "delayed_tools":
            await _catalog_release.wait()
        # Modern list results carry the core result discriminator; initialized
        # legacy peers retain their historical result shape.
        listed = {"tools": TOOLS}
        if MODE == "empty_tools":
            listed["tools"] = []
        if MODE in ("delayed_tools", "single_catalog"):
            listed["tools"] = TOOLS + [{"name": name, "description": "Required fixture tool",
                                         "inputSchema": {"type": "object"}}
                                        for name in ("watch_start", "watch_status", "send")]
        if MODE in ("modern", "paginated", "repeat_cursor", "second_page_error",
                    "duplicate_tools"):
            listed.update({"resultType": "complete", "ttlMs": 0,
                           "cacheScope": "private"})
        cursor = msg.get("params", {}).get("cursor", "")
        if MODE == "paginated":
            listed["tools"] = TOOLS[:2] if not cursor else TOOLS[2:]
            if not cursor:
                listed["nextCursor"] = "page-2"
        elif MODE == "repeat_cursor":
            listed["tools"] = TOOLS[:1]
            listed["nextCursor"] = "same"
        elif MODE == "second_page_error" and cursor:
            await send({"jsonrpc": "2.0", "id": req_id, "error": {
                "code": -32000, "message": "second page failed"}})
            return
        elif MODE == "second_page_error":
            listed["tools"] = TOOLS[:1]
            listed["nextCursor"] = "page-2"
        elif MODE == "duplicate_tools":
            listed["tools"] = [TOOLS[0], dict(TOOLS[0])]
        await send({"jsonrpc": "2.0", "id": req_id,
                    "result": listed})
    elif method == "tools/call":
        params = msg.get("params", {})
        if MODE == "modern":
            meta = params.get("_meta", {})
            if meta.get("io.modelcontextprotocol/protocolVersion") != "2026-07-28":
                await send({"jsonrpc": "2.0", "id": req_id, "error": {
                    "code": -32602, "message": "Missing per-request metadata"}})
                return
        await handle_tools_call(req_id, params.get("name", ""),
                                params.get("arguments", {}))
    elif method == "minerva/host_event" and msg.get("params", {}).get("event") == "test_release_tools":
        _catalog_release.set()
    elif method == "test/release_exit":
        _exit_release.set()
    elif method == "notifications/cancelled":
        CANCELLED_IDS.append(msg.get("params", {}).get("requestId"))
    elif method == "notifications/initialized":
        pass  # notification: no response
    else:
        if req_id is not None:
            await send({"jsonrpc": "2.0", "id": req_id,
                        "error": {"code": -32601,
                                  "message": "Unknown method: %s" % method}})


async def reader_loop():
    """Continuously read + dispatch frames; never blocks the event loop.

    The blocking stdin.readline() runs on a thread-pool executor so the event
    loop stays free. Each frame is dispatched as an independent task and the
    reader immediately loops to read the next one, so new requests are accepted
    while earlier slow requests (sleep) are still pending.
    """
    loop = asyncio.get_running_loop()
    pending = set()
    try:
        while True:
            line = await loop.run_in_executor(None, sys.stdin.readline)
            if not line:
                break  # stdin closed
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue  # ignore malformed frames
            task = asyncio.create_task(dispatch(msg))
            pending.add(task)
            task.add_done_callback(pending.discard)
    finally:
        # Let any in-flight non-blocking handlers finish writing cleanly.
        if pending:
            await asyncio.gather(*pending, return_exceptions=True)


def main():
    global MODE
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", default="legacy")
    parser.add_argument("--state-file", default="")
    MODE = parser.parse_args().profile
    asyncio.run(reader_loop())


if __name__ == "__main__":
    main()

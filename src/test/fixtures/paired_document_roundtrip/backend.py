"""Return the attached document's identity and one replacement over MCP stdio."""
from __future__ import annotations

import hashlib
import json
import sys


MESSAGE = "paired_document.rewrite"
REPLACEMENT = "Updated outline ✓\n" * 5000


def send(reply: dict[str, object]) -> None:
    frame = (json.dumps(reply, ensure_ascii=False) + "\n").encode("utf-8")
    sys.stdout.buffer.write(frame)
    sys.stdout.buffer.flush()


def rewrite(arguments: dict[str, object]) -> dict[str, object]:
    document = arguments["document"]
    assert isinstance(document, dict)
    raw_text = document["text"].encode("utf-8")
    return {
        "digest": hashlib.sha256(raw_text).hexdigest(),
        "length": len(raw_text),
        "version": document["version"],
        "document_id": document["document_id"],
        "path": document["path"],
        "document_edit": {"text": REPLACEMENT, "base_version": document["version"]},
    }


for line in sys.stdin.buffer:
    request = json.loads(line)
    if "id" not in request:
        continue
    reply = {"jsonrpc": "2.0", "id": request["id"]}
    if request["method"] == "initialize":
        reply["result"] = {
            "protocolVersion": "2025-06-18",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "paired_document_roundtrip", "version": "1"},
        }
    elif request["method"] == "tools/list":
        reply["result"] = {"tools": []}
    elif request["method"] == "tools/call" and request["params"]["name"] == MESSAGE:
        body = rewrite(request["params"]["arguments"])
        reply["result"] = {"content": [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]}
    else:
        reply["error"] = {"code": -32601, "message": "Unknown method"}
    send(reply)

"""Local response endpoint for the real Codex and Claude PTYs in E2E #5."""
from __future__ import annotations

import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit


REPLY = "RELAY_E2E_POST_SUBMIT"


class FixtureHandler(BaseHTTPRequestHandler):
    receipt: Path

    def log_message(self, _format: str, *_args: object) -> None:
        pass

    def do_GET(self) -> None:
        self._json({"object": "list", "data": []})

    def do_POST(self) -> None:
        request = json.loads(self.rfile.read(int(self.headers.get("content-length", "0"))))
        path = urlsplit(self.path).path
        if path.endswith("/responses"):
            reply = self._record(request.get("input", []), "codex")
            self._responses(reply)
        elif path.endswith("/messages"):
            reply = self._record(request.get("messages", []), "claude")
            self._messages(reply)
        else:
            self._json({"ok": True})

    def _record(self, entries: list[dict[str, Any]], harness: str) -> str:
        for item in reversed(entries):
            if item.get("role") != "user":
                continue
            content = item.get("content", "")
            if isinstance(content, list):
                parts = [part.get("text", "") for part in content]
            else:
                parts = [content]
            for part in parts:
                if part.startswith("relay-fixture-"):
                    digest = hashlib.sha256(part.encode()).hexdigest()
                    with self.receipt.open("a", encoding="utf-8") as stream:
                        stream.write(json.dumps({"harness": harness, "hash": digest}) + "\n")
                    return REPLY + "_" + digest[:10]
        return REPLY

    def _responses(self, reply: str) -> None:
        item = {
            "id": "msg_fixture", "type": "message", "role": "assistant",
            "status": "completed",
            "content": [{"type": "output_text", "text": reply, "annotations": []}],
        }
        response = {
            "id": "resp_fixture", "object": "response", "status": "completed",
            "created_at": 1, "model": "gpt-5.5", "output": [item],
            "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2,
                      "input_tokens_details": {"cached_tokens": 0},
                      "output_tokens_details": {"reasoning_tokens": 0}},
        }
        self._stream([
            ("response.created", {"response": dict(response, status="in_progress", output=[])}),
            ("response.output_item.added", {"output_index": 0, "item": dict(item, status="in_progress", content=[])}),
            ("response.output_text.delta", {"item_id": item["id"], "output_index": 0, "content_index": 0, "delta": reply}),
            ("response.output_item.done", {"output_index": 0, "item": item}),
            ("response.completed", {"response": response}),
        ])

    def _messages(self, reply: str) -> None:
        self._stream([
            ("message_start", {"message": {
                "id": "msg_fixture", "type": "message", "role": "assistant",
                "model": "claude-sonnet-4-6", "content": [], "stop_reason": None,
                "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 0},
            }}),
            ("content_block_start", {"index": 0, "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": reply}}),
            ("content_block_stop", {"index": 0}),
            ("message_delta", {"delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}),
            ("message_stop", {}),
        ])

    def _stream(self, frames: list[tuple[str, dict[str, Any]]]) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for kind, payload in frames:
            body = json.dumps({"type": kind, **payload})
            self.wfile.write(f"event: {kind}\ndata: {body}\n\n".encode())

    def _json(self, payload: dict[str, Any]) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(payload).encode())


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", type=int)
    parser.add_argument("receipt", type=Path)
    args = parser.parse_args()
    FixtureHandler.receipt = args.receipt
    HTTPServer(("127.0.0.1", args.port), FixtureHandler).serve_forever()


if __name__ == "__main__":
    main()

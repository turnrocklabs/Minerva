#!/usr/bin/env python3
"""Regression, Sev 1 (minerva:01a2c4ab4453): keys go only to the web panel last clicked.
Enter in its text box adds a line and typing goes on (minerva:01a2c5e0c007), also after
a click in the chat box, and an arrow key leaves the text box its focus (minerva:01a2c8b989a8).

Two web panels of our own are open as tabs in a packaged Minerva. Each page notes its own
keydown events and reports them to a server inside this script. Clicks and keys come from
xdotool. Opt-in, never run by a build. Run it as root in a container without network:

  docker run --rm --network none --shm-size 1g -v APP:/app:ro -v THIS_DIR:/case:ro \\
    -v RESULT:/result IMAGE python3 -B /case/web_panel_input_routing.py /app /result

APP is the unpacked Linux package, RESULT an empty folder, IMAGE has Xvfb, openbox,
wmctrl, xdotool and scrot. Exit code 0 is a pass, 1 a failure, 2 no result.
"""
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread
from typing import Any, NoReturn
from urllib import request
from urllib.parse import parse_qs, urlsplit
import json
import os
import subprocess
import sys
import time

API = "http://127.0.0.1:9315/mcp"
# Where things are on the 1600 x 1000 display with a new profile; Pages.click checks each page click.
FIRST_TAB, SECOND_TAB, BLANK, FIELD = (630, 142), (738, 142), (810, 400), (810, 760)
CHAT_BOX = (270, 880)

PAGE = """<!doctype html><title>NAME</title>
<style>html,body{margin:0;height:100%;background:COLOR}
textarea{position:fixed;left:10%;top:50%;width:80%;height:40%}</style>TEXTBOX<script>
const state = {number: 0, keys: [], clicks: 0, clicked: ""};
function report() {
  const field = document.querySelector("textarea");
  state.number++;
  const query = new URLSearchParams({page: "NAME", state: JSON.stringify(
    {...state, text: field?.value ?? null,
     focused: document.hasFocus() && document.activeElement === field})});
  new Image().src = "http://127.0.0.1:PORT/?" + query;
}
addEventListener("keydown", event => state.keys.push(event.key), true);
addEventListener("mousedown", event => { state.clicks++; state.clicked = event.target.tagName; }, true);
setInterval(report, 300);
</script>"""


def no_result(why: object) -> NoReturn:
    print("NO RESULT:", why)
    raise SystemExit(2)


def wait_for(check: Callable[[], Any], what: str, timeout: float = 30) -> Any:
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            if value := check():
                return value
        except (OSError, ValueError, KeyError):
            pass
        time.sleep(0.2)
    no_result(f"{what} did not happen")


def x(*args: object) -> None:
    subprocess.run(["xdotool", *map(str, args)], check=True)


def click(at: tuple[int, int]) -> None:
    x("mousemove", *at)
    time.sleep(0.2)
    x("click", 1)
    time.sleep(0.6)


class Pages:
    """The newest report of each page. One request at a time, and an older report never wins."""

    def __init__(self) -> None:
        self.newest: dict[str, dict[str, Any]] = {}
        newest = self.newest

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                query = parse_qs(urlsplit(self.path).query)
                if "page" in query:
                    name, state = query["page"][0], json.loads(query["state"][0])
                    if name not in newest or state["number"] > newest[name]["number"]:
                        newest[name] = state
                self.send_response(204)
                self.end_headers()

            def log_message(self, *_: object) -> None:
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        self.port = server.server_port
        Thread(target=server.serve_forever, daemon=True).start()

    def settle(self) -> None:
        """Leave a key a second to arrive anywhere, then hear from every page again, hidden ones too."""
        time.sleep(1)
        for name, before in list(self.newest.items()):
            wait_for(lambda: self.newest[name]["number"] >= before["number"] + 2, f"a fresh report of page {name}")

    def click(self, name: str, tab: tuple[int, int] | None, at: tuple[int, int], target: str) -> None:
        if tab:
            click(tab)
        before = self.newest[name]["clicks"]
        click(at)
        self.settle()
        after = self.newest[name]
        if (after["clicks"], after["clicked"]) != (before + 1, target):
            no_result(f"the click in page {name} did not reach its {target}: {after}")


class Mcp:
    def __init__(self) -> None:
        self.headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}

    def rpc(self, method: str, params: dict[str, Any], number: int | None = None) -> dict[str, Any]:
        body = {"jsonrpc": "2.0", "method": method, "params": params}
        if number is not None:
            body["id"] = number
        with request.urlopen(request.Request(API, json.dumps(body).encode(), self.headers), timeout=30) as reply:
            self.headers["Mcp-Session-Id"] = reply.headers.get("Mcp-Session-Id") or self.headers.get("Mcp-Session-Id", "")
            text = reply.read().decode()
        if "data: " in text:
            text = next(line[6:] for line in text.splitlines() if line.startswith("data: "))
        return json.loads(text) if text.strip() else {}

    def tool(self, tool: str, **args: str) -> dict[str, Any]:
        return json.loads(self.rpc("tools/call", {"name": tool, "arguments": args}, 2)["result"]["content"][0]["text"])


@contextmanager
def minerva(app: Path, result: Path) -> Iterator[None]:
    env = dict(os.environ, DISPLAY=":96", MINERVA_REQUIRED_RELEASES_URL="http://127.0.0.1:9")
    os.environ["DISPLAY"] = env["DISPLAY"]
    for name in ("HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR"):
        env[name] = str(result / "profile" / name)
        Path(env[name]).mkdir(mode=0o700, parents=True)
    config = Path(env["XDG_DATA_HOME"]) / "godot/app_userdata/Minerva"
    config.mkdir(parents=True)
    (config / "config_file.cfg").write_text(
        "[Voice]\nturnrock_enabled=false\nalways_listening=false\n[HCP]\nauto_connect=false\n")
    started = []
    try:
        started.append(subprocess.Popen(["Xvfb", ":96", "-screen", "0", "1600x1000x24", "-ac", "-nolisten", "tcp"],
                                        stderr=subprocess.DEVNULL))
        wait_for(lambda: Path("/tmp/.X11-unix/X96").exists(), "the virtual display")
        started.append(subprocess.Popen(["openbox", "--sm-disable"], stderr=subprocess.DEVNULL))
        wait_for(lambda: subprocess.run(["wmctrl", "-m"], capture_output=True).returncode == 0, "the window manager")
        with (result / "app.log").open("w") as log:
            process = subprocess.Popen(
                [str(app / "Minerva.x86_64"), "--resolution", "1440x900", "--position", "0,0", "--audio-driver", "Dummy",
                 "--rendering-method", "gl_compatibility", "--display-driver", "x11"], cwd=app, env=env, stdout=log, stderr=log)
        started.append(process)
        yield
    finally:
        for process in reversed(started):
            process.kill()
            process.wait()


def main() -> int:
    app, result = (Path(arg).resolve() for arg in sys.argv[1:3])
    interfaces = [path.name for path in Path("/sys/class/net").iterdir()]
    if interfaces != ["lo"]:
        no_result(f"run this without network, found {interfaces}")
    pages = Pages()
    with minerva(app, result):
        mcp = Mcp()
        wait_for(lambda: mcp.rpc("initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
                 "clientInfo": {"name": "web panel case", "version": "1"}}, 1), "Minerva's start", 90)
        mcp.rpc("notifications/initialized", {})
        for name, color, field in (("First", "#a33", ""), ("Second", "#35a", "<textarea></textarea>")):
            html = PAGE.replace("NAME", name).replace("COLOR", color).replace("TEXTBOX", field)
            made = mcp.tool("minerva_create_webview_panel", name=name, html=html.replace("PORT", str(pages.port)))
            if not made.get("success"):
                no_result(made)
            wait_for(lambda: name in pages.newest, f"page {name} ready", 60)
        pages.click("First", FIRST_TAB, BLANK, "BODY")
        pages.click("Second", SECOND_TAB, FIELD, "TEXTAREA")
        x("key", "b")
        pages.settle()
        x("key", "Return", "c")
        pages.settle()
        click(CHAT_BOX)
        pages.settle()
        if pages.newest["Second"]["focused"]:
            no_result("the click in the chat box left the focus in page Second")
        pages.click("Second", None, FIELD, "TEXTAREA")
        for key in ("d", "Return", "e", "Up", "f"):
            x("key", key)
            pages.settle()
        focused = pages.newest["Second"]["focused"]
        pages.click("First", FIRST_TAB, BLANK, "BODY")
        x("key", "a")
        pages.settle()
        subprocess.run(["scrot", str(result / "end.png")], check=False)
    first, second = pages.newest["First"], pages.newest["Second"]
    seen = {"first page keys": first["keys"], "second page keys": second["keys"], "second page text": second["text"],
            "second page kept its focus": focused}
    wanted = {"first page keys": ["a"], "second page keys": ["b", "Enter", "c", "d", "Enter", "e", "ArrowUp", "f"],
              "second page text": "b\ncfd\ne", "second page kept its focus": True}
    receipt = {"result": "pass" if seen == wanted else "FAIL", "seen": seen, "wanted": wanted,
               "minerva": (app / "BUILD-COMMIT.txt").read_text().strip(),
               "network": f"container without network, interfaces {interfaces}"}
    (result / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps(receipt, indent=2))
    return 0 if seen == wanted else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as fault:
        no_result(repr(fault))

#!/usr/bin/env python3
"""Regression, Sev 1 (minerva:01a2c4ab4453): keys go only to the web panel last clicked.

Two web panels of our own are open as tabs in a packaged Minerva. Each page notes its own
keydown events and reports them to a server inside this script. Clicks and keys come from
xdotool. Opt-in, never run by a build. Run it as root in a container without network:

  docker run --rm --network none --shm-size 1g -v APP:/app:ro -v THIS_DIR:/case:ro \\
    -v RESULT:/result IMAGE python3 -B /case/web_panel_input_routing.py /app /result

APP is the unpacked Linux package, RESULT an empty folder, IMAGE has Xvfb, openbox,
wmctrl, xdotool and scrot. Exit code 0 is a pass, 1 a failure, 2 no result.
"""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
from urllib import request
from urllib.parse import parse_qs, urlsplit
import json
import os
import subprocess
import sys
import time

app, result = (Path(arg).resolve() for arg in sys.argv[1:3])
API = "http://127.0.0.1:9315/mcp"
reports = {}
# Where things are on the 1600 x 1000 display with a new profile; click_page checks each page click.
FIRST_TAB, SECOND_TAB, BLANK, FIELD = (630, 142), (738, 142), (810, 400), (810, 760)

PAGE = """<!doctype html><title>NAME</title>
<style>html,body{margin:0;height:100%;background:COLOR}
textarea{position:fixed;left:10%;top:50%;width:80%;height:40%}</style>TEXTBOX<script>
const state = {keys: [], clicks: 0};
function report() {
  const field = document.querySelector("textarea");
  const query = new URLSearchParams({page: "NAME", state: JSON.stringify(
    {...state, text: field?.value ?? null})});
  new Image().src = "http://127.0.0.1:PORT/?" + query;
}
addEventListener("keydown", event => { state.keys.push(event.key); setTimeout(report, 50); }, true);
addEventListener("mousedown", () => { state.clicks++; report(); }, true);
setInterval(report, 300);
</script>"""


class Reports(BaseHTTPRequestHandler):
    def do_GET(self):
        query = parse_qs(urlsplit(self.path).query)
        if "page" in query:
            reports[query["page"][0]] = json.loads(query["state"][0])
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


def no_result(why):
    print("NO RESULT:", why)
    raise SystemExit(2)


def wait_for(check, what, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            if value := check():
                return value
        except (OSError, ValueError, KeyError):
            pass
        time.sleep(0.2)
    shot("no-result")
    no_result(f"{what} did not happen, last reports {reports}")


def shot(name):
    subprocess.run(["scrot", "-o", str(result / f"{name}.png")], check=False)


def x(*args):
    subprocess.run(["xdotool", *map(str, args)], check=True)


def click(at):
    x("mousemove", *at)
    time.sleep(0.2)
    x("click", 1)
    time.sleep(0.6)


def click_page(name, tab, at):
    click(tab)
    before = reports[name]["clicks"]
    click(at)
    wait_for(lambda: reports[name]["clicks"] == before + 1, f"the click in page {name}", 5)


class Mcp:
    def __init__(self):
        self.headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}

    def rpc(self, method, params, number=None):
        body = {"jsonrpc": "2.0", "method": method, "params": params}
        if number is not None:
            body["id"] = number
        with request.urlopen(request.Request(API, json.dumps(body).encode(), self.headers), timeout=30) as reply:
            self.headers["Mcp-Session-Id"] = reply.headers.get("Mcp-Session-Id") or self.headers.get("Mcp-Session-Id", "")
            text = reply.read().decode()
        if "data: " in text:
            text = next(line[6:] for line in text.splitlines() if line.startswith("data: "))
        return json.loads(text) if text.strip() else {}

    def tool(self, tool, **args):
        return json.loads(self.rpc("tools/call", {"name": tool, "arguments": args}, 2)["result"]["content"][0]["text"])


@contextmanager
def minerva():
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
        yield process
    finally:
        for process in reversed(started):
            process.kill()
            process.wait()


def main():
    interfaces = [path.name for path in Path("/sys/class/net").iterdir()]
    if interfaces != ["lo"]:
        no_result(f"run this without network, found {interfaces}")
    server = ThreadingHTTPServer(("127.0.0.1", 0), Reports)
    Thread(target=server.serve_forever, daemon=True).start()
    with minerva():
        mcp = Mcp()
        wait_for(lambda: mcp.rpc("initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
                 "clientInfo": {"name": "web panel case", "version": "1"}}, 1), "Minerva's start", 90)
        mcp.rpc("notifications/initialized", {})
        for name, color, field in (("First", "#a33", ""), ("Second", "#35a", "<textarea></textarea>")):
            html = PAGE.replace("NAME", name).replace("COLOR", color).replace("TEXTBOX", field)
            made = mcp.tool("minerva_create_webview_panel", name=name, html=html.replace("PORT", str(server.server_port)))
            if not made.get("success"):
                no_result(made)
            wait_for(lambda: name in reports, f"page {name} ready", 60)
        shot("ready")
        click_page("First", FIRST_TAB, BLANK)
        click_page("Second", SECOND_TAB, FIELD)
        x("key", "b")
        wait_for(lambda: reports["Second"]["text"], "the typed letter in the second page")
        shot("typed")
        click_page("First", FIRST_TAB, BLANK)
        x("key", "a")
        wait_for(lambda: "a" in reports["First"]["keys"], "the typed letter in the first page")
        time.sleep(1)
        shot("end")
    seen = {"first page keys": reports["First"]["keys"], "second page keys": reports["Second"]["keys"],
            "second page text": reports["Second"]["text"]}
    wanted = {"first page keys": ["a"], "second page keys": ["b"], "second page text": "b"}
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

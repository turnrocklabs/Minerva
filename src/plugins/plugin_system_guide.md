# Minerva Plugin System Guide

The [Plugin Developer Guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md) is the authoritative author reference, including manifest fields, readiness, contextual calls, generation handoff and release rules. This file retains host integration examples and a source-checked SDK index.

Plugins are supervised out-of-process programs that communicate with Minerva via stdio MCP (JSON-RPC over stdin/stdout). Any language that can read stdin and write stdout works: Go, Python, Node.js, Rust, etc.

Godot-scene UI panels are the exception to that process boundary: they run
inside Minerva and therefore carry the same operating-system access as the
host process. `permissions.filesystem` governs only brokered `host.files.*`
capability calls made by plugin backends; it is not a sandbox or a disclosure
of direct `FileAccess` calls made by an in-process scene panel. Installing a
plugin with a Godot-scene panel is therefore a trust decision about that panel
code as well as its backend manifest permissions.

## Creating a Plugin

A plugin is a directory containing at minimum:

```
my_plugin/
├── manifest.json    # Required: declares identity, tools, permissions
├── help.md          # Recommended: usage docs returned by minerva_plugin_help
├── <entrypoint>     # The executable or script
└── ui/              # Optional: webview panel HTML
    └── panel.html
```

### manifest.json (minimal)

```json
{
  "id": "my_plugin",
  "name": "My Plugin",
  "version": "0.1.0",
  "host_api_version": "2",
  "backend": {
    "transport": "stdio",
    "entrypoint": "python3",
    "args": ["server.py"]
  },
  "tools": [
    {
      "name": "minerva_my_plugin_do_thing",
      "description": "Does a thing.",
      "input_schema": {
        "type": "object",
        "properties": {
          "text": {"type": "string", "description": "Input text"}
        },
        "required": ["text"]
      }
    }
  ],
  "permissions": {
    "host_capabilities": [],
    "network": {"mode": "none"},
    "filesystem": {"mode": "none"}
  }
}
```

### Key Rules

- **Tool names** MUST start with `minerva_<plugin_id>_` (e.g., `minerva_my_plugin_do_thing`)
- **entrypoint** is the command to run (e.g., `python3`, `node`, `./my_binary`)
- **args** are passed after the entrypoint (e.g., `["server.py"]`)
- **Relative entrypoints** like `./my_binary` are resolved to absolute paths from the plugin directory
- **stdout** is the MCP transport — ONLY write JSON-RPC messages to stdout
- **stderr** is for logging — set `log_stderr:true` to opt into bounded Minerva diagnostics
- **filesystem permissions** apply to brokered `host.files.*` calls; in-process Godot scene panels are trusted host code and are not sandboxed by this field

### Protocol

The plugin must implement MCP (Model Context Protocol) over stdio:

1. Minerva sends `initialize` → plugin responds with capabilities
2. Minerva sends `notifications/initialized`
3. Minerva sends `tools/list` → plugin returns its tool definitions
4. Minerva sends `tools/call` with tool name and arguments → plugin returns result

Each message is a single line of JSON terminated by `\n`.

**Request from Minerva:**
```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"minerva_my_plugin_do_thing","arguments":{"text":"hello"}}}
```

**Response from plugin:**
```json
{"jsonrpc":"2.0","id":1,"result":{"content":[{"text":"{\"result\":\"done\"}","type":"text"}]}}
```

### Language-Specific Tips

**Go**: Use `github.com/modelcontextprotocol/go-sdk` (official MCP SDK with StdioTransport). Single binary, zero dependencies. Build with `go build -o my_plugin .`

**Python**: Use `sys.stdin.readline()` for reading (NOT `for line in sys.stdin` — different buffering). Write to `sys.stdout` with `flush=True`. Log to `sys.stderr` via the `logging` module.

**Node.js**: Use `readline` on stdin. Write to stdout with `process.stdout.write()`.

## Installing a Plugin

```
minerva_plugin_install(manifest_path: "/absolute/path/to/manifest.json")
```

This registers the plugin in Minerva's database. The plugin directory stays where it is.

## Lifecycle

```
minerva_plugin_start(id: "my_plugin")    # Launch process, MCP handshake
minerva_plugin_stop(id: "my_plugin")     # Graceful shutdown
minerva_plugin_restart(id: "my_plugin")  # Stop + start (process misbehaving)
minerva_plugin_reload(id: "my_plugin")   # Scene swap; ordinary dev manifest refresh + restart
```

- **autostart**: Set via Plugin Manager UI or DB — starts the plugin on Minerva launch
- **auto_reload**: Watches files and restarts the backend for process or manifest changes. Cached `.gd`/`.tscn`/`.tres` changes require an application restart unless the plugin opts into `live_reload`, which uses a scene generation swap.
- **Crash detection**: 3+ crashes in 60 seconds → CRASH_LOOP state (won't auto-restart)

Scene generation validation and live swaps refuse explicit compile, resource,
panel lifecycle, self-check, state preservation, wiring and selector failures.
The host reports these through the plugin's existing status and notification
path. It does not install a global script logger: arbitrary engine errors,
including `push_error` or errors during `_ready`, remain in the normal Godot log
but do not alone reject a generation. A panel can pass the explicit checks
despite such an error. `_on_panel_self_check` remains optional.

## Discovery

Once a plugin is running, its tools appear in `minerva_tool_search`:

```
minerva_tool_search(query: "my_plugin")
```

The internal LLM and external MCP clients can discover and call plugin tools just like built-in tools.

## Permissions

### host_capabilities

Plugins that need to call Minerva's own tools (e.g., create notes, read files) must declare capabilities:

```json
"host_capabilities": ["mcp.proxy:minerva_create_note"]
```

The user must grant these in the Plugin Manager UI. Supports wildcards: `mcp.proxy:minerva_note_*`, `mcp.proxy:*`.

### Network modes

- `"none"` — no network access
- `"localhost"` — local connections only (add `"ports": [4455]` to declare which)
- `"unrestricted"` — any network access

### Filesystem modes

- `"none"` — no filesystem access
- `"scoped_paths"` — access only to declared paths (e.g., `"user://plugins/data/my_plugin/"`)

## Events and State (optional)

Plugins can push notifications to Minerva at any time (not just during tool calls):

**Event** (edge-triggered, for transitions):
```json
{"jsonrpc":"2.0","method":"minerva/plugin_event","params":{"event":"my.thing_happened","payload":{"detail":"..."}}}
```

**State** (latest snapshot, overwrites previous):
```json
{"jsonrpc":"2.0","method":"minerva/plugin_state","params":{"state":{"connected":true,"status":"ready"}}}
```

Declare events in the manifest:
```json
"events": [
  {"name": "my.thing_happened", "payload_schema": {"type": "object"}}
],
"state": {
  "schema": {"type": "object", "properties": {"connected": {"type": "boolean"}}}
}
```

Query state: `minerva_plugin_state(id: "my_plugin")`

## Webview UI (optional)

Plugins can have a webview panel in Minerva's editor pane:

```json
"ui": {
  "panels": ["my_plugin_panel"],
  "ipc_messages": ["my.action1", "my.action2"]
}
```

Place the HTML at `ui/panel.html`. The Minerva JS bridge is auto-injected:

```javascript
// Call Minerva MCP tools
await minerva.call('minerva_my_plugin_do_thing', {text: 'hello'});

// Receive pushed state from the plugin
minerva.onPluginState(function(state) { updateUI(state); });

// Receive pushed events
minerva.onPluginEvent(function(name, payload) { handleEvent(name, payload); });
```

### Receive a panel tool call in HTML

Add the HTML panel and the tool to the plugin manifest. Use the tool's
full name in both the manifest and the page.

```json
{
  "ui": {
    "panels": [{"name": "counter", "kind": "html", "entry": "ui/counter.html"}]
  },
  "tools": [{
    "name": "minerva_example_read_counter",
    "description": "Read the counter in the named Example panel.",
    "executor": "panel",
    "input_schema": {
      "type": "object",
      "properties": {
        "editor_name": {"type": "string", "description": "Title of the open panel tab."},
        "label": {"type": "string"}
      },
      "required": ["editor_name", "label"],
      "additionalProperties": false
    }
  }]
}
```

In `ui/counter.html`, the injected bridge is available before the page's
scripts run. Each open page has its own handler and state.

```html
<!doctype html>
<button id="counter" type="button">Count</button>
<script>
  let count = 0;
  document.querySelector('#counter').addEventListener('click', () => count++);
  minerva.registerPanelTool('minerva_example_read_counter', ({label}) => ({
    success: true,
    label,
    count
  }));
</script>
```

The handler can return an object or a promise for an object. Register once
per load, using the exact tool name. Registering the same name again replaces
its handler. The registration returns a function that unregisters that
handler.

Choose the open HTML tab from `minerva_list_editors`. Supply its `view_id`
or its unique tab title as `editor_name`, along with the tool's arguments.
The same procedure works for standalone and paired HTML panels. A
`document_id` also works when it identifies one HTML panel of that document.
If a title also resolves to an existing native panel for this plugin, use
the HTML tab's `view_id`.
Minerva resolves handles to `editor_name` before validating the schema and
calling the handler. The result is subject to the ordinary 64 KiB bridge
limit, including the reply frame. A pending call gets up to five seconds to
answer.

| Error | Cause |
|---|---|
| `editor_name_required`, `editor_not_found`, `document_view_not_found` | Supply a title or live handle from `minerva_list_editors`. |
| `ambiguous_document_view` | Several views match. Select the HTML tab by `view_id`. |
| `panel_not_owned` | The selected view belongs to a different plugin. |
| `panel_tool_unavailable` | Wait for the manifest page to load. After a plugin update or reload, close and reopen its tab. |
| `panel_tool_no_handler` | The page has no handler for the exact tool name. |
| `panel_tool_closed`, `panel_tool_reloaded` | The page closed or reloaded before its reply arrived. A late reply is discarded. |
| `panel_tool_timeout` | The page did not answer within the deadline. |
| `panel_tool_busy` | Too many calls are pending for this page. |
| `panel_tool_failed` | The handler threw, rejected, or returned something other than a JSON object. |
| `payload_too_large` | The request or reply exceeded the ordinary IPC size limit. |

Minerva also returns its ordinary schema validation and caller cancellation
errors. Use one locator per call.

### Match Minerva's theme

Paired and standalone plugin pages receive the inherited Godot theme as CSS custom properties on `:root`. Use the properties to opt in. Minerva samples the palette when the page opens or rebuilds and refreshes it when the host theme changes.

| Property | Theme value |
|---|---|
| `--minerva-color-scheme` | `light` or `dark`, derived from the canvas color |
| `--minerva-canvas`, `--minerva-text` | Page fill and text |
| `--minerva-input-fill`, `--minerva-input-text` | Editable field fill and text |
| `--minerva-button-fill`, `--minerva-button-hover-fill`, `--minerva-button-text` | Button fills and text |
| `--minerva-border`, `--minerva-accent` | Field border and focus accent |

Supply fallbacks for older hosts and for theme style boxes without a solid color. Apply `color-scheme` in CSS to theme browser controls and scrollbars.

```css
:root {
  color-scheme: var(--minerva-color-scheme, light dark);
  color: var(--minerva-text, CanvasText);
  background-color: var(--minerva-canvas, Canvas);
}

textarea {
  color: var(--minerva-input-text, FieldText);
  background-color: var(--minerva-input-fill, Field);
}
```

## Help File

Create `help.md` in your plugin directory. Agents call `minerva_plugin_help(id: "my_plugin")` to read it. Include:
- Getting started workflow
- Tool call sequences and dependencies
- Configuration requirements
- Common use cases

## Active-tab focus indicator

The blue border that marks the active editor tab is defined entirely in
`src/assets/themes/blue_dark_mode.theme` (the project's default dark theme,
applied at runtime to `root_control` by `singleton_object.gd:2058`).

Two distinct style entries produce the visual:

| Theme type | Style key | Color | Border widths (T/R/B/L) | What you see |
|---|---|---|---|---|
| `TabContainer` | `tab_selected` | `Color(0.1647, 0.3451, 0.8314)` ≈ #2A58D4 | 2 / 4 / 2 / 0 | Blue top + side border on the active tab chip |
| `CodeEdit` | `focus` | `Color(0.1647, 0.3451, 0.8314)` | 1 / 1 / 1 / 1 | Blue 1 px border around the code-editor surface when it holds keyboard focus |

**Do `PLUGIN_SCENE` tabs inherit this?**
Yes — both effects apply automatically:

- `TabContainer/tab_selected` is painted by the engine for whichever child of the
  `TabContainer` is current. Because `EditorPane`'s `TabContainer` is the same
  widget for all editor types, the selected-tab chip gets the blue border regardless
  of whether the content is a `CodeEdit`, a plugin scene, or anything else.
- `CodeEdit/focus` is irrelevant for `PLUGIN_SCENE` editors (they contain no
  `CodeEdit`); the plugin scene's own controls will receive whatever focus style
  their type carries in the theme.

No fix is needed. Plugin scene tabs already participate in the `tab_selected`
blue-chip styling. If a plugin panel wants its own inner content to show a
blue border on focus, it should use a `PanelContainer` or `StyleBoxFlat` that
reads from the theme's `CodeEdit/focus` entry (as `CefWebViewEditor._apply_editor_style()`
does at `src/Scripts/UI/Controls/WebViewEditor/CefWebViewEditor.gd:46`).

## ResponsiveContainer — Bootstrap-style width classification

`ResponsiveContainer` (`res://Scripts/UI/Controls/responsive_container.gd`) is a
platform-provided `Container` subclass that classifies its own rendered width into
one of five Bootstrap-equivalent breakpoint classes. Plugin Godot-scene panels can
use it to switch layouts when the panel is resized.

### Breakpoints

| Class | Width range       |
|-------|-------------------|
| `xs`  | < 480 px          |
| `sm`  | 480 – 767 px      |
| `md`  | 768 – 1023 px     |
| `lg`  | 1024 – 1439 px    |
| `xl`  | ≥ 1440 px         |

### Copy-paste usage

**In your panel .tscn** — add a `ResponsiveContainer` node and attach the script:

```
[ext_resource type="Script" path="res://Scripts/UI/Controls/responsive_container.gd" id="1_rc"]

[node name="ResponsiveContainer" type="Container" parent="."]
script = ExtResource("1_rc")
```

Children of the node lay themselves out normally (anchors, size flags). The
container only _classifies_ width; it does not reflow children automatically.

**In your panel .gd (in-tree)** — connect the signal and switch layout:

```gdscript
func _ready() -> void:
    var rc := $ResponsiveContainer as ResponsiveContainer
    rc.width_class_changed.connect(_on_width_class_changed)
    # Apply initial state before the first resize event fires.
    _on_width_class_changed(rc.width_class)

func _on_width_class_changed(cls: StringName) -> void:
    match cls:
        ResponsiveContainer.CLASS_LG, ResponsiveContainer.CLASS_XL:
            _grid.columns = 4
            _grid.visible  = true
            _stack.visible = false
        ResponsiveContainer.CLASS_MD:
            _grid.columns = 2
            _grid.visible  = true
            _stack.visible = false
        _: # xs, sm
            _grid.visible  = false
            _stack.visible = true
```

**From an off-tree plugin** — Godot's parser cache only sees scripts under
`res://`, so off-tree plugin scripts cannot statically reference the
`ResponsiveContainer` class name. Use `preload()` + base-class typing instead:

```gdscript
const _RC := preload("res://Scripts/UI/Controls/responsive_container.gd")

func _ready() -> void:
    var rc: Container = $ResponsiveContainer  # base type, not class_name
    rc.width_class_changed.connect(_on_width_class_changed)
    _on_width_class_changed(rc.get("width_class"))
```

The `width_class` property and `width_class_changed` signal are duck-typeable —
the wire surface is the public contract.

**Reading the class without a signal** (one-shot check):

```gdscript
var cls: StringName = $ResponsiveContainer.width_class
if cls == ResponsiveContainer.CLASS_XS:
    do_narrow_thing()
```

### Live demo

The `hello_scene` plugin ships a smoke-test panel (`responsive_smoke`) that
demonstrates all three layout modes. Open it from the plugin's editor items list
and resize the panel to see the layout change in real time.

## Host Terminal Capabilities

Four capabilities let a plugin observe and converse with open terminal tabs without
owning their lifecycle (create/close remain out of reach for plugins — intentional v1
scope).

These capabilities delegate to the same `minerva_terminal_*` MCP tool implementations
that external MCP clients use, so the result shapes are identical. They form the
**interactive / observational family** alongside the existing `host.terminal.exec`
(which runs a one-shot command in a subprocess and returns merged stdout+stderr).

Declare each one you need in `permissions.host_capabilities`.

### host.terminal.list

List all open terminal tabs.

**Args:** none

**Returns:**
```json
{
  "success": true,
  "result": {
    "success": true,
    "terminals": [
      {"id": "12345", "name": "Terminal 1", "visible": true, "alive": true,
       "cols": 220, "rows": 50, "created_at_ms": 1757894400000, "cwd": "/home/me/proj"}
    ],
    "count": 1
  }
}
```

The inner `id` is the Godot instance ID (a string of digits). Pass it to the other
three capabilities.

`created_at_ms` is the session's creation time in epoch milliseconds — a lower bound
on the PTY child's life.

`cwd` is the working directory the PTY child was launched in, and is **absent** when
the host does not know it. Only a session created with an explicit start directory
(the passthrough launch dialog) carries one; a terminal tab, a `terminal_create`
session, or a session bound after the fact inherits Minerva's own working directory
and reports no `cwd`. Treat the missing key as "unknown", never as a default.

### host.terminal.read

Read the visible viewport or a specific scrollback row range.

**Args:**

| Arg | Type | Description |
|---|---|---|
| `terminal_id` | string | Terminal ID from `host.terminal.list`. Empty = active terminal. |
| `start_row` | integer | Start row in scrollback (0 = top of history). Omit for visible viewport. |
| `end_row` | integer | End row in scrollback. Omit for visible viewport. |

Only `start_row`/`end_row` are allowed arg keys. Unknown keys return
`error_code: "schema_validation_failed"`.

**Returns (viewport):**
```json
{
  "success": true,
  "result": {
    "success": true,
    "content": "$ ls -la\ntotal 12\n...",
    "rows": 12,
    "cols": 220,
    "total_scrollback_rows": 1024,
    "viewport_rows": 50
  }
}
```

**Returns (row range):** same shape plus `start_row` and `end_row` echoed back.
Row indexing is screen-absolute using stable absolute rows from `get_scroll_info()`.

### host.terminal.write

Send text or keystrokes to a terminal PTY. Non-blocking — returns as soon as the
bytes are queued.

**Args:**

| Arg | Type | Description |
|---|---|---|
| `terminal_id` | string | Terminal ID. Empty = active terminal. |
| `text` | string (required) | Text to send. |
| `raw` | boolean | Send bytes verbatim without processing escape sequences. **Default: `true`** for this capability (see note below). |

**Platform note:** `host.terminal.write` defaults `raw=true` because plugin SDKs
(Go, Rust) send real control characters in JSON strings (e.g. a literal `\r` byte),
and the MCP-side `c_unescape` step — which exists to convert LLM-typed escape strings
like `\\r` into real bytes — would corrupt those literal backslashes. If your plugin
builds escape sequences as backslash strings rather than as real bytes, pass `raw=false`.

**Platform availability:** the `bell_rung` counter and `shell_exited`/`shell_exit_code`
fields from `host.terminal.wait` depend on the ghostty-vt shim (built by
`scripts/build-extensions.sh`). The shim is compiled only for Unix/macOS; the Windows
terminal glue has no ghostty shim and `bell_rung` will always be `false` there.

**Returns:**
```json
{"success": true, "result": {"success": true, "bytes_sent": 3}}
```

### host.terminal.wait

Long-poll: block until new output settles (or timeout), then return the screen
content. The recommended pattern after `host.terminal.write`.

**Args:**

| Arg | Type | Description |
|---|---|---|
| `terminal_id` | string | Terminal ID. Empty = active terminal. |
| `timeout_ms` | integer | Max wait in ms. Default 30000. |
| `settle_ms` | integer | Wait for output to stop for this many ms before returning. Default 500. |

**Returns:**
```json
{
  "success": true,
  "result": {
    "success": true,
    "content": "$ echo hello\nhello\n$ ",
    "rows": 3,
    "cols": 220,
    "total_scrollback_rows": 1027,
    "viewport_rows": 50,
    "timed_out": false,
    "waited_ms": 612,
    "bell_rung": false
  }
}
```

Additional fields present only when the shell exits during the wait:

| Field | Type | Description |
|---|---|---|
| `bell_rung` | boolean | A standalone BEL character arrived during the wait. Useful as a fast-path turn-completion signal when the CLI agent is bell-capable. Unix/macOS only — always `false` on Windows. |
| `shell_exited` | boolean | The shell process exited during the wait. |
| `shell_exit_code` | integer | Exit code (only present when `shell_exited` is true). |

### Error code

All four capabilities share the error code `terminal_tool_error` when the delegated
`minerva_terminal_*` tool returns a failure:

```json
{
  "success": false,
  "error_code": "terminal_tool_error",
  "error_message": "No terminal found",
  "plugin_id": "my_plugin",
  "capability": "host.terminal.read"
}
```

A `schema_validation_failed` error is returned if you pass an unrecognized argument key.

### When to use these vs mcp.proxy:minerva_terminal_*

Use the dedicated capabilities (`host.terminal.list/read/write/wait`) when your plugin
needs fine-grained individual grants — each is grantable independently. Use
`mcp.proxy:minerva_terminal_list` (and similar) if you already have a broad
`mcp.proxy:*` grant and do not need per-capability control. The behavior and result
shapes are identical; the only difference is the grant mechanism.

`host.terminal.exec` is a separate capability for running a one-shot shell command
and capturing its output; it does not interact with open terminal tabs.

## PLUGIN_EVENT Trigger Type

Plugins can wake a Minerva agent chat when something significant happens (a CLI agent
turn completes, a scan finishes, a render is done). The mechanism is:

1. The plugin emits a `minerva/plugin_event` notification on stdout (declare the
   event in `events[]` in the manifest).
2. A `PLUGIN_EVENT` trigger (trigger_type=4) subscribes to that event and fires a
   `MESSAGE_EXISTING` action into the target agent chat.

### Creating a PLUGIN_EVENT trigger

```
minerva_create_trigger(
  name: "relay turn → agent chat",
  agent_id: "<agent-definition-id>",
  trigger_type: 4,            # PLUGIN_EVENT
  action_type: 1,             # MESSAGE_EXISTING
  plugin_id: "agent-relay",   # empty = any plugin
  plugin_event_name: "agent_relay.turn_completed",  # empty = any event
  consecutive_fire_limit: 5,  # 0 = unlimited
  initial_message: "A new agent turn is ready. terminal_id={terminal_id}",
  enabled: true
)
```

Event payload keys are merged into the trigger context, so `{terminal_id}` in
`initial_message` expands from the event payload.

### consecutive_fire_limit and the agent-chat-only reset caveat

`consecutive_fire_limit` (default 5; 0 = unlimited) prevents runaway loops: after
the trigger fires N consecutive times, it pauses. The counter and pause reset when a
human message lands in the target chat — **but only if the target is an agent chat**
(a chat driven by an agent definition). A paused trigger pointing at a plain
(non-agent) chat re-arms only via `minerva_update_trigger` (change `enabled` to
false then true again, or change another field).

This is acceptable for the primary use-case (MESSAGE_EXISTING into an agent chat,
which is the only action type that meaningfully interacts with a conversation loop).

### Declaring events in the manifest

```json
"events": [
  {
    "name": "my_plugin.thing_done",
    "description": "Emitted when a long-running operation completes.",
    "payload_schema": {
      "type": "object",
      "properties": {
        "terminal_id": {"type": "string"},
        "status": {"type": "string"}
      }
    }
  }
]
```

Undeclared event names log a warning but are still delivered. The manifest
`events[]` shape accepts either `payload_schema` or `description` — both parse.

### agent-relay as a reference consumer

The `agent-relay` plugin (in the plugins repo) is the canonical reference consumer:
it declares `"host.terminal.list"`, `"host.terminal.read"`, `"host.terminal.write"`,
`"host.terminal.wait"` in `permissions.host_capabilities`, and emits the
`agent_relay.turn_completed` event that a PLUGIN_EVENT trigger can subscribe to.

## Management Tools Reference

| Tool | Description |
|------|-------------|
| `minerva_plugin_help` | This guide (no id) or plugin-specific docs (with id) |
| `minerva_plugin_list` | List all installed plugins with status |
| `minerva_plugin_install` | Install from manifest.json path |
| `minerva_plugin_remove` | Uninstall (optionally delete data) |
| `minerva_plugin_start` | Launch plugin process |
| `minerva_plugin_stop` | Graceful shutdown |
| `minerva_plugin_restart` | Stop + start (misbehaving process) |
| `minerva_plugin_reload` | Opt-in scene swap; ordinary dev manifest validation/save + restart (reopen HTML panels); marketplace restart |
| `minerva_plugin_inspect` | Full manifest, capabilities, audit log |
| `minerva_plugin_state` | Latest pushed state snapshot |

## SDK declaration index

`Minerva/scripts/check-fast` compares these rows with the existing declaration
owners. The plugins repository checks guide/ledger links locally; final
qualification supplies both repository paths explicitly to
`scripts/check_plugin_docs.py --host-root … --plugins-root …`.
No generated contract snapshot or sibling-checkout assumption is used.
The census covers literal manifest reads in the top-level parser, panel and tool
entries, and `PluginDependencyContract.parse`; it excludes nested `settings[]`,
`editor_items[]`, `skills[]` and `setup` recipe fields. IPC coverage is the
`request_*` methods plus `get_bulk_payload_limit`, not every SDK member.

| Symbol | Contract | Author reference |
|---|---|---|
| `host.audio` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.chat.active` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.chat.input` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.chat.view_context` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.chat.view_speech` | host_capability | The active left panel can send `op: speak` with `text`, exact `voice`, `backend` and optional `style`, or `op: stop`. Its `on_left_chat` handler receives `speech_started` with duration in seconds and any timings, `speech_position` with audible seconds and pause state, then `speech_ended` with cancellation or error details. Speaker routes without a playback clock report `estimated: true`. |
| `host.chat_providers.register` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.core.session` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.dialogs.directory_picker` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.dialogs.file_picker` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.get_blob` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.get_node` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.get_state` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.list_open` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.mark_dirty` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.patch_state` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.put_blob` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.documents.set_state` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.echo` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.editors.export` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.editors.list` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.editors.open` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.delete` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.exists` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.list` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.mkdir` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.move` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.read` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.stat` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.files.write` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.models.list_models` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.models.list_providers` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.notes.create_from_editor` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.notes.create_image` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.notify` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.pdf.generate` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.permissions.grant_scope` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.project.current` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.project.open` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.providers.chat` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.settings.get` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.settings.list` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.speech_log` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.terminal.exec` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.terminal.list` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.terminal.read` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.terminal.wait` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `host.terminal.write` | host_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#42-capability-reference) |
| `mcp.proxy:` | capability_namespace | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#4-host-apis--capabilities-a-plugin-can-call) |
| `secrets:` | capability_namespace | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#4-host-apis--capabilities-a-plugin-can-call) |
| `host_owned_save` | plugin_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#31-there-is-one-dialect) |
| `live_reload` | plugin_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#31-there-is-one-dialect) |
| `plugin_dependencies` | plugin_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#31-there-is-one-dialect) |
| `project_export` | plugin_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#31-there-is-one-dialect) |
| `project_state` | plugin_capability | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#31-there-is-one-dialect) |
| `backend` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `backend.args` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `backend.entrypoint` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `backend.transport` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `backend.working_dir` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `capabilities` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `editor_items` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `events` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `host_api_version` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `id` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `knowledge` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `knowledge_project` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `log_stderr` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `name` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `panel_authority` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.filesystem` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.filesystem.mode` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.filesystem.paths` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.host_capabilities` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.host_events` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.network` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `permissions.network.mode` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `project_export` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `project_export.apply_channel` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `project_export.collect_channel` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `project_file` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `project_file.deserialize_channel` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `project_file.serialize_channel` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `requires_plugins` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `requires_plugins[].actions` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#required-providers-and-readiness) |
| `requires_plugins[].id` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#required-providers-and-readiness) |
| `requires_plugins[].min_version` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#required-providers-and-readiness) |
| `settings` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `settings_title` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `setup` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `skills` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `state` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `state.schema` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `tools` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `tools[].executor` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `tools[].name` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `tools[].tool_set` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.ipc_messages` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].chrome` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].chrome.suppress` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].entry` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].entry_scene` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].file_actions` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].file_extensions` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].fullscreen_capable` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].ipc_channels` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].kind` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].layout_hint` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].multi_window` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].undo` | manifest_field | HTML-only opt-in for backend history; [host contract](../../Docs/design/Plugin-platform-design.md#html-panel-history). |
| `ui.panels[].dictation` | manifest_field | HTML-only opt-in for `window.minerva.dictation`. Call `start(event)` from a trusted click and use the returned request ID for `finish`, `cancel`, or `status`. The host delivers a transcript only to the originating document. |
| `ui.panels[].file_dialogs` | manifest_field | HTML-only native folder picker opt-in; [host contract](../../Docs/design/Plugin-platform-design.md#html-native-folder-picker). |
| `ui.panels[].left_view` | manifest_field | Optional on a Godot scene panel. Set a stable `id` unique to the plugin, a chooser `label`, and optionally a `prompt` for the new chat. The panel appears above that chat when it is in front. The panel should suspend processing and viewport updates when it is hidden. `minerva_left_pane_view` addresses it as `plugin_id/view_id`. |
| `ui.panels[].name` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].native_save_extensions` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].paired_document_messages` | manifest_field | On paired HTML panels, a string array drawn from `ui.ipc_messages`. For these direct backend calls the host attaches the live `document` snapshot. The backend can return `document_edit` with `text` and `base_version`. The page receives `result.document_edit` with `applied` and either the new `version` or the error fields. |
| `ui.panels[].render_mode` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].save_mode` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].scripts` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `ui.panels[].write_guidance` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `version` | manifest_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#32-field-reference) |
| `_on_panel_apply_sync` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_capture_live_state` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_create_note_request` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_inject_toggle_changed` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_load_request` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_open_image` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_insert_image` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_export_image` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_loaded` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_redo_request` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_render_for_llm` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_restore_from_note` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_restore_project_state` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_restore_live_state` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_save_request` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_self_check` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_undo_request` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `_on_panel_unload` | panel_hook | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#71-panel-lifecycle-hooks-full-list) |
| `res://Scripts/Services/Annotations/AnnotationV2Schema.gd` | host_path | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#public-scene-sdk) |
| `res://Scripts/Services/Annotations/BuiltinKinds.gd` | host_path | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#public-scene-sdk) |
| `res://Scripts/Services/Documents/DocumentBuffer.gd` | host_path | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#public-scene-sdk) |
| `res://Scripts/Services/Plugins/AtomicFile.gd` | host_path | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#public-scene-sdk) |
| `res://Scripts/Services/Plugins/MinervaPluginPanel.gd` | host_path | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#public-scene-sdk) |
| `res://Scripts/UI/Controls/responsive_container.gd` | host_path | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#public-scene-sdk) |
| `MinervaIPC.get_bulk_payload_limit` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#contextual-calls-and-cancellation) |
| `MinervaIPC.request_bulk` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#contextual-calls-and-cancellation) |
| `MinervaIPC.request_capability` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#contextual-calls-and-cancellation) |
| `MinervaIPC.request_private` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#contextual-calls-and-cancellation) |
| `RequiredPlugins.release_page` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#required-providers-and-readiness) |
| `RequiredPlugins.repository` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#required-providers-and-readiness) |
| `handle_tool` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#contextual-calls-and-cancellation) |
| `handle_tool_with_context` | sdk_method | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#contextual-calls-and-cancellation) |
| `repo` | required_plugin_field | [guide](https://github.com/imrans-lab/minerva-plugins/blob/main/docs/PLUGIN_DEVELOPER_GUIDE.md#required-providers-and-readiness) |

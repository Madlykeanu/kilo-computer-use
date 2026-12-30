# kilo-computer-use

Local desktop computer-use MCP server for Kilo (Windows), modeled on the Sky window2 / windows_desktop contract. Zero npm dependencies — a Node stdio JSON-RPC server that drives a PowerShell helper using UI Automation and SendInput.

## What it does

- **Observe**: `list_windows`, `list_apps`, `get_window`, `get_window_state` — UIA accessibility tree (indexed elements, `invoke`/`value` flags, focused element) plus a screenshot of the **virtual screen** (union of all monitors, so multi-display setups work).
- **Act by element**: `click` (by `element_index`, via `InvokePattern` when available, otherwise element-center click), `set_value`, `perform_secondary_action`, `select_text`.
- **Act by coordinate**: `click`, `scroll`, `drag`, `move`, `move_relative`, `drag_handle` — screenshot-relative pixels, gated on the latest `screenshotId`. The helper uses `SetCursorPos` in virtual-screen pixels, so negative-origin monitors work.
- **Keyboard / clipboard**: `press_key`, `key_down`, `key_up`, `type_text`, `paste` (restores the previous clipboard), `clipboard_read`, `clipboard_write`, `clipboard_release`.
- **Safety**: the helper checks for a physical Escape press before every action and returns a stop message.

Element indexes are only valid for the state that produced them — re-capture `get_window_state` after every action.

## Requirements

- Windows 10/11, PowerShell 5.1, Node 18+ (tested with Node 22).
- No npm packages are needed.

## Install

Clone this repo anywhere, e.g. `C:\Users\<you>\computer-use`, then register it as an MCP server in your Kilo config (`~/.config/kilo/kilo.jsonc`):

```jsonc
"mcp": {
  "computer-use": {
    "type": "local",
    "command": ["node", "C:\\Users\\<you>\\computer-use\\server.mjs"],
    "enabled": true,
    "timeout": 60000
  }
}
```

Restart Kilo (or toggle the server via `/mcps`) so it loads. The server spawns `helper.ps1` once per tool call; params are passed through a file because PowerShell drops embedded double quotes from string arguments.

## Tools (24)

`list_windows`, `get_window_state`, `activate_window`, `click`, `press_key`, `type_text`, `set_value`, `scroll`, `drag`, `launch_app`, `get_screenshot`, `list_apps`, `get_window`, `move`, `move_relative`, `key_down`, `key_up`, `perform_secondary_action`, `select_text`, `paste`, `clipboard_read`, `clipboard_write`, `clipboard_release`, `drag_handle`.

## Tests

```powershell
node test-client.mjs    # MCP handshake, tools/list, observe, screenshot, activate
node test-actions.mjs   # click by element_index, then re-observe
node test-multi.mjs     # multi-display: virtual screenshot, second-monitor move/click/scroll/drag_handle, clipboard, secondary actions
node test-vlm.mjs       # screenshot -> local VLM (optional; needs a local model server, e.g. LM Studio)
```

`test-vlm.mjs` is optional and talks to a local model server (LM Studio at `http://localhost:1234/v1`) — point it at your own model if you want a vision loop; the server itself has no model dependency.

## Files

- `server.mjs` — zero-dependency Node stdio MCP server (JSON-RPC, `2024-11-05`).
- `helper.ps1` — UIA tree walk, SendInput/`mouse_event`/`keybd_event` P/Invoke, virtual-screen screenshot, Escape check.
- `test-*.mjs` / `test-helper.ps1` — end-to-end tests.

## Notes / known gaps

- Screenshots use `CopyFromScreen` (not Windows.Graphics.Capture), so secure-desktop / RDP content is not captured.
- `select_text` accepts `prefix`/`suffix` for API parity but currently selects all text.
- `paste` is implemented but not yet exercised by a test.

# kilo-computer-use

Local desktop computer-use MCP server for Kilo (Windows), using an observe-act-re-observe loop. Zero npm dependencies — a Node stdio JSON-RPC server that drives a PowerShell helper using UI Automation and SendInput.

## What it does

- **Observe**: `list_windows`, `list_apps`, `get_window`, `get_window_state` — UIA accessibility tree (indexed elements, `invoke`/`value` flags, focused element) plus a screenshot of the **virtual screen** (union of all monitors, so multi-display setups work).
- **Act by element**: `click` (by `element_index`, using an element-center mouse click for normal click semantics), verified `set_value`, `perform_secondary_action`, `select_text`.
- **Act by coordinate**: `click`, `scroll`, `drag`, `move`, `move_relative`, `drag_handle` — screenshot-relative pixels, gated on the latest `screenshotId`. The helper uses `SetCursorPos` in virtual-screen pixels, so negative-origin monitors work.
- **Keyboard / clipboard**: `press_key`, `key_down`, `key_up`, `type_text`, `paste` (restores the previous clipboard), `clipboard_read`, `clipboard_write`, `clipboard_release`.
- **Safety**: the helper checks for a physical Escape press before every action and returns a stop message.
- **Overlay** — Each monitor gets a click-through yellow status pill reading "Kilo is using your computer" and "Esc to cancel", with shimmering text, a soft halo, and animated inward-fading yellow edges. Windows clips out the center and uses per-pixel transparency before showing the overlay. It appears automatically during computer use and hides when the Kilo turn ends or is cancelled. A 12 s idle fallback remains for other MCP clients (override with `KILO_CU_OVERLAY_IDLE_MS`). `show_overlay` keeps it visible until the turn ends, `hide_overlay`, a physical Escape, or shutdown.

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

Copy `kilo-plugin.js` to `~/.config/kilo/plugin/computer-use.js` so Kilo forwards turn completion/cancellation to the overlay. Restart Kilo (or toggle the server via `/mcps`) so both load. The server keeps one persistent `helper.ps1` session over JSON-lines stdio; params are passed through a file because PowerShell drops embedded double quotes from string arguments.

Lifecycle debug logging is off by default. To enable it temporarily, create `%TEMP%\cache\computer-use\debug` or set `COMPUTER_USE_DEBUG=1`; plugin events and overlay transitions are appended to `%TEMP%\cache\computer-use\lifecycle.log`. Delete the `debug` file to stop logging.

## Tools (31)

`list_windows`, `get_window_state`, `activate_window`, `click`, `click_element`, `scroll_element`, `press_key`, `type_text`, `set_value`, `scroll`, `drag`, `launch_app`, `get_screenshot`, `list_apps`, `get_window`, `move`, `move_relative`, `key_down`, `key_up`, `perform_secondary_action`, `select_text`, `paste`, `clipboard_read`, `clipboard_write`, `clipboard_release`, `drag_handle`, `show_overlay`, `hide_overlay`, `input_state`, `diagnostic_state`, `close`.

## Tests

```powershell
node test-client.mjs       # MCP handshake, tools/list, observe, screenshot, activate, input_state, overlay
node test-actions.mjs      # click by element_index, then re-observe
node test-multi.mjs        # multi-display: virtual screenshot, second-monitor move/click/scroll/drag_handle, clipboard, secondary actions
node test-select-text.mjs  # live Notepad selection: TextPattern ranges, fallback modes, clipboard verification
node test-paste.mjs        # Notepad paste/typing, drag, stale screenshots, clipboard restore, background activation
node test-edge-cases.mjs   # already-foreground activation, minimized recovery, maximize/restore bounds, owned modal dialog
node test-overlay-auto.mjs # auto show, turn-end/cancel hide, idle fallback, manual override, window filtering
powershell.exe -NoProfile -File .\test-overlay-render.ps1 # off-screen frame and pixel checks
powershell.exe -NoProfile -File .\test-overlay-render.ps1 -Live # also show the frames briefly and simulate the Escape latch
node test-vlm.mjs          # screenshot -> local VLM (optional; needs a local model server, e.g. LM Studio)
```

`test-vlm.mjs` is optional and talks to a local model server (LM Studio at `http://localhost:1234/v1`) — point it at your own model if you want a vision loop; the server itself has no model dependency.

## Files

- `server.mjs` — zero-dependency Node stdio MCP server (JSON-RPC, `2024-11-05`).
- `kilo-plugin.js` — forwards Kilo session completion/cancellation for native-style overlay turn lifecycle.
- `helper.ps1` — UIA tree walk, SendInput/`mouse_event`/`keybd_event` P/Invoke, virtual-screen screenshot, Escape check.
- `test-*.mjs` / `test-helper.ps1` — end-to-end tests.

## Notes / known gaps

- The Kilo plugin signals turn completion/cancellation through a per-process local file under the temp directory. Without the plugin, automatic overlay hiding uses an inactivity fallback (default 12 s, `KILO_CU_OVERLAY_IDLE_MS`). The helper requests screenshot exclusion with `WDA_EXCLUDEFROMCAPTURE` on supported Windows versions. Capture behavior depends on Windows and the recording method.
- Screenshots use `CopyFromScreen` (not Windows.Graphics.Capture), so secure-desktop / RDP content is not captured.
- Owned modal dialogs appear as a `ControlType.Window` descendant in the owner's UIA tree rather than a separate `list_windows` entry; target the owner window and its child indexes.
- Input to higher-integrity/elevated or UIAccess windows is blocked explicitly with `WINDOWS_ELEVATED_TARGET_BLOCKED`; run Kilo as administrator to control those targets.

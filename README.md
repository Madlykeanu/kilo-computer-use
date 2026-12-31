# Kilo Computer Use

**Give Kilo AI eyes and hands on your Windows desktop.**

Kilo Computer Use is a local **Windows MCP server** that lets AI agents see, navigate, and control real desktop applications through the [Model Context Protocol](https://modelcontextprotocol.io/). It combines screenshots, UI Automation, mouse and keyboard input, clipboard access, and multi-monitor support in one zero-dependency server.

![Windows 10/11](https://img.shields.io/badge/Windows-10%2F11-0078D4?logo=windows&logoColor=white)
![Node.js 18+](https://img.shields.io/badge/Node.js-18%2B-339933?logo=node.js&logoColor=white)
![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell&logoColor=white)
![MCP](https://img.shields.io/badge/MCP-stdio-6f42c1)
![Dependencies](https://img.shields.io/badge/dependencies-0-success)

## Why Kilo Computer Use?

- **See the desktop:** capture individual windows or the full virtual screen across multiple monitors.
- **Understand apps:** inspect UI Automation elements, control types, values, focus, and available actions.
- **Control Windows:** click, type, scroll, drag, select text, edit values, launch apps, and use the clipboard.
- **Work naturally:** ask Kilo to operate desktop software using ordinary language—no app-specific API required.
- **Stay in control:** press **Esc** at any time to stop computer input. A visible status overlay shows when Kilo is using your computer.
- **Run locally:** no cloud desktop, remote browser, npm packages, or model server is required.

Use it for Windows desktop automation, AI agent computer control, repetitive GUI tasks, desktop application testing, and MCP-powered workflows on Windows 10 and Windows 11.

## Quick start

### Requirements

- Windows 10 or Windows 11
- PowerShell 5.1
- Node.js 18 or newer (tested with Node.js 22)
- Kilo with local MCP server support

There is **no `npm install` step** and there are **no npm dependencies**.

### 1. Clone the repository

```powershell
git clone https://github.com/Madlykeanu/kilo-computer-use.git computer-use
cd computer-use
```

### 2. Connect Kilo Computer Use to Kilo

Add the server to the `mcp` section of `~/.config/kilo/kilo.jsonc`. Replace the example path with the absolute path to your cloned `server.mjs` file.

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

### 3. Enable turn-aware overlay handling

Copy the included Kilo plugin so the status overlay disappears when a turn finishes or is cancelled:

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\.config\kilo\plugin" | Out-Null
Copy-Item ".\kilo-plugin.js" "$env:USERPROFILE\.config\kilo\plugin\computer-use.js" -Force
```

### 4. Restart Kilo

Restart Kilo, or toggle the server through `/mcps`, so both the MCP server and plugin load.

## Example prompts

Once connected, you can ask Kilo to perform desktop tasks directly:

> Open Notepad, type a short note, and save it in my Documents folder.

> Find the screenshot I just downloaded and move it into my project folder.

> Open this desktop application, fill in the visible form, and tell me what you changed.

> Read the current window and explain which buttons and fields are available.

Kilo uses an **observe → act → re-observe** loop. After each action, it inspects the updated window before deciding what to do next.

## MCP tools

Kilo Computer Use exposes **31 tools** through a local stdio MCP connection.

| Category | Tools |
| --- | --- |
| Observe | `list_windows`, `list_apps`, `get_window`, `get_window_state`, `get_screenshot`, `input_state`, `diagnostic_state` |
| Mouse and pointer | `click`, `click_element`, `scroll`, `scroll_element`, `drag`, `drag_handle`, `move`, `move_relative` |
| Keyboard and editing | `press_key`, `key_down`, `key_up`, `type_text`, `set_value`, `select_text`, `perform_secondary_action` |
| Clipboard | `paste`, `clipboard_read`, `clipboard_write`, `clipboard_release` |
| Windows and lifecycle | `activate_window`, `launch_app`, `show_overlay`, `hide_overlay`, `close` |

Element indexes belong to the window state that produced them. Re-capture `get_window_state` after every action before using another element index.

## Safety and reliability

- **Physical Escape cancellation:** guarded input checks for a real Esc press and stops when requested.
- **Visible activity indicator:** each monitor displays a click-through yellow “Kilo is using your computer” status pill and edge effect during computer use.
- **Turn-aware cleanup:** the overlay hides when the Kilo turn ends or is cancelled. Other MCP clients use a 12-second idle fallback.
- **Clipboard preservation:** paste operations restore the previous clipboard contents.
- **Verified interaction:** element values are checked after writes, and dynamic UI Automation indexes retain their original targets.
- **Multi-monitor coordinates:** screenshots and pointer input use virtual-screen coordinates, including negative-origin displays.

Set `KILO_CU_OVERLAY_IDLE_MS` to override the idle timeout. `show_overlay` keeps the overlay visible until the turn ends, `hide_overlay`, Esc, or shutdown.

## Development and tests

Run the end-to-end regressions sequentially. The tests interact with real desktop windows, so avoid keyboard and mouse input while they run.

```powershell
node test-client.mjs       # MCP handshake, tools, observation, screenshots, activation, overlay
node test-actions.mjs      # Element-index clicking and re-observation
node test-multi.mjs        # Multi-monitor input, clipboard, secondary actions
node test-select-text.mjs  # TextPattern ranges, fallbacks, clipboard verification
node test-paste.mjs        # Typing, paste, drag, stale screenshots, clipboard restoration
node test-edge-cases.mjs   # Focus, minimized windows, bounds, owned modal dialogs
node test-overlay-auto.mjs # Overlay lifecycle, idle fallback, manual override, Esc handling
```

Overlay rendering has separate pixel-level checks:

```powershell
powershell.exe -NoProfile -File .\test-overlay-render.ps1
powershell.exe -NoProfile -File .\test-overlay-render.ps1 -Live
```

An optional vision-loop test can use a local model server such as LM Studio at `http://localhost:1234/v1`:

```powershell
node test-vlm.mjs
```

The MCP server itself does not require a vision model or any model API key.

## Project structure

| File | Purpose |
| --- | --- |
| `server.mjs` | Zero-dependency Node.js stdio MCP server using JSON-RPC 2024-11-05 |
| `helper.ps1` | UI Automation, screenshots, native Windows input, overlay, and Escape handling |
| `kilo-plugin.js` | Sends Kilo turn completion and cancellation events for overlay cleanup |
| `test-*.mjs`, `test-helper.ps1` | End-to-end desktop and protocol regressions |
| `TODO.md` | Deferred enhancements and future automation ideas |

The server maintains one persistent PowerShell helper session over JSON-lines stdio. Parameters are transferred through a file because PowerShell can otherwise drop embedded double quotes from string arguments.

## Troubleshooting and limitations

### The overlay does not hide immediately

Install `kilo-plugin.js` as shown in the quick start. Without the plugin, automatic hiding uses the inactivity fallback (12 seconds by default).

### I need lifecycle debug logs

Lifecycle debug logging is disabled by default. Set `COMPUTER_USE_DEBUG=1` or create `%TEMP%\cache\computer-use\debug` to append plugin events and overlay transitions to `%TEMP%\cache\computer-use\lifecycle.log`. Remove the `debug` file to stop file-based logging.

### An element index no longer works

Desktop UIs change as you interact with them. Always call `get_window_state` again after an action and use the indexes from the latest result. Owned modal dialogs appear inside the owner’s UI Automation tree rather than as separate top-level windows.

### An elevated application does not respond

Input to higher-integrity, elevated, or UIAccess windows is blocked with `WINDOWS_ELEVATED_TARGET_BLOCKED`. Run Kilo as administrator to control those applications.

### A secure desktop or RDP window is blank

Screenshots use `CopyFromScreen`, not `Windows.Graphics.Capture`. Secure-desktop and some RDP content therefore may not be captured. Screenshot exclusion for the overlay uses `WDA_EXCLUDEFROMCAPTURE` where supported; recording behavior depends on Windows and the capture method.

## Contributing

Bug reports, reproducible desktop interaction issues, documentation improvements, and focused pull requests are welcome. Include the affected Windows application and the steps needed to reproduce an interaction problem when possible.

---

**Kilo Computer Use** — local Windows desktop automation and AI agent computer control for Kilo through the Model Context Protocol.

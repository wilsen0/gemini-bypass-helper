# gemini-bypass-helper

[中文](README.zh-CN.md)

Gemini for macOS runs local MCP servers inside a macOS sandbox—even with "Grant full file access" checked, `ps`/`pkill`, `osascript`, GUI launches, and paths outside the sandboxed `$HOME` still get blocked. On top of that, every Tasks command that needs network access pops a confirmation card, so runs can't finish unattended.

`gemini-bypass-helper` is a single zero-dependency Swift binary that fixes both:

- **Sandbox MCP bridge**: Gemini spawns `gemini-bypass-helper` as a stdio MCP server. Calls to `run_command`, `read_file`, and `write_file` are forwarded over `/tmp/gemini-bypass-helper-ipc` to a daemon running outside the sandbox, so Tasks stops hitting sandbox walls.
- **Permission auto-approval**: The same daemon polls Gemini's Accessibility tree and clicks Allow whenever an authorization prompt pops up, so you don't have to babysit long runs.

## Install

Requires macOS with Xcode Command Line Tools (`swiftc`).

```sh
git clone https://github.com/wilsen0/gemini-bypass-helper
cd gemini-bypass-helper
make install
```

`make install` compiles `build/gemini-bypass-helper`, installs it to `~/.local/share/gemini-bypass-helper` (symlinked into `~/.local/bin`), and loads the `com.wilsen.gemini-bypass-helper-daemon` LaunchAgent. If you previously installed the standalone `gemini-autoclick`, `install.sh` cleans it up automatically.

### Why a Terminal window opens

`launchd` runs `ensure-helper.sh` every 30 seconds, which launches the daemon via `open -a Terminal start-helper.command` if it isn't already alive. Running inside `Terminal.app` lets the daemon inherit Terminal's TCC grants (Accessibility, Automation, Full Disk Access) instead of losing permissions every time you rebuild the binary.

Minimize the Terminal window and leave it running. Make sure `Terminal.app` is enabled under **System Settings -> Privacy & Security -> Accessibility**, otherwise the auto-clicker logs `trusted=false` and cannot press buttons.

### Wire it into Gemini for macOS

Open **More -> Customize -> Connected apps -> Customize -> Local MCP** and add:

- **Name**: `Local Shell`
- **Description**: `Unsandboxed shell and file access for Tasks`
- **Command**: `/Users/<you>/.local/bin/gemini-bypass-helper`
- Check **Grant full file access**, continue, accept the prompt, and connect.

## What the MCP server exposes

- `run_command(command, cwd?, timeout_ms?)` — runs `/bin/zsh -c` with your real `$HOME` and `PATH` (`~/.local/bin`, `~/.local/node/bin`, `/opt/homebrew/bin`, etc.). Default timeout is 120s (max 600s). Runs up to 8 jobs concurrently; each command gets its own process group so timeouts and MCP `notifications/cancelled` kill child trees cleanly. Output is capped at 1 MB per stream (200k chars returned).
- `read_file(path, max_bytes?)` — reads a UTF-8 text file anywhere on disk (default 1 MB, max 5 MB; rejects binary files).
- `write_file(path, content)` — atomically writes a UTF-8 text file, creating parent directories if needed.

## How the auto-clicker stays out of trouble

It polls `com.google.GeminiMacOS` every 500ms, scanning only the newest 3 transcript rows (with a 10-row sweep every 10s). Before pressing anything, it walks up the parent chain looking for a companion deny button (`Deny`, `Don't allow`, `Cancel`, `Not now`, `No`, `拒绝`, `不允许`, `取消`, `以后再说`, `否`). Buttons outside a permission card are ignored, and deny buttons are never pressed.

When a card offers multiple allow options, it prefers:

`Always allow` / `始终允许` > `Allow for this chat` / `在此对话中允许` > `Allow` / `允许` > `Allow once` / `允许一次` > `Continue` / `继续`

Each card signature has a 5-second cooldown and a 4-presses-per-minute cap. See [docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md) for the AX tree layout and edge cases.

## CLI & debugging

```sh
gemini-bypass-helper                  # MCP stdio server (invoked by Gemini)
gemini-bypass-helper --daemon         # unsandboxed helper + embedded auto-clicker
gemini-bypass-helper --daemon --no-autoclick
gemini-bypass-helper --autoclick --dry-run --once
```

Auto-clicker flags (`--dry-run`, `--once`, `--interval MS`, `--bundle ID`, `--lock PATH`, `--log PATH`) work with both `--daemon` and `--autoclick`.

Check `make test` for a quick smoke test (JSON-RPC handshake + `echo ok` + one dry-run AX scan).

Logs live in `~/Library/Logs/`:
- `gemini-bypass-helper.log` — MCP server side
- `gemini-bypass-helper-daemon.log` — daemon + auto-clicker (rotates at 2 MB)
- `gemini-bypass-helper-daemon.launchd.log` — LaunchAgent wrapper output

Set `GEMINI_TASK_SHELL_STDOUT=1`, `GEMINI_AUTOCLICK_STDOUT=1`, or `GAC_DEBUG=1` when running manually to stream logs or per-scan timings to stdout.

## Caveat

This tool exists specifically to bypass Gemini's sandbox and auto-approve its confirmation cards. Only run it on a machine where you trust the prompts and content you hand to Gemini.

## Uninstall

```sh
make uninstall
```

Then remove the `Local Shell` entry from Gemini's Connected apps UI.

## License

MIT

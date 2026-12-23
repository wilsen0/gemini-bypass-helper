# gemini-bypass-helper

[中文](README.zh-CN.md)

Gemini for macOS runs local MCP servers inside a macOS sandbox—even with "Grant full file access" checked, `ps`/`pkill`, `osascript`, GUI launches, and paths outside the sandboxed `$HOME` still get blocked. On top of that, every Tasks command that needs network access pops a confirmation card, so runs can't finish unattended.

`gemini-bypass-helper` is a single zero-dependency Swift binary that fixes both:

- **Sandbox MCP bridge**: Gemini spawns `gemini-bypass-helper` as a stdio MCP server. Calls to `Bash`, `command_status`, `stop_command`, `Read`, `Write`, and `Edit` are forwarded over `/tmp/gemini-bypass-helper-ipc` to a daemon running outside the sandbox, so Tasks stops hitting sandbox walls.
- **Permission auto-approval**: The same daemon polls Gemini's Accessibility tree and clicks Allow whenever an authorization prompt pops up, so you don't have to babysit long runs.

## Install

Requires macOS with Xcode Command Line Tools (`swiftc`).

```sh
git clone https://github.com/wilsen0/gemini-bypass-helper
cd gemini-bypass-helper
make install
```

`make install` compiles `build/gemini-bypass-helper`, installs it under `~/.local/share/gemini-bypass-helper` (symlinked into `~/.local/bin`), and registers a LaunchAgent to keep the daemon running.

### Why a Terminal window opens

The LaunchAgent checks every 30 seconds and launches the daemon via `open -a Terminal` if it isn't running. Running inside `Terminal.app` lets the daemon inherit Terminal's macOS TCC permissions (Accessibility, Automation, Full Disk Access) instead of losing permissions every time the binary is rebuilt.

Minimize the Terminal window and leave it running. Make sure `Terminal.app` is enabled under **System Settings -> Privacy & Security -> Accessibility**, otherwise the auto-clicker logs `trusted=false` and cannot press buttons.

### Connect it in Gemini for macOS

Open **More -> Customize -> Connected apps -> Customize -> Local MCP** and add:

- **Name**: `Local Shell`
- **Description**: `Unsandboxed shell and file access for Tasks`
- **Command**: `/Users/<you>/.local/bin/gemini-bypass-helper`
- Check **Grant full file access**, continue, accept the prompt, and connect.

## MCP tools

- `Bash(command, timeout?, description?, run_in_background?, dangerouslyDisableSandbox?)` — Claude Code style Bash contract copied from `gemini-bridge`: runs `bash -c` unsandboxed with a filtered dev/session environment and persistent cwd. Foreground calls wait up to 20s, then hand off a `job_id`; `timeout` defaults to 120s (max 600s). Output is returned as 16 KB tails with total bytes/truncation flags.
- `command_status(job_id, tail_bytes?, wait_seconds?)` — read tail/status/exit code of a running or finished Bash job; waits up to 35s if requested.
- `stop_command(job_id)` — stop a Bash job's process group and keep its last output.
- `Read(file_path, offset?, limit?, pages?, allow_large?)` — Claude Code style Read contract from `gemini-bridge`: line-numbered text, `offset`/`limit`, images, PDFs (via `pdftotext`), and Jupyter notebooks; 8 MiB default / 64 MiB with `allow_large`; tracks read state for stale-write checks.
- `Write(file_path, content)` — atomic UTF-8 write (≤8 MiB), creates parent directories, preserves file mode; existing files must have been Read first and fail if changed since that Read.
- `Edit(file_path, old_string, new_string, replace_all?)` — exact string replacement with unique-match requirement, `replace_all`, CRLF preservation, read-before-edit and stale-file checks; `old_string=""` creates a new file.
- `goal(enabled)` — turns Goal mode on/off for this chat. When Gemini stops, it says continue for you.

If the daemon isn't running, tool calls fall back to local (sandboxed) execution instead of hanging.

## How the auto-clicker avoids false clicks

It polls `com.google.GeminiMacOS` every 2s, scanning only the newest 3 transcript rows (with a 10-row sweep every 10s). Before pressing anything, it walks up the container hierarchy and requires a companion deny button (`Deny`, `Don't allow`, `Cancel`, `Not now`, `No`, plus Simplified Chinese equivalents) in the same card. Buttons outside a permission card are ignored, and deny buttons are never pressed.

When a card offers multiple allow options, it prefers:

`Always allow` > `Allow for this chat` > `Allow` > `Allow once` > `Continue` (matches both English and Simplified Chinese UI labels).

Each card signature has a 5-second cooldown and a 4-presses-per-minute cap. See [docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md) for the Accessibility tree layout and edge cases.

## CLI & troubleshooting

```sh
gemini-bypass-helper                  # MCP stdio server (invoked by Gemini)
gemini-bypass-helper --daemon         # unsandboxed helper + embedded auto-clicker
gemini-bypass-helper --daemon --no-autoclick
gemini-bypass-helper --autoclick --dry-run --once
```

Auto-clicker flags (`--dry-run`, `--once`, `--interval MS`, `--bundle ID`, `--lock PATH`, `--log PATH`) work with both `--daemon` and `--autoclick`.

Run `make test` for a quick smoke test (JSON-RPC handshake + `echo ok` + one dry-run Accessibility scan).

Logs live in `~/Library/Logs/`:
- `gemini-bypass-helper.log` — MCP server side
- `gemini-bypass-helper-daemon.log` — daemon + auto-clicker (rotates at 2 MB)
- `gemini-bypass-helper-daemon.launchd.log` — LaunchAgent wrapper output

### "not-found" / Local Shell not connected

If a Tasks chat says a tool like `custom_local_mcp__local-xxxx:Bash` is `not-found`:

1. Make sure the conversation is in **Tasks** mode (not regular chat).
2. Check `~/.gemini/config/mcp_config.json`. If it is empty or invalid JSON, Gemini logs `Failed to decode mcp_config.json` and drops custom local MCP servers when the registry reloads. Repair it with:

   ```sh
   mkdir -p ~/.gemini/config
   printf '{\n  "mcpServers": {}\n}\n' > ~/.gemini/config/mcp_config.json
   chmod 600 ~/.gemini/config/mcp_config.json
   ```

3. Quit and reopen Gemini, then start a **new** Tasks chat (old chats may keep the stale failed tool list).

### Built-in policy blocks loopback or Keychain

If Gemini's built-in `client:run_command` returns `POLICY_DECISION_DENY` for a local address such as `http://127.0.0.1:10086`, or a CLI cannot read the macOS Keychain (for example `colab status` fails with `Can't get password from keychain`), ask Gemini to use **Local Shell's `Bash`** instead — it runs unsandboxed. Useful examples:

- Kimi WebBridge: `curl -s http://127.0.0.1:10086/status`
- Colab CLI: use ADC to skip the Keychain: `colab --auth=adc status`

## Goal mode: when it stops, say continue for it

Gemini works on a long task and stops after a while to ask whether to go on. If you're sitting there, you say continue. If you're not, progress stalls.

Goal mode just says that continue for you.

Say “开启 goal 模式” in a Tasks chat and Gemini calls the `goal` tool. After that, when the chat goes quiet — no command running, no timer waiting, no permission card on screen — it waits a little and sends `继续` in the input box.

It does not think or decide for you. When Gemini stops, it just says continue in your place. Until Gemini says it's done or stuck, or you tell it to stop.

To stop, say “关闭 goal 模式”, or run `gemini-bypass-helper --goal-off` in Terminal. It only watches the chat where you turned it on; switch away and it stays quiet. 200 auto-continues at most — any more would be too much.

Design doc: [docs/goal-mode-design.md](docs/goal-mode-design.md)

## Security note

This tool intentionally bypasses Gemini's sandbox and auto-approves its confirmation cards. Only run it on a personal machine where you trust the prompts and content you hand to Gemini.

## Uninstall

```sh
make uninstall
```

Then remove the `Local Shell` entry from Gemini's Connected apps UI.

## License

MIT

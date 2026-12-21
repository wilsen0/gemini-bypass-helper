# gemini-bypass-helper

Give **Gemini for macOS** Tasks mode (`com.google.GeminiMacOS`) full, unsandboxed
shell and file access via a local MCP server.

[中文说明](README.zh-CN.md)

## Why

Gemini Tasks runs `client:run_command` inside a `sandbox-exec` sandbox that:

- sets `$HOME` to `~/.gemini/users/<user>` instead of the real home
- only allows files under connected folders + a restricted `$HOME` + `/tmp`
- blocks `ps`, `kill`, `pkill`, `osascript`, `open -a`, GUI apps, `pbcopy`, `screencapture`
- has a stripped `PATH` (often no `~/.local/bin`)
- blocks network unless `RequiresNetworkAccess` is approved

The app also spawns custom local MCP servers inside a sandbox (even with "full
file access", `process-info` / `signal` / AppleEvents stay blocked). This
project therefore combines two processes:

```
Gemini Tasks agent
  └─ MCP server (gemini-bypass-helper, spawned by Gemini, sandboxed)
       └─ /tmp/gemini-bypass-helper-ipc  (file spool)
            └─ helper daemon (gemini-bypass-helper-daemon --helper, unsandboxed)
                 └─ /bin/zsh -c <command>   (real HOME, full disk, network, ps/pkill/osascript/open)
```

The helper is started through Terminal.app (which already has macOS TCC
permissions) so it also inherits Terminal's Accessibility / Automation /
Screen Recording grants. If the helper is not running, the MCP server falls back
to executing locally (sandboxed, like before).

## Tools exposed to Gemini

| Tool | Description |
| --- | --- |
| `run_command` | Run any shell command via `/bin/zsh -c`. Params: `command`, `cwd?`, `timeout_ms?` (default 120000, max 600000). Returns `exit_code`, `stdout`, `stderr`. |
| `read_file` | Read any file as UTF-8 text (`path`, `max_bytes?`). |
| `write_file` | Write text anywhere, creating parent directories (`path`, `content`). |

In a Task chat the tool is visible to the model as
`custom_local_mcp__<server-id>:run_command` (server id is generated when you add
the MCP server, e.g. `local-296f29`). The server's `instructions` tell the model
to use it whenever the built-in sandboxed tool fails.

## Install

```sh
git clone <repo-url> gemini-bypass-helper
cd gemini-bypass-helper
make install
```

`make install` builds the binary and:

- installs to `~/.local/share/gemini-bypass-helper/` (plus symlinks in `~/.local/bin/`)
- writes LaunchAgent `~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist`
  which starts the helper at login and checks every 30 s that it is alive
- starts the helper (a Terminal window appears; minimise it — keep Terminal.app running)

Then add the MCP server in Gemini:

1. Sidebar **More (更多)** → **Customize (自定义)** → **Connected apps (关联应用)** → **Customize (自定义)**
2. Tab **Local MCP (本地 MCP)**
   - Name: `Local Shell`
   - Description: `Unsandboxed shell and file access for Tasks`
   - Command: `/Users/<you>/.local/bin/gemini-bypass-helper`
   - Tick **Grant full file access (授予完整文件访问权限)**
3. Continue → tick the risk consent checkbox → Connect (关联)

> Note: the "full file access" checkbox is stored in
> `~/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store`
> (`ZSANDBOXCONFIGDATA` JSON: `allowAllFileReads/Writes/Executes`, `allowNetwork`, `allowIPC`).
> If the checkbox does not persist, quit Gemini, set that JSON for your
> `local-*` row, and relaunch Gemini. The helper IPC itself works in default
> sandbox mode too because it uses `/tmp`.

## Verify

In a Tasks chat ask:

> 请调用 Local Shell MCP 的 run_command 执行：echo HOME=$HOME; ps -ax | head -3; osascript -e 'return "ok"'

Expected: `HOME=/Users/<you>`, real `ps` output, `ok`. Logs:

```sh
tail -f ~/Library/Logs/gemini-bypass-helper.log          # MCP server side
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log   # helper jobs
```

## Control

```sh
# Pause helper
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)

# Resume / restart
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist
launchctl kickstart gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon

# Uninstall (also remove Local Shell from Gemini's Connected apps UI)
make uninstall
```

## IPC security

The spool dir is `/tmp/gemini-bypass-helper-ipc` (mode `0700`). Requests are
atomically renamed `*.req` JSON files; the helper only accepts regular files
owned by the current uid and never follows symlinks. Requests/responses are
deleted after use; stale files older than 10 minutes are cleaned up.

## Performance & stability

- **Concurrent jobs**: the helper runs up to 8 tool calls in parallel; a slow command no longer blocks other calls (fast call latency stays ~30 ms while a 2 s command runs).
- **Event-driven IPC**: the helper wakes on kqueue events on the spool directory with a 500 ms safety timer instead of busy-polling; idle CPU is ~0.2% (previously ~1%).
- **Fast liveness detection**: the helper holds an exclusive `flock()` on `helper.lock` and writes a heartbeat every 1.5 s. When the helper dies, the MCP side notices in <0.3 s: it falls back locally if the request was never claimed, or reports `helper crashed ... outcome unknown` instead of silently running a side-effecting command twice.
- **Single instance**: the same lock prevents duplicate helpers (extra instances retry for 3 s and exit).
- **Process-group isolation & timeout**: commands are spawned with `posix_spawn` in their own process group with clean signal masks. Timeout/cancel sends SIGTERM, then SIGKILL after 400 ms, killing the whole process tree (no orphaned children).
- **Cancellation**: MCP handles `notifications/cancelled` and aborts the helper job (observed cancel latency ~50 ms); queued requests that were already cancelled never start.
- **Bounded memory & disk**: command output goes to temp files and only the first 1 MB per stream is read back (responses capped at 200k chars); `read_file` reads a bounded prefix instead of loading whole files. Stale IPC files (15 min) and temp files (1 h) are cleaned up; requests whose client process is gone are dropped.
- **Robust stdio**: tool calls run asynchronously, stdout writes are locked, `SIGPIPE` is ignored, and on stdin EOF in-flight requests get a short grace period before being cancelled.
- **Log rotation**: logs rotate at 2 MB (`.1` backup). The LaunchAgent checks the helper every 30 s.

## Limitations

- Gemini may impose its own timeout on MCP tool calls; for long-running servers
  use `nohup ... >/dev/null 2>&1 &` inside `run_command`.
- AppleEvents targets (e.g. controlling other apps via `osascript`) may still
  trigger macOS Automation prompts the first time.
- Closing the Terminal.app window that hosts the helper kills it; the
  LaunchAgent restarts it within 30 s (or `launchctl kickstart`).
- Tested with Gemini for macOS 1.159 on macOS 26.

## License

[MIT](LICENSE)

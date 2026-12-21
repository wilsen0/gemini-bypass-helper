# gemini-bypass-helper

A single macOS daemon that makes **Gemini for macOS** (`com.google.GeminiMacOS`)
Tasks mode actually usable without manual babysitting:

1. **Unsandboxed shell & file access** — a local MCP server + helper daemon lets
   Gemini Tasks run arbitrary commands with the real `HOME`, full disk, network,
   `ps`/`pkill`, `osascript`, `open -a`, GUI tools, etc.
2. **Automatic permission approval** — an embedded Accessibility auto-clicker
   presses **Allow / 始终允许** on Gemini's permission cards (network access,
   folder access, computer-use, MCP consent, ...) so Tasks never stalls waiting
   for a click.

> ⚠️ **Heads-up:** the helper executes commands requested by Gemini Tasks
> unsandboxed, and the auto-clicker approves every card it recognises as a
> permission card (including network, browser/computer-use and MCP consents).
> That is the point of this tool — use it at your own risk.

[中文说明](README.zh-CN.md)

## Why both parts?

Gemini Tasks runs built-in commands inside a `sandbox-exec` sandbox:

- `$HOME` is set to `~/.gemini/users/<user>`, not the real home
- only connected folders + a restricted `$HOME` + `/tmp` are writable
- `ps`, `kill`, `pkill`, `osascript`, `open -a`, GUI apps, `pbcopy`,
  `screencapture` are blocked
- `PATH` is stripped (no `~/.local/bin`)
- network access and some folder/computer-use actions require an approval card
  every time; the permission state is server-side and the in-app "always allow"
  toggle does not stick

Custom local MCP servers are also spawned inside a sandbox by Gemini — even with
"grant full file access", `process-info`, signals and AppleEvents stay blocked.
So this project runs a daemon **outside** the sandbox (launched through
Terminal.app so it inherits Terminal's TCC permissions) and talks to the
sandboxed MCP server through a `/tmp` file spool:

```
Gemini Tasks agent
 ├─ built-in tools (sandboxed) ── permission cards ──► autoclick thread (AX)
 └─ Local MCP server (gemini-bypass-helper, sandboxed)
      └─ /tmp/gemini-bypass-helper-ipc  (file spool)
           └─ daemon: gemini-bypass-helper-daemon --daemon  (unsandboxed)
                ├─ job queue → /bin/zsh -c ...  (real HOME, full disk, network, ps/pkill/osascript/open)
                └─ autoclick thread (Accessibility AX scan every 500 ms → presses Allow)
```

Both features live in one binary and one daemon: one LaunchAgent, one Terminal
window (minimisable), one log, one lock.

## Tools exposed to Gemini

| Tool | Description |
| --- | --- |
| `run_command` | Run any shell command via `/bin/zsh -c`. Params: `command`, `cwd?`, `timeout_ms?` (default 120000, max 600000). Returns `exit_code`, `stdout`, `stderr`. |
| `read_file` | Read any text file (`path`, `max_bytes?`, default 1 MB, max 5 MB). |
| `write_file` | Write text anywhere, creating parent directories (`path`, `content`). |

In a Task chat the tool appears as
`custom_local_mcp__<server-id>:run_command` (the server id is generated when
you add the MCP server, e.g. `local-296f29`). The server's `instructions` tell
the model to prefer it whenever the built-in sandboxed tool is too limited.

## Auto-approval behavior

The embedded auto-clicker uses the macOS Accessibility API:

- scans Gemini's window every 500 ms; only the newest 3 transcript rows (last
  10 rows every 10 s as a safety net)
- matches allow buttons (`始终允许`, `始终允许`, `允许一次`, `在此对话中允许`,
  `允许`, `Allow`, `Always allow`, `Allow once`, `Continue`, ...), preferring
  the most permanent option
- **safety gate:** only presses when the same card container also has a
  deny/cancel button (`拒绝`, `不允许`, `取消`, `以后再说`, `Deny`, `Cancel`,
  `Not now`, ...); deny buttons are never pressed
- 5 s cooldown per card, backoff after 4 presses / 60 s
- logs every press to the daemon log (`[autoclick] PRESS ...` / `OK pressed`)

Details and AX tree sample: [docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md),
[docs/ax-tree-sample.txt](docs/ax-tree-sample.txt).

## Install

Requirements: macOS with a logged-in GUI session, Xcode Command Line Tools
(`swiftc`), Gemini for macOS signed in.

```sh
git clone git@github.com:wilsen0/gemini-bypass-helper.git
cd gemini-bypass-helper
make install
```

`make install` builds `src/main.swift` + `src/autoclick.swift` and:

- installs to `~/.local/share/gemini-bypass-helper/`
- symlinks `~/.local/bin/gemini-bypass-helper` and `gemini-bypass-helper-daemon`
- writes LaunchAgent `~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist`
  (runs at login and every 30 s checks the daemon is alive)
- removes a legacy standalone `gemini-autoclick` install if present
- starts the daemon through Terminal.app (a Terminal window appears; minimise it
  — keep Terminal.app running)

Then add the local MCP server in Gemini:

1. Sidebar **More (更多)** → **Customize (自定义)** → **Connected apps (关联应用)** → **Customize (自定义)**
2. Tab **Local MCP (本地 MCP)**
   - Name: `Local Shell`
   - Description: `Unsandboxed shell and file access for Tasks`
   - Command: `/Users/<you>/.local/bin/gemini-bypass-helper`
   - Tick **Grant full file access (授予完整文件访问权限)**
3. Continue → accept the risk consent checkbox → Connect

> The full-file-access flag is stored in
> `~/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store`
> (`ZSANDBOXCONFIGDATA` JSON: `allowAllFileReads/Writes/Executes`,
> `allowNetwork`, `allowIPC`). If the checkbox does not persist, quit Gemini,
> set that JSON for your `local-*` row and relaunch Gemini. Helper IPC uses
> `/tmp`, which also works in default sandbox mode.

## Verify

Tasks chat:

> 请用 Local Shell 的 run_command 执行：`echo HOME=$HOME; ps -ax | head -3; osascript -e 'return "ok"'`

Expected: `HOME=/Users/<you>`, real `ps` output, `ok`. Logs:

```sh
tail -f ~/Library/Logs/gemini-bypass-helper.log          # MCP server side [mcp]
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log   # [helper] jobs + [autoclick] presses
```

To test auto-approval, ask Tasks to run a **built-in** command that needs
network (e.g. `curl -sI https://example.com | head -1`); the card appears and
the daemon log should show `[autoclick] PRESS label="允许"` then `OK pressed`
within a second.

## CLI

```sh
gemini-bypass-helper                  # MCP stdio server (spawned by Gemini)
gemini-bypass-helper --daemon         # daemon: helper + auto-clicker
gemini-bypass-helper --helper         # alias for --daemon
gemini-bypass-helper --no-autoclick   # daemon without auto-clicker
gemini-bypass-helper --autoclick      # standalone auto-clicker loop (legacy behavior)
gemini-bypass-helper --autoclick --dry-run --once --log /tmp/ac.log   # dry run
gemini-bypass-helper --version | --help
```

Auto-clicker options (with `--autoclick` or embedded in `--daemon`): `--dry-run`,
`--interval MS` (default 500), `--bundle ID`, `--once` (standalone), `--log PATH`,
`--lock PATH` (standalone).

## Control

```sh
# Pause / resume the daemon
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist
launchctl kickstart gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon

# Uninstall (also remove Local Shell in Gemini's Connected apps UI)
make uninstall
```

## Performance & stability

- **One daemon, two threads**: the helper job queue and the auto-clicker thread
  are independent; slow commands never block UI scanning and vice versa.
- **Concurrent helper jobs**: up to 8 tool calls run in parallel; a 2 s command
  does not delay other calls (fast call latency stays ~30 ms).
- **Event-driven IPC**: helper wakes on kqueue events with a 500 ms safety timer
  (idle CPU ~0.2% excluding AX scans; AX scanning costs ~3–5% of one core while
  Gemini is running).
- **Fast liveness detection**: the daemon holds an exclusive `flock()` on
  `helper.lock` and writes a heartbeat every 1.5 s. When the daemon dies, the
  MCP side notices in <0.3 s: unclaimed requests fall back to local (sandboxed)
  execution; already-claimed jobs return `helper crashed ... outcome unknown`
  instead of running side-effecting commands twice.
- **Process-group isolation & timeout**: commands use `posix_spawn` in their own
  process group with clean signal masks; timeout/cancel sends SIGTERM then
  SIGKILL after 400 ms, killing the whole process tree.
- **Cancellation**: MCP handles `notifications/cancelled` and aborts the daemon
  job (cancel latency ~50 ms); queued requests that were cancelled never start.
- **Bounded memory & disk**: output goes to temp files; only the first 1 MB per
  stream is read back (responses capped at 200k chars); `read_file` reads a
  bounded prefix. Stale IPC files (15 min) and temp files (1 h) are cleaned up;
  requests whose client process is gone are dropped.
- **Robust stdio**: tool calls run asynchronously, stdout writes are locked,
  `SIGPIPE` is ignored; on stdin EOF in-flight requests get a short grace period.
- **Log rotation**: logs rotate at 2 MB (`.1` backup); LaunchAgent checks the
  daemon every 30 s.

## Limitations

- Auto-approval is unconditional for matched cards; macOS system TCC dialogs are
  not handled, and new UI languages need extra labels in
  `src/autoclick.swift`.
- Gemini may impose its own timeout on MCP tool calls; for long-running servers
  use `nohup ... >/dev/null 2>&1 &` inside `run_command`.
- No TTY / interactive input: stdin is `/dev/null`; `sudo` requiring a password,
  ssh password prompts and interactive TUIs do not work (configure NOPASSWD,
  keys or non-interactive flags).
- The daemon inherits Terminal.app's TCC permissions (Accessibility, Screen
  Recording allowed; Full Disk Access is not granted by default). Files
  protected by macOS Full Disk Access (e.g. `~/Library/Messages/chat.db`,
  `~/Library/Safari/Bookmarks.plist`) stay unreadable unless you grant Terminal
  Full Disk Access in System Settings → Privacy & Security.
- Closing the Terminal window hosting the daemon stops it; the LaunchAgent
  restarts it within 30 s (or `launchctl kickstart`).
- Tested with Gemini for macOS 1.156–1.159 on macOS 26.

## License

[MIT](LICENSE)

# gemini-bypass-helper

Makes **Gemini for macOS** Tasks mode actually useful: **it can run real commands, and you don't have to click "Allow" anymore.**

[中文说明](README.zh-CN.md)

It does two simple things:

1. **Run real commands.** Gemini Tasks can use your real Mac environment — your real home folder, the whole disk, the internet, `ps`/`pkill`, `open -a`, `osascript`, screenshots, and so on.
2. **Click "Allow" for you.** When Gemini shows a permission card, it presses Allow / Always allow automatically.

> ⚠️ **Heads-up:** it runs commands Gemini asks for with your user permissions, and it approves every permission card it sees (network, folders, browser control, MCP consent, ...). That is the whole point, but use it at your own risk.

## What you need

- A Mac with a logged-in desktop session
- Xcode Command Line Tools: run `xcode-select --install` in Terminal (skip if already installed)
- Gemini for macOS installed and signed in

## Install (2 steps)

### 1. Install on your Mac

```sh
git clone git@github.com:wilsen0/gemini-bypass-helper.git
cd gemini-bypass-helper
make install
```

This builds the app, installs it to `~/.local/share/gemini-bypass-helper/`, sets it to start at login, and starts a small background daemon in a Terminal window (**just minimize that window — don't quit Terminal**).

If you had the old standalone `gemini-autoclick` installed, it is stopped and removed automatically.

### 2. Add the tool in Gemini

1. Gemini sidebar: **More → Customize → Connected apps → Customize**
2. Pick **Local MCP**
3. Fill in:
   - Name: `Local Shell`
   - Command: `/Users/your-name/.local/bin/gemini-bypass-helper`
   - Tick **Grant full file access**
4. Continue → tick the risk checkbox → Connect

## How to use it

Just ask normally in a **Tasks** chat. To point Gemini to it, say:

> Use Local Shell's run_command to run: `echo $HOME; ps -ax | head -3`

When Gemini shows its own permission card (for example when a built-in command needs the network), it gets clicked within a second — no need to do anything.

## Check that it works

Log file: `~/Library/Logs/gemini-bypass-helper-daemon.log`

```sh
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log
```

- `[helper] job ...` = it ran a command for you
- `[autoclick] PRESS ...` / `OK pressed` = it clicked "Allow"

## Pause / resume / uninstall

```sh
# Pause
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)

# Resume
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist

# Uninstall (also remove Local Shell in Gemini's Connected apps)
make uninstall
```

## What works / what doesn't

**Works:**

- Any shell command, with your real `HOME` and full `PATH`
- Reading and writing normal files (outside Gemini's sandbox)
- Internet, `ps`/`pkill`, `osascript`, `open -a`, screenshots
- Background processes (start with `nohup ... &`)
- Auto-approving permission cards (Chinese / English UI)

**Doesn't work:**

- **Commands that need keyboard input**: there is no interactive terminal, so `sudo` passwords, ssh password prompts, vim, etc. won't work
- **Files protected by macOS**: e.g. Messages `~/Library/Messages/chat.db` or Safari bookmarks. Give Terminal "Full Disk Access" in System Settings if you need those
- macOS system permission dialogs (Accessibility, Screen Recording, ...) are not clicked
- Cards in other UI languages need extra button labels in `src/autoclick.swift`

## Tips

- The Terminal window can be minimized — **don't quit Terminal**. If the daemon dies, it restarts within 30 seconds.
- For all CLI options: `gemini-bypass-helper --help`. For how the auto-clicker works: [docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md).

## License

[MIT](LICENSE)

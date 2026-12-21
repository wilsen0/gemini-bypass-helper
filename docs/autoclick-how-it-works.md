# Auto-approval: how it works

This is the permission auto-clicker that lives inside `gemini-bypass-helper`
(formerly the standalone `gemini-autoclick` project). It runs as a thread in
`gemini-bypass-helper-daemon`, so it shares the daemon's Terminal.app TCC
inheritance and single-instance lock.

## Problem

Gemini for macOS (bundle id `com.google.GeminiMacOS`) has a **Tasks** mode that
runs shell commands inside a `sandbox-exec` sandbox. Commands that declare
`RequiresNetworkAccess=true` (curl, pip install, git clone, ...), folder access,
computer-use and MCP consents require the user to click **Allow** on an inline
confirmation card every time. The permission state is stored server-side per
device (`UpdateToolPermission` RPC), so it cannot be turned off with a local
settings file, and the in-app "Always allow network access" toggle did not stick
in practice.

The embedded auto-clicker uses the macOS Accessibility API to watch Gemini's
window and press **Allow** whenever such a card appears.

## Architecture

```
LaunchAgent (every 30 s, RunAtLoad)
  └─ ensure-helper.sh
       ├─ daemon already running? -> exit
       └─ open -a Terminal start-helper.command
            └─ Terminal.app (has Accessibility TCC permission)
                 └─ gemini-bypass-helper-daemon --daemon
                      ├─ helper: unsandboxed shell jobs from the local MCP server
                      └─ autoclick thread: AX scan every 500 ms, presses Allow
```

### Why launch through Terminal.app?

macOS TCC attributes Accessibility permission to a process' *responsible
process*. A bare LaunchAgent running an ad-hoc-signed binary gets
`AXIsProcessTrusted() == false`, so AX calls fail. Terminal.app is already
granted Accessibility, so anything launched by Terminal inherits that trust.
`open -a Terminal <file>.command` goes through LaunchServices, which needs no
AppleEvents consent, so a LaunchAgent can restart the daemon unattended.

If you prefer a standalone binary with its own TCC grant, you can grant
Accessibility to the binary itself in System Settings and run it without
Terminal.

## UI scanning

The auto-clicker polls every `--interval` ms (default 500 ms):

1. Find running apps with the target bundle id.
2. Walk each window's AX tree, fetching attributes in batches via
   `AXUIElementCopyMultipleAttributeValues` (role, title, description,
   identifier, help, enabled, children).
3. Skip irrelevant subtrees (`AXOutline` sidebar, scrollbars, toolbars, menus,
   static text/link leaves, ...).
4. For the transcript container (an `AXGroup` whose last child is the
   `AXColumn #content` anchor), only scan the newest 3 rows, newest first,
   stopping at the first allow candidate. Every 10 s a wider scan (last 10 rows)
   runs as a safety net.
5. Collect `AXButton`s whose label matches `allowLabels` (Chinese & English) and
   are enabled.
6. **Card validation:** climb up to 6 ancestors; a candidate is accepted only if
   one ancestor container also contains a button whose label is in `denyLabels`
   (拒绝 / 不允许 / 取消 / 以后再说 / Deny / Cancel / Not now / ...). This prevents
   clicking look-alike buttons in normal chat content or settings.
7. Pick the highest-priority allow option (see `allowLabels` in
   `src/autoclick.swift`), log `PRESS ...`, and perform `AXPress`.
8. Cooldown: ignore identical card signatures for 5 s and back off after 4
   presses within 60 s.

Typical cost: ~20–30 ms per scan, ~50 AX nodes visited; ~3–5 % of one CPU core
while Gemini is running. The helper's own IPC and heartbeat run on separate
threads and are unaffected by a scan.

## Sample AX tree

See `docs/ax-tree-sample.txt` for a real (sanitized) permission card subtree.

## Limitations

- Unconditional approval: any card with an allow + deny pair gets approved,
  including network commands, app/browser computer-use consent, folder access
  and MCP consents.
- macOS system permission dialogs (Accessibility, Screen Recording, Full Disk
  Access) are not handled.
- UI labels are matched literally. Other UI languages need extra entries in
  `allowLabels` / `denyLabels` (`src/autoclick.swift`).
- Tested with Gemini for macOS 1.156–1.159 (zh_CN and English strings) on
  macOS 26.

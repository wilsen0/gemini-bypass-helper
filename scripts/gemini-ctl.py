#!/usr/bin/env python3
"""Manage Gemini for macOS local MCP, skills, feature flags and helper status.

This is a small, dependency-free companion tool for gemini-bypass-helper.
It only touches known local files/stores and backs up before mutating them.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import plistlib
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
APP_SUPPORT = HOME / "Library/Application Support/com.google.GeminiMacOS"
DATA_DIR = APP_SUPPORT / "Data"
PREF_DOMAIN = "com.google.GeminiMacOS"
PREF_PLIST = HOME / "Library/Preferences" / f"{PREF_DOMAIN}.plist"
GROUP_PLIST = HOME / "Library/Group Containers/group.com.google.gemini/Library/Preferences/group.com.google.gemini.plist"
MCP_STORE = DATA_DIR / "custom-local-mcp-servers.store"
MCP_CONFIG = HOME / ".gemini/config/mcp_config.json"
SKILLS_DIR = HOME / ".gemini/config/skills"
IPC_DIR = Path("/tmp/gemini-bypass-helper-ipc")
HEARTBEAT = IPC_DIR / "helper.hb"
LOCK_FILE = IPC_DIR / "helper.lock"
INSTALL_BIN = HOME / ".local/bin/gemini-bypass-helper"
DAEMON_BIN = HOME / ".local/bin/gemini-bypass-helper-daemon"
REPO_BUILD = Path(__file__).resolve().parent.parent / "build/gemini-bypass-helper"
KUBE_KEBAB = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")


def fail(msg: str, code: int = 1) -> "NoReturn":
    print(f"error: {msg}", file=sys.stderr)
    raise SystemExit(code)


def run(cmd: list[str], **kw):
    return subprocess.run(cmd, text=True, capture_output=True, **kw)


def detect_account() -> str:
    """Pick the user alias whose auth file was most recently touched."""
    best = None
    for auth in (DATA_DIR).glob("user*/auth"):
        alias = auth.parent.name
        try:
            mtime = auth.stat().st_mtime
        except OSError:
            continue
        if best is None or mtime > best[0]:
            best = (mtime, alias)
    if not best:
        fail(f"no Gemini account directory found under {DATA_DIR}")
    return best[1]


def account_dir(alias: str) -> Path:
    return DATA_DIR / alias


def load_prefs() -> dict:
    if not PREF_PLIST.exists():
        return {}
    try:
        return plistlib.loads(PREF_PLIST.read_bytes())
    except Exception as exc:
        fail(f"cannot read preferences plist: {exc}")


def decode_flag(value):
    if isinstance(value, bytes):
        try:
            return json.loads(value.decode("utf-8"))
        except Exception:
            return None
    return value


def flag_bool(value):
    v = decode_flag(value)
    if isinstance(v, bool):
        return v
    if isinstance(v, dict):
        if "_0" in v and isinstance(v["_0"], bool):
            return v["_0"]
        if "defaultValue" in v:
            return flag_bool(v["defaultValue"])
    return None


def encode_flag(value: bool) -> str:
    # Existing account-scoped flags are stored as binary plist Data containing
    # JSON like {"defaultValue":{"_0":true}}.
    return json.dumps({"defaultValue": {"_0": bool(value)}}, separators=(",", ":")).encode().hex()


def backup_everything(dest: Path | None = None) -> Path:
    stamp = time.strftime("%Y%m%d-%H%M%S")
    dest = dest or Path(f"/tmp/gemini-backup-{stamp}")
    dest.mkdir(parents=True, exist_ok=True)
    for src, name in [
        (PREF_PLIST, "com.google.GeminiMacOS.plist"),
        (GROUP_PLIST, "group.com.google.gemini.plist"),
        (MCP_CONFIG, "mcp_config.json"),
    ]:
        if src.exists():
            shutil.copy2(src, dest / name)
    if MCP_STORE.exists():
        # SQLite online backup is safer than copying live WAL files.
        src = sqlite3.connect(str(MCP_STORE))
        dst = sqlite3.connect(str(dest / "custom-local-mcp-servers.store"))
        try:
            src.backup(dst)
        finally:
            dst.close()
            src.close()
    if SKILLS_DIR.exists():
        shutil.copytree(SKILLS_DIR, dest / "skills", dirs_exist_ok=True)
    return dest


def cmd_status(_args) -> int:
    print("== gemini-ctl status ==")
    alias = detect_account()
    print(f"active account: {alias}")
    for label, binpath in [("installed", INSTALL_BIN), ("repo build", REPO_BUILD), ("daemon", DAEMON_BIN)]:
        if binpath.exists():
            r = run([str(binpath), "--version"])
            print(f"{label:10}: {binpath} ({r.stdout.strip() or r.stderr.strip() or '?'})")
        elif label != "repo build":
            print(f"{label:10}: (missing) {binpath}")
    r = run(["pgrep", "-x", "gemini-bypass-helper-daemon"])
    print(f"daemon pid: {r.stdout.strip() or '(not running)'}")
    if HEARTBEAT.exists():
        try:
            hb = json.loads(HEARTBEAT.read_text())
            age = time.time() - float(hb.get("time") or hb.get("updated_at") or hb.get("timestamp") or 0)
            print(f"heartbeat: pid={hb.get('pid')} version={hb.get('version')} age={age:.1f}s lock={'present' if LOCK_FILE.exists() else 'MISSING'}")
        except Exception as exc:
            print(f"heartbeat: unreadable ({exc})")
    else:
        print("heartbeat: missing")
    r = run(["pgrep", "-f", "^/Applications/Gemini.app/Contents/MacOS/Gemini$"])
    print(f"Gemini pid: {r.stdout.strip() or '(not running)'}")
    if MCP_CONFIG.exists():
        try:
            cfg = json.loads(MCP_CONFIG.read_text())
            print(f"mcp_config: valid, mode={oct(MCP_CONFIG.stat().st_mode & 0o777)}, servers={list((cfg.get('mcpServers') or {}).keys())}")
        except Exception as exc:
            print(f"mcp_config: INVALID ({exc})")
    if MCP_STORE.exists():
        try:
            con = sqlite3.connect(str(MCP_STORE))
            rows = con.execute("select ZNAME, ZID, ZISBUNDLED from ZPERSISTENTCUSTOMLOCALMCPSERVER order by ZISBUNDLED, ZNAME").fetchall()
            con.close()
            print("mcp store:")
            for name, zid, bundled in rows:
                print(f"  {'bundled' if bundled else 'custom ':7} {name} ({zid})")
        except Exception as exc:
            print(f"mcp store: error ({exc})")
    if SKILLS_DIR.exists():
        skills = sorted(p.parent.name for p in SKILLS_DIR.glob("*/SKILL.md"))
        print(f"skills dir: {SKILLS_DIR}")
        print(f"  local skills: {', '.join(skills) or '(none)'}")
    return 0


def cmd_backup(args) -> int:
    dest = backup_everything(Path(args.dir) if args.dir else None)
    print(dest)
    return 0


def cmd_flags_list(args) -> int:
    prefs = load_prefs()
    alias = args.account or detect_account()
    prefix = f"{alias}_"
    rows = []
    for key in sorted(prefs):
        if not key.startswith(prefix) or key == prefix:
            continue
        if not args.all and not ("enable" in key.lower() or "skill" in key.lower() or "mcp" in key.lower() or "tool" in key.lower()):
            continue
        v = flag_bool(prefs[key])
        raw = decode_flag(prefs[key])
        rows.append((key, v, raw))
    if not rows:
        print("(no matching flags)")
        return 0
    for key, v, raw in rows:
        short = key[len(prefix):]
        print(f"{short} = {v if v is not None else raw}")
    return 0


def cmd_flags_get(args) -> int:
    prefs = load_prefs()
    key = args.name
    if not key.startswith(tuple(f"{a}_" for a in [args.account] if a or [])) and not key.startswith("user"):
        # allow bare flag name using active account
        alias = args.account or detect_account()
        key = f"{alias}_{key}"
    if key not in prefs:
        print(f"{key} = (not set)")
        return 1
    raw = decode_flag(prefs[key])
    print(f"{key} = {flag_bool(prefs[key]) if flag_bool(prefs[key]) is not None else raw}")
    return 0


def cmd_flags_set(args) -> int:
    key = args.name
    alias = args.account or detect_account()
    if not key.startswith("user"):
        key = f"{alias}_{key}"
    if not key.startswith(f"{alias}_"):
        fail(f"key {key!r} does not belong to active account {alias}; pass full key or --account")
    if not key[len(alias)+1:].startswith("enable"):
        fail("only feature-flag keys starting with enable can be set by this tool")
    backup = backup_everything()
    val = encode_flag(args.value == "true")
    r = run(["defaults", "write", PREF_DOMAIN, key, "-data", val])
    if r.returncode != 0:
        fail(f"defaults write failed: {r.stderr.strip()}")
    print(f"{key} = {args.value} (backup: {backup})")
    print("Restart Gemini for this override to take effect; remote config may overwrite it later.")
    return 0


def cmd_flags_unset(args) -> int:
    key = args.name
    alias = args.account or detect_account()
    if not key.startswith("user"):
        key = f"{alias}_{key}"
    backup = backup_everything()
    r = run(["defaults", "delete", PREF_DOMAIN, key])
    if r.returncode != 0:
        fail(f"defaults delete failed: {r.stderr.strip()}")
    print(f"deleted {key} (backup: {backup})")
    return 0


def parse_skill(folder: Path) -> tuple[dict, str]:
    skill_md = folder / "SKILL.md"
    if not skill_md.exists():
        raise ValueError("SKILL.md is missing at the root of the skill folder")
    text = skill_md.read_text(encoding="utf-8")
    if not text.startswith("---"):
        raise ValueError("SKILL.md must start with frontmatter delimiter ---")
    lines = text.splitlines()
    end = None
    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            end = i
            break
    if end is None:
        raise ValueError("SKILL.md frontmatter has no closing --- delimiter")
    meta = {}
    key = None
    for line in lines[1:end]:
        if re.match(r"^[A-Za-z0-9_-]+:\s*", line):
            key, val = line.split(":", 1)
            meta[key.strip()] = val.strip().strip("\"'")
        elif key and line.strip():
            if meta.get(key) in ("|", ">", "|-", ">-"):
                meta[key] = ""
            meta[key] = (meta.get(key, "") + " " + line.strip()).strip()
    if not meta.get("name"):
        raise ValueError('SKILL.md frontmatter is missing required "name"')
    if not KUBE_KEBAB.match(meta["name"]):
        raise ValueError("skill name must be kebab-case")
    if folder.name != meta["name"]:
        raise ValueError(f"folder name {folder.name!r} does not match SKILL.md name {meta['name']!r}")
    if not meta.get("description"):
        raise ValueError('SKILL.md frontmatter is missing required "description"')
    body = "\n".join(lines[end + 1:]).strip()
    if not body:
        raise ValueError("SKILL.md has no instructions after frontmatter")
    return meta, body


def cmd_skills_list(_args) -> int:
    if not SKILLS_DIR.exists():
        print(f"skills dir does not exist: {SKILLS_DIR}")
        return 0
    found = False
    for folder in sorted(SKILLS_DIR.iterdir()):
        if not folder.is_dir():
            continue
        if not (folder / "SKILL.md").exists():
            continue
        found = True
        try:
            meta, body = parse_skill(folder)
            desc = meta.get("description", "").replace("\n", " ")
            print(f"{meta['name']}\t{folder}\t{desc[:120]}")
        except Exception as exc:
            print(f"{folder.name}\t{folder}\tINVALID: {exc}")
    if not found:
        print("(no local skills)")
    return 0


def cmd_skills_validate(args) -> int:
    folder = Path(args.path).expanduser()
    if folder.is_file() and folder.name == "SKILL.md":
        folder = folder.parent
    try:
        meta, body = parse_skill(folder)
    except Exception as exc:
        print(f"INVALID: {exc}")
        return 1
    print(f"OK: {meta['name']} ({len(body)} chars of instructions)")
    return 0


def cmd_skills_add(args) -> int:
    src = Path(args.path).expanduser()
    if not src.is_dir():
        fail(f"not a directory: {src}")
    try:
        meta, _ = parse_skill(src)
    except Exception as exc:
        fail(str(exc))
    dest = SKILLS_DIR / meta["name"]
    if dest.exists() and not args.force:
        fail(f"skill already exists: {dest} (use --force to replace)")
    backup = backup_everything()
    SKILLS_DIR.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        shutil.rmtree(dest)
    shutil.copytree(src, dest)
    print(f"installed {meta['name']} -> {dest} (backup: {backup})")
    print("Restart Gemini if the skill list does not refresh automatically.")
    return 0


def cmd_skills_remove(args) -> int:
    dest = SKILLS_DIR / args.name
    if not dest.is_dir():
        fail(f"skill not found: {dest}")
    backup = backup_everything()
    shutil.rmtree(dest)
    print(f"removed {args.name} (backup: {backup})")
    return 0


def parse_operations(raw) -> list[dict]:
    if raw is None:
        return []
    if isinstance(raw, bytes):
        raw = raw.decode("utf-8")
    try:
        v = json.loads(raw)
    except Exception:
        return []
    return v if isinstance(v, list) else []


def cmd_mcp_list(_args) -> int:
    if not MCP_STORE.exists():
        print(f"mcp store missing: {MCP_STORE}")
        return 1
    con = sqlite3.connect(str(MCP_STORE))
    rows = con.execute(
        "select ZNAME, ZID, ZCOMMAND, ZISBUNDLED, ZSANDBOXCONFIGDATA, ZSUPPORTEDOPERATIONSDATA "
        "from ZPERSISTENTCUSTOMLOCALMCPSERVER order by ZISBUNDLED, ZNAME"
    ).fetchall()
    con.close()
    for name, zid, command, bundled, sandbox, ops_raw in rows:
        ops = parse_operations(ops_raw)
        print(f"{'bundled' if bundled else 'custom '} {name} [{zid}] command={command} tools={len(ops)}")
        if ops:
            print("  tools:", ", ".join(op.get("name", "?") for op in ops))
        if not bundled and sandbox:
            if isinstance(sandbox, bytes):
                sandbox = sandbox.decode("utf-8", "replace")
            print("  sandbox:", sandbox)
    if MCP_CONFIG.exists():
        try:
            cfg = json.loads(MCP_CONFIG.read_text())
            servers = cfg.get("mcpServers") or {}
            print(f"mcp_config.json: {len(servers)} server(s)")
            for name, entry in servers.items():
                print(f"  config {name}: {entry.get('command') or entry.get('url') or entry}")
        except Exception as exc:
            print(f"mcp_config.json: INVALID ({exc})")
    return 0


def fetch_binary_tools(binary: Path) -> list[dict]:
    if not binary.exists():
        fail(f"binary not found: {binary}")
    payload = "\n".join([
        json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}),
        json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
    ]) + "\n"
    r = subprocess.run([str(binary)], input=payload, text=True, capture_output=True, timeout=30)
    tools = None
    for line in r.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if obj.get("id") == 2 and isinstance(obj.get("result"), dict):
            tools = obj["result"].get("tools")
    if not isinstance(tools, list):
        fail(f"could not read tools/list from {binary}: {r.stderr.strip() or r.stdout[:200]}")
    return tools


def cmd_mcp_sync(args) -> int:
    binary = Path(args.binary).expanduser() if args.binary else (
        INSTALL_BIN if INSTALL_BIN.exists() else REPO_BUILD
    )
    tools = fetch_binary_tools(binary)
    ops = []
    for tool in tools:
        schema = tool.get("inputSchema") or {}
        schema_bytes = json.dumps(schema, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        ops.append({
            "name": tool["name"],
            "description": tool.get("description", ""),
            "inputSchemaJSON": base64.b64encode(schema_bytes).decode("ascii"),
        })
    print(f"binary tools ({len(ops)}): {', '.join(op['name'] for op in ops)}")
    if args.dry_run:
        print("dry-run: not writing store")
        return 0
    if not MCP_STORE.exists():
        fail(f"mcp store missing: {MCP_STORE}")
    backup = backup_everything()
    con = sqlite3.connect(str(MCP_STORE))
    try:
        row = con.execute(
            "select Z_PK from ZPERSISTENTCUSTOMLOCALMCPSERVER "
            "where ZISBUNDLED=0 and (ZID=? or ZCOMMAND like ?)",
            ("local-296f29", "%gemini-bypass-helper%"),
        ).fetchone()
        if not row:
            fail("Local Shell row not found in custom-local-mcp-servers.store")
        blob = json.dumps(ops, ensure_ascii=False, separators=(",", ":"))
        con.execute("update ZPERSISTENTCUSTOMLOCALMCPSERVER set ZSUPPORTEDOPERATIONSDATA=? where Z_PK=?", (blob, row[0]))
        con.commit()
    finally:
        con.close()
    print(f"updated Local Shell operation cache in {MCP_STORE} (backup: {backup})")
    print("Restart Gemini to pick up the updated tool schemas.")
    return 0


def cmd_mcp_config_validate(_args) -> int:
    if not MCP_CONFIG.exists():
        print(f"missing: {MCP_CONFIG}")
        return 1
    mode = MCP_CONFIG.stat().st_mode & 0o777
    if mode & 0o077:
        print(f"WARNING: permissions are {oct(mode)}, expected 600")
    try:
        cfg = json.loads(MCP_CONFIG.read_text())
    except Exception as exc:
        print(f"INVALID JSON: {exc}")
        return 1
    if not isinstance(cfg, dict) or not isinstance(cfg.get("mcpServers"), dict):
        print("INVALID: expected top-level {\"mcpServers\": {...}}")
        return 1
    for name, entry in cfg["mcpServers"].items():
        if not isinstance(entry, dict):
            print(f"INVALID {name}: entry is not an object")
            return 1
        if entry.get("url"):
            url = str(entry["url"])
            if not (url.startswith("http://127.0.0.1") or url.startswith("http://localhost") or url.startswith("http://[::1]")):
                print(f"INVALID {name}: HTTP url must be loopback")
                return 1
        elif not entry.get("command"):
            print(f"INVALID {name}: missing command or url")
            return 1
        print(f"OK {name}: {entry.get('command') or entry.get('url')}")
    print(f"mcp_config.json valid ({len(cfg['mcpServers'])} server(s), mode={oct(mode)})")
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="gemini-ctl", description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status", help="show helper/daemon/MCP/skill status").set_defaults(func=cmd_status)

    bp = sub.add_parser("backup", help="back up Gemini prefs, MCP store/config and skills")
    bp.add_argument("dir", nargs="?")
    bp.set_defaults(func=cmd_backup)

    fp = sub.add_parser("flags", help="inspect/override Gemini feature flags")
    fsub = fp.add_subparsers(dest="fcmd", required=True)
    fl = fsub.add_parser("list")
    fl.add_argument("--account")
    fl.add_argument("--all", action="store_true")
    fl.set_defaults(func=cmd_flags_list)
    fg = fsub.add_parser("get")
    fg.add_argument("name")
    fg.add_argument("--account")
    fg.set_defaults(func=cmd_flags_get)
    fs = fsub.add_parser("set")
    fs.add_argument("name")
    fs.add_argument("value", choices=["true", "false"])
    fs.add_argument("--account")
    fs.set_defaults(func=cmd_flags_set)
    fu = fsub.add_parser("unset")
    fu.add_argument("name")
    fu.add_argument("--account")
    fu.set_defaults(func=cmd_flags_unset)

    sp = sub.add_parser("skills", help="manage local Gemini skills")
    ssub = sp.add_subparsers(dest="scmd", required=True)
    ssub.add_parser("list").set_defaults(func=cmd_skills_list)
    sv = ssub.add_parser("validate")
    sv.add_argument("path")
    sv.set_defaults(func=cmd_skills_validate)
    sa = ssub.add_parser("add")
    sa.add_argument("path")
    sa.add_argument("--force", action="store_true")
    sa.set_defaults(func=cmd_skills_add)
    sr = ssub.add_parser("remove")
    sr.add_argument("name")
    sr.set_defaults(func=cmd_skills_remove)

    mp = sub.add_parser("mcp", help="inspect/sync local MCP tools")
    msub = mp.add_subparsers(dest="mcmd", required=True)
    msub.add_parser("list").set_defaults(func=cmd_mcp_list)
    ms = msub.add_parser("sync")
    ms.add_argument("--binary")
    ms.add_argument("--dry-run", action="store_true")
    ms.set_defaults(func=cmd_mcp_sync)
    mcv = msub.add_parser("config-validate")
    mcv.set_defaults(func=cmd_mcp_config_validate)

    args = p.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())

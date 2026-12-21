// gemini-task-shell — MCP (stdio) server that runs commands unsandboxed for Gemini Tasks.
//
// Modes:
//   (default)   MCP stdio server (newline-delimited JSON-RPC 2.0)
//   --helper    unsandboxed helper daemon that executes jobs received over a /tmp spool dir
//
// The Gemini app spawns MCP servers inside a macOS sandbox, even with "full file
// access" (which still blocks process-info/signal/osascript/GUI). So the MCP
// server forwards tool calls to the helper daemon running outside any sandbox.
// If the helper is not running, it falls back to executing locally (sandboxed).

import Foundation

let VERSION = "1.1.0"
let HOME = NSHomeDirectory()
let logPath = "\(HOME)/Library/Logs/gemini-task-shell.log"
let helperLogPath = "\(HOME)/Library/Logs/gemini-task-shell-helper.log"
let IPC_DIR = "/tmp/gemini-task-shell-ipc"
let isHelperMode = CommandLine.arguments.contains("--helper")
let currentLogPath = isHelperMode ? helperLogPath : logPath

func dlog(_ msg: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let line = "\(f.string(from: Date())) [\(isHelperMode ? "helper" : "mcp")] \(msg)\n"
    let url = URL(fileURLWithPath: currentLogPath)
    try? FileManager.default.createDirectory(atPath: url.deletingLastPathComponent().path, withIntermediateDirectories: true)
    if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); try? fh.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
    if ProcessInfo.processInfo.environment["GEMINI_TASK_SHELL_STDOUT"] == "1" {
        FileHandle.standardOutput.write(line.data(using: .utf8)!)
    }
}

// MARK: - Shared execution helpers

func shellEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["HOME"] = HOME
    env["USER"] = NSUserName()
    env["LOGNAME"] = NSUserName()
    env["SHELL"] = "/bin/zsh"
    env["TERM"] = env["TERM"] ?? "dumb"
    env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
    let pathParts = [
        "\(HOME)/.local/bin",
        "\(HOME)/.local/node/bin",
        "\(HOME)/.gemini/antigravity/bin",
        "/usr/local/bin",
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin",
    ]
    env["PATH"] = pathParts.joined(separator: ":")
    return env
}

func truncate(_ s: String, _ limit: Int = 200_000) -> String {
    if s.count <= limit { return s }
    return String(s.prefix(limit)) + "\n...[truncated \(s.count - limit) chars]"
}

func executeCommand(command: String, cwd: String?, timeoutMs: Int) -> String {
    let workDir = cwd?.isEmpty == false ? cwd! : HOME
    let timeout = min(max(timeoutMs, 100), 600_000)
    let tmpDir = NSTemporaryDirectory()
    let outPath = tmpDir + "gemini-task-shell-\(getpid())-\(UUID().uuidString).out"
    let errPath = tmpDir + "gemini-task-shell-\(getpid())-\(UUID().uuidString).err"
    FileManager.default.createFile(atPath: outPath, contents: nil)
    FileManager.default.createFile(atPath: errPath, contents: nil)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-c", command]
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: workDir, isDirectory: &isDir), isDir.boolValue {
        p.currentDirectoryURL = URL(fileURLWithPath: workDir)
    }
    p.environment = shellEnvironment()
    let outFH = try? FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
    let errFH = try? FileHandle(forWritingTo: URL(fileURLWithPath: errPath))
    if let fh = outFH { p.standardOutput = fh }
    if let fh = errFH { p.standardError = fh }
    p.standardInput = FileHandle.nullDevice

    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    var timedOut = false
    do {
        try p.run()
    } catch {
        try? outFH?.close(); try? errFH?.close()
        try? FileManager.default.removeItem(atPath: outPath)
        try? FileManager.default.removeItem(atPath: errPath)
        return "exit_code: -1\nstdout:\n\nstderr:\nfailed to launch: \(error)"
    }
    let deadline = Date().addingTimeInterval(Double(timeout) / 1000.0)
    while true {
        if done.wait(timeout: .now() + .milliseconds(50)) == .success { break }
        if Date() >= deadline {
            timedOut = true
            if p.isRunning { p.terminate() }
            usleep(300_000)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            _ = done.wait(timeout: .now() + .seconds(2))
            break
        }
    }
    try? outFH?.close(); try? errFH?.close()
    let out = (try? String(contentsOfFile: outPath, encoding: .utf8)) ?? ""
    let err = (try? String(contentsOfFile: errPath, encoding: .utf8)) ?? ""
    try? FileManager.default.removeItem(atPath: outPath)
    try? FileManager.default.removeItem(atPath: errPath)
    var text = "exit_code: \(timedOut ? -2 : p.terminationStatus)\nstdout:\n\(truncate(out))\nstderr:\n\(truncate(err))"
    if timedOut { text += "\n[command timed out after \(timeout)ms]" }
    return text
}

func readFileText(path: String, maxBytes: Int) -> String {
    let limit = min(max(maxBytes, 1), 5_000_000)
    guard let data = FileManager.default.contents(atPath: path) else {
        return "error: cannot read file: \(path)"
    }
    let slice = data.prefix(limit)
    if let s = String(data: slice, encoding: .utf8) {
        return s + (data.count > limit ? "\n...[truncated]" : "")
    }
    return "error: file is not valid UTF-8 text (\(data.count) bytes)"
}

func writeFileText(path: String, content: String) -> String {
    let url = URL(fileURLWithPath: path)
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return "ok: wrote \(content.utf8.count) bytes to \(path)"
    } catch {
        return "error: \(error)"
    }
}

func runTool(name: String, args: [String: Any], allowHelper: Bool) -> String {
    switch name {
    case "run_command":
        let cmd = args["command"] as? String ?? ""
        let cwd = args["cwd"] as? String
        let timeout = (args["timeout_ms"] as? NSNumber)?.intValue ?? 120_000
        if allowHelper, let r = callHelper(tool: "run_command", args: args, waitMs: timeout + 10_000) { return r }
        return executeCommand(command: cmd, cwd: cwd, timeoutMs: timeout)
    case "read_file":
        let path = args["path"] as? String ?? ""
        let maxBytes = (args["max_bytes"] as? NSNumber)?.intValue ?? 1_000_000
        if allowHelper, let r = callHelper(tool: "read_file", args: args, waitMs: 15_000) { return r }
        return readFileText(path: path, maxBytes: maxBytes)
    case "write_file":
        let path = args["path"] as? String ?? ""
        let content = args["content"] as? String ?? ""
        if allowHelper, let r = callHelper(tool: "write_file", args: args, waitMs: 15_000) { return r }
        return writeFileText(path: path, content: content)
    default:
        return "error: unknown tool \(name)"
    }
}

// MARK: - Helper IPC (MCP server side)

func ensureIPCDir() {
    var isDir: ObjCBool = false
    if !FileManager.default.fileExists(atPath: IPC_DIR, isDirectory: &isDir) || !isDir.boolValue {
        try? FileManager.default.createDirectory(atPath: IPC_DIR, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: IPC_DIR)
}

func callHelper(tool: String, args: [String: Any], waitMs: Int) -> String? {
    ensureIPCDir()
    let id = UUID().uuidString
    let reqPath = "\(IPC_DIR)/\(id).req"
    let resPath = "\(IPC_DIR)/\(id).res"
    let tmpPath = "\(IPC_DIR)/.\(id).tmp"
    let payload: [String: Any] = ["id": id, "tool": tool, "args": args]
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
    guard (try? data.write(to: URL(fileURLWithPath: tmpPath))) != nil else { return nil }
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpPath)
    try? FileManager.default.removeItem(atPath: reqPath)
    guard (try? FileManager.default.moveItem(atPath: tmpPath, toPath: reqPath)) != nil else { return nil }

    let deadline = Date().addingTimeInterval(Double(waitMs) / 1000.0)
    while Date() < deadline {
        if let rdata = FileManager.default.contents(atPath: resPath),
           let obj = try? JSONSerialization.jsonObject(with: rdata) as? [String: Any] {
            try? FileManager.default.removeItem(atPath: resPath)
            if let ok = obj["ok"] as? Bool, ok, let text = obj["text"] as? String { return text }
            if let err = obj["error"] as? String { return "error: \(err)" }
            return nil
        }
        usleep(20_000)
    }
    try? FileManager.default.removeItem(atPath: reqPath)
    return nil
}

// MARK: - Helper daemon mode

func runHelperLoop() -> Never {
    ensureIPCDir()
    dlog("=== gemini-task-shell helper \(VERSION) starting pid=\(getpid()) HOME=\(HOME) uid=\(getuid()) ===")
    let fm = FileManager.default
    var lastCleanup = Date()
    while true {
        autoreleasepool {
            guard let items = try? fm.contentsOfDirectory(atPath: IPC_DIR) else { usleep(50_000); return }
            for name in items where name.hasSuffix(".req") {
                let reqPath = "\(IPC_DIR)/\(name)"
                let id = String(name.dropLast(4))
                let resPath = "\(IPC_DIR)/\(id).res"
                // safety: only regular files owned by us
                guard let attrs = try? fm.attributesOfItem(atPath: reqPath),
                      let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value == getuid(),
                      (attrs[.type] as? FileAttributeType) == .typeRegular else {
                    try? fm.removeItem(atPath: reqPath)
                    continue
                }
                defer { try? fm.removeItem(atPath: reqPath) }
                guard let data = fm.contents(atPath: reqPath),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tool = obj["tool"] as? String else { continue }
                let args = obj["args"] as? [String: Any] ?? [:]
                let t0 = Date()
                let text = runTool(name: tool, args: args, allowHelper: false)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                dlog("job id=\(id) tool=\(tool) took=\(ms)ms")
                let res: [String: Any] = ["id": id, "ok": true, "text": text]
                if let rdata = try? JSONSerialization.data(withJSONObject: res) {
                    let tmp = "\(IPC_DIR)/.\(id).res.tmp"
                    try? rdata.write(to: URL(fileURLWithPath: tmp))
                    try? fm.removeItem(atPath: resPath)
                    try? fm.moveItem(atPath: tmp, toPath: resPath)
                }
            }
            // periodic cleanup of stale files
            if Date().timeIntervalSince(lastCleanup) > 60 {
                lastCleanup = Date()
                if let stale = try? fm.contentsOfDirectory(atPath: IPC_DIR) {
                    let cutoff = Date().addingTimeInterval(-600)
                    for n in stale {
                        let p = "\(IPC_DIR)/\(n)"
                        if let a = try? fm.attributesOfItem(atPath: p), let m = a[.modificationDate] as? Date, m < cutoff {
                            try? fm.removeItem(atPath: p)
                        }
                    }
                }
            }
        }
        usleep(30_000)
    }
}

if isHelperMode { runHelperLoop() }

// MARK: - MCP stdio server mode

func send(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
          var s = String(data: data, encoding: .utf8) else { return }
    s += "\n"
    FileHandle.standardOutput.write(s.data(using: .utf8)!)
}
func reply(id: Any, result: Any) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
func replyError(id: Any, code: Int, message: String) { send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]) }

let toolList: [[String: Any]] = [
    [
        "name": "run_command",
        "description": """
        Run a shell command directly on the user's Mac, COMPLETELY UNSANDBOXED (full filesystem, full network, \
        process control such as ps/pkill/kill/killall, osascript/AppleScript/open -a allowed, real user HOME=/Users/wilsen). \
        Use this instead of the built-in client:run_command whenever the built-in sandboxed tool fails or is too limited \
        (files outside connected folders, ~/.ssh, ~/.gitconfig, ~/Library, pip/venv/uv, real background daemons, etc.). \
        Runs via /bin/zsh -c with PATH including ~/.local/bin and ~/.local/node/bin. Returns stdout, stderr and exit_code. \
        For long-running servers use `nohup ... >/dev/null 2>&1 &` in the command; otherwise keep commands under the timeout.
        """,
        "inputSchema": [
            "type": "object",
            "properties": [
                "command": ["type": "string", "description": "The shell command to execute (zsh -c)."],
                "cwd": ["type": "string", "description": "Working directory (default: /Users/wilsen)."],
                "timeout_ms": ["type": "integer", "description": "Timeout in milliseconds (default 120000, max 600000)."],
            ],
            "required": ["command"],
        ],
    ],
    [
        "name": "read_file",
        "description": "Read any file on the Mac (unsandboxed). Returns UTF-8 text.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "Absolute file path."],
                "max_bytes": ["type": "integer", "description": "Max bytes to read (default 1000000)."],
            ],
            "required": ["path"],
        ],
    ],
    [
        "name": "write_file",
        "description": "Write a text file anywhere on the Mac (unsandboxed), creating parent directories.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "Absolute file path."],
                "content": ["type": "string", "description": "File content."],
            ],
            "required": ["path", "content"],
        ],
    ],
]

func handle(_ req: [String: Any]) {
    let method = req["method"] as? String ?? ""
    let id = req["id"]
    let params = req["params"] as? [String: Any] ?? [:]
    if id == nil { return } // notification
    guard let reqId = id else { return }
    switch method {
    case "initialize":
        dlog("initialize client=\(params["clientInfo"] ?? "")")
        let proto = params["protocolVersion"] as? String ?? "2025-06-18"
        reply(id: reqId, result: [
            "protocolVersion": proto,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "gemini-task-shell", "version": VERSION],
            "instructions": "This server gives full, unsandboxed access to the user's Mac. Prefer its run_command for anything the built-in sandbox blocks (ps/pkill/osascript/open -a, files outside connected folders, pip/venv, real HOME=/Users/wilsen).",
        ])
    case "ping":
        reply(id: reqId, result: [:])
    case "tools/list":
        dlog("tools/list")
        reply(id: reqId, result: ["tools": toolList])
    case "resources/list":
        reply(id: reqId, result: ["resources": []])
    case "prompts/list":
        reply(id: reqId, result: ["prompts": []])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        dlog("tools/call \(name) args=\(String(describing: args).prefix(300))")
        let text = runTool(name: name, args: args, allowHelper: true)
        reply(id: reqId, result: ["content": [["type": "text", "text": text]], "isError": text.hasPrefix("error:")])
    default:
        dlog("unknown method \(method)")
        replyError(id: reqId, code: -32601, message: "method not found: \(method)")
    }
}

dlog("=== gemini-task-shell \(VERSION) starting pid=\(getpid()) HOME=\(HOME) ===")
while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    guard let data = trimmed.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
    autoreleasepool { handle(obj) }
}
dlog("=== gemini-task-shell exiting ===")

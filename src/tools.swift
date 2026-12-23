// Claude Code compatible local tools: Bash, command_status, stop_command,
// Read, Write, Edit. Descriptions and schemas are copied verbatim from
// gemini-bridge's claude_tool_docs.py; behavior mirrors its claude_tools.py
// and command_runtime.py without the project-registry/permission layer.

import Foundation
import Darwin
import CryptoKit

struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct ToolResult {
    var text: String
    var blocks: [[String: Any]]?
    var structured: [String: Any]?
    var isError: Bool

    init(text: String, blocks: [[String: Any]]? = nil,
         structured: [String: Any]? = nil, isError: Bool = false) {
        self.text = text
        self.blocks = blocks
        self.structured = structured
        self.isError = isError
    }

    static func ok(_ text: String) -> ToolResult { ToolResult(text: text) }
    static func error(_ message: String) -> ToolResult {
        ToolResult(text: message, isError: true)
    }

    static func json(_ obj: [String: Any], blocks: [[String: Any]]? = nil) -> ToolResult {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
        let text = String(decoding: data, as: UTF8.self)
        return ToolResult(text: text, blocks: blocks, structured: obj, isError: false)
    }

    func ipcDictionary() -> [String: Any] {
        var d: [String: Any] = ["text": text, "isError": isError]
        if let b = blocks { d["blocks"] = b }
        if let s = structured { d["structured"] = s }
        return d
    }

    static func fromIPC(_ obj: [String: Any]) -> ToolResult? {
        let ok = (obj["ok"] as? Bool) ?? false
        if ok {
            let text = obj["text"] as? String ?? ""
            let blocks = obj["blocks"] as? [[String: Any]]
            let structured = obj["structured"] as? [String: Any]
            let isError = (obj["isError"] as? Bool) ?? (obj["isError"] as? NSNumber)?.boolValue ?? false
            return ToolResult(text: text, blocks: blocks, structured: structured, isError: isError)
        }
        if let err = obj["error"] as? String {
            return ToolResult(text: err, isError: true)
        }
        return ToolResult(text: "malformed helper response", isError: true)
    }
}

func argString(_ args: [String: Any], _ key: String, default def: String = "") -> String {
    if let s = args[key] as? String { return s }
    return def
}
func argBool(_ args: [String: Any], _ key: String, default def: Bool = false) -> Bool {
    if let b = args[key] as? Bool { return b }
    if let n = args[key] as? NSNumber { return n.boolValue }
    return def
}
func argInt(_ args: [String: Any], _ key: String, default def: Int? = nil) -> Int? {
    if let n = args[key] as? NSNumber { return n.intValue }
    if let s = args[key] as? String, let n = Int(s) { return n }
    return def
}
func argDouble(_ args: [String: Any], _ key: String, default def: Double? = nil) -> Double? {
    if let n = args[key] as? NSNumber { return n.doubleValue }
    if let s = args[key] as? String, let n = Double(s) { return n }
    return def
}

// MARK: - Shared file tools helpers

let TOOL_MAX_FILE = 8 * 1024 * 1024
let TOOL_MAX_READ_BYTES = 8 * 1024 * 1024
let TOOL_LARGE_READ_BYTES = 64 * 1024 * 1024
let TOOL_DEFAULT_READ_LINES = 2000
let TOOL_MAX_READ_OUTPUT = 256_000
let TOOL_FILE_STATE_SUFFIX = " (file state is current in your context — no need to Read it back)"
let TOOL_STALE_MESSAGE = "File has been modified since read, either by the user or by a linter. Read it again before attempting to write it."
let TOOL_NOT_READ_MESSAGE = "File has not been read yet. Read it first before writing to it."
let TOOL_INVALID_NOTEBOOK = "Notebook file is not a valid Jupyter notebook (top-level \"cells\" must be an array of cell objects, each with a string or string-array \"source\")."

final class ToolFileState {
    static let shared = ToolFileState()
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var order: [String] = []
    private let maxEntries = 4096

    func remember(path: String, sha: String) {
        lock.lock(); defer { lock.unlock() }
        if values[path] == nil { order.append(path) }
        values[path] = sha
        while order.count > maxEntries {
            let old = order.removeFirst()
            values.removeValue(forKey: old)
        }
    }

    func savedSHA(path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[path]
    }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func sha256File(path: String) throws -> String {
    guard let fh = FileHandle(forReadingAtPath: path) else {
        throw ToolError("File does not exist: \(path)")
    }
    defer { try? fh.close() }
    var hasher = SHA256()
    while true {
        let chunk = (try? fh.read(upToCount: 1024 * 1024)) ?? nil
        guard let c = chunk, !c.isEmpty else { break }
        hasher.update(data: c)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func resolveToolPath(_ value: String) throws -> String {
    if value.isEmpty { throw ToolError("File does not exist: ") }
    let expanded = (value as NSString).expandingTildeInPath
    let url: URL
    if expanded.hasPrefix("/") {
        url = URL(fileURLWithPath: expanded)
    } else {
        url = URL(fileURLWithPath: HOME).appendingPathComponent(expanded)
    }
    let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
    let parts = resolved.split(separator: "/").map(String.init)
    if parts.contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }) {
        throw ToolError("Git metadata is not a project document.")
    }
    return resolved
}

func readBytesLimited(path: String, maxBytes: Int, limitMessage: String) throws -> Data {
    var st = stat()
    if stat(path, &st) != 0 {
        if errno == ENOENT { throw ToolError("File does not exist: \(path)") }
        throw ToolError(String(cString: strerror(errno)))
    }
    if (st.st_mode & S_IFMT) != S_IFREG {
        throw ToolError("Only regular files may be read.")
    }
    if st.st_size > maxBytes {
        throw ToolError(limitMessage)
    }
    guard let fh = FileHandle(forReadingAtPath: path) else {
        throw ToolError("File does not exist: \(path)")
    }
    defer { try? fh.close() }
    let data = (try? fh.read(upToCount: maxBytes + 1)) ?? Data()
    if data.count > maxBytes { throw ToolError(limitMessage) }
    return data
}

func readTextLimited(path: String, allowLarge: Bool) throws -> Data {
    let maxBytes = allowLarge ? TOOL_LARGE_READ_BYTES : TOOL_MAX_READ_BYTES
    let mb = maxBytes / (1024 * 1024)
    let base = "File exceeds the \(mb) MiB read limit."
    let msg = allowLarge ? base : "\(base) Set allow_large=true to read up to 64 MiB."
    let data = try readBytesLimited(path: path, maxBytes: maxBytes, limitMessage: msg)
    if data.contains(0) {
        throw ToolError("File has NUL bytes: binary data, UTF-16/UTF-32 without a byte-order mark, or text with embedded NULs.")
    }
    return data
}

func decodeToolText(_ data: Data) throws -> String {
    guard let s = String(data: data, encoding: .utf8) else {
        throw ToolError("File is not valid UTF-8: it uses a legacy encoding such as Windows-1252, Shift-JIS or GBK, or it is binary.")
    }
    return s
}

func readTextFileLimited(_ path: String) throws -> (sha: String, text: String) {
    let data = try readTextLimited(path: path, allowLarge: false)
    let text = try decodeToolText(data)
    return (sha256Hex(data), text)
}

func requireReadState(_ path: String) throws -> String {
    guard let saved = ToolFileState.shared.savedSHA(path: path) else {
        throw ToolError(TOOL_NOT_READ_MESSAGE)
    }
    return saved
}

func writeBytesAtomic(path: String, data: Data, createParents: Bool, createOnly: Bool,
                      expectedSHA: String?) throws {
    let parent = (path as NSString).deletingLastPathComponent
    let fm = FileManager.default
    if createParents {
        try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
    }
    var exists = false
    var mode: mode_t = 0o600
    var st = stat()
    if stat(path, &st) == 0 {
        exists = true
        if createOnly {
            throw ToolError("Set overwrite=true to replace this file.")
        }
        if (st.st_mode & S_IFMT) != S_IFREG {
            throw ToolError("Only regular files may be replaced.")
        }
        mode = st.st_mode & 0o777
    } else if errno != ENOENT {
        throw ToolError(String(cString: strerror(errno)))
    }
    let temp = parent + "/.claude-edit-\(UUID().uuidString)"
    var fd = open(temp, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    if fd < 0 { throw ToolError(String(cString: strerror(errno))) }
    var keepTemp = true
    defer {
        if fd >= 0 { close(fd) }
        if keepTemp { unlink(temp) }
    }
    var offset = 0
    let bytes = [UInt8](data)
    while offset < bytes.count {
        let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if n <= 0 { throw ToolError(String(cString: strerror(errno))) }
        offset += n
    }
    _ = fchmod(fd, mode)
    close(fd)
    fd = -1
    if let expected = expectedSHA {
        let current = try sha256File(path: path)
        if current != expected {
            throw ToolError("File changed while staging this edit; nothing was written.")
        }
    }
    if createOnly {
        if exists { throw ToolError("Set overwrite=true to replace this file.") }
        if renamex_np(temp, path, UInt32(RENAME_EXCL)) != 0 {
            throw ToolError(String(cString: strerror(errno)))
        }
    } else {
        if rename(temp, path) != 0 {
            throw ToolError(String(cString: strerror(errno)))
        }
    }
    keepTemp = false
}

// MARK: - Read

func toolPathExistsInfo(_ path: String) throws -> stat {
    var st = stat()
    if stat(path, &st) != 0 {
        if errno == ENOENT { throw ToolError("File does not exist: \(path)") }
        throw ToolError(String(cString: strerror(errno)))
    }
    return st
}

func imageToolFormat(_ data: Data) throws -> String {
    let b = [UInt8](data)
    if b.count >= 33 && Array(b[0..<16]) == [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52] {
        return "png"
    }
    if b.count >= 4 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff && b[3...].contains(where: { $0 == 0xff }) {
        // Validate presence of JPEG EOI marker 0xFF 0xD9 after byte 3.
        var i = 3
        while i + 1 < b.count {
            if b[i] == 0xff && b[i + 1] == 0xd9 { return "jpeg" }
            i += 1
        }
    }
    if b.count >= 20 && Array(b[0..<4]) == [0x52, 0x49, 0x46, 0x46] {
        let riffSize = Int(b[4]) | (Int(b[5]) << 8) | (Int(b[6]) << 16) | (Int(b[7]) << 24)
        let kind = Array(b[8..<12])
        let chunk = Array(b[12..<16])
        if riffSize == b.count - 8 && kind == [0x57, 0x45, 0x42, 0x50]
            && (chunk == [0x56, 0x50, 0x38, 0x20] || chunk == [0x56, 0x50, 0x38, 0x4c] || chunk == [0x56, 0x50, 0x38, 0x58]) {
            return "webp"
        }
    }
    if b.count >= 14 && (Array(b[0..<6]) == Array("GIF87a".utf8) || Array(b[0..<6]) == Array("GIF89a".utf8)) && b.last == 0x3b {
        return "gif"
    }
    throw ToolError("Expected a PNG, JPEG, WebP or GIF image.")
}

func readImageResult(path: String) throws -> ToolResult {
    var st = stat()
    if stat(path, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG {
        throw ToolError("Only regular images may be read.")
    }
    let maxBytes = 5 * 1024 * 1024
    if st.st_size > maxBytes { throw ToolError("Image exceeds the byte limit.") }
    guard let fh = FileHandle(forReadingAtPath: path) else {
        throw ToolError("Only regular images may be read.")
    }
    defer { try? fh.close() }
    let data = (try? fh.read(upToCount: maxBytes + 1)) ?? Data()
    if data.count > maxBytes { throw ToolError("Image exceeds the byte limit.") }
    let fmt = try imageToolFormat(data)
    let meta: [String: Any] = [
        "path": path, "format": fmt, "mime_type": "image/\(fmt)", "bytes": data.count,
    ]
    let metaData = try JSONSerialization.data(withJSONObject: meta, options: [])
    let metaText = String(decoding: metaData, as: UTF8.self)
    let blocks: [[String: Any]] = [
        ["type": "text", "text": metaText],
        ["type": "image", "data": data.base64EncodedString(), "mimeType": "image/\(fmt)"],
    ]
    ToolFileState.shared.remember(path: path, sha: try sha256File(path: path))
    return ToolResult(text: metaText, blocks: blocks, isError: false)
}

func findExecutable(_ name: String) -> String? {
    if name.contains("/") {
        return FileManager.default.isExecutableFile(atPath: name) ? name : nil
    }
    let path = shellEnvironment()["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    for dir in path.split(separator: ":") {
        let p = String(dir) + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

func runCapturedProcess(executable: String, args: [String], timeout: Double) throws -> (code: Int, out: Data, err: Data) {
    let token = UUID().uuidString
    let outPath = NSTemporaryDirectory() + "gb-capture-\(token).out"
    let errPath = NSTemporaryDirectory() + "gb-capture-\(token).err"
    defer {
        try? FileManager.default.removeItem(atPath: outPath)
        try? FileManager.default.removeItem(atPath: errPath)
    }
    let (pid, err) = spawnProcess(executable: executable, arguments: args,
                                  environment: shellEnvironment(), cwd: HOME,
                                  outPath: outPath, errPath: errPath)
    if let e = err { throw ToolError("failed to run \(executable): \(e)") }
    let deadline = Date().addingTimeInterval(timeout)
    var status: Int32 = 0
    var reaped = false
    var timedOut = false
    while true {
        let r = waitpid(pid, &status, WNOHANG)
        if r == pid { reaped = true; break }
        if r < 0 {
            if errno == EINTR { continue }
            reaped = true; break
        }
        if Date() >= deadline { timedOut = true; break }
        usleep(20_000)
    }
    if !reaped {
        kill(-pid, SIGTERM)
        let grace = Date().addingTimeInterval(0.5)
        while Date() < grace {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid || r < 0 { reaped = true; break }
            usleep(20_000)
        }
        if !reaped {
            kill(-pid, SIGKILL)
            while true {
                let r = waitpid(pid, &status, WNOHANG)
                if r == pid || r < 0 { break }
                usleep(20_000)
            }
        }
    }
    let sig = status & 0x7f
    let code = sig == 0 ? Int((status >> 8) & 0xff) : -Int(sig)
    if timedOut {
        throw ToolError("command timed out")
    }
    let out = (try? Data(contentsOf: URL(fileURLWithPath: outPath))) ?? Data()
    let errData = (try? Data(contentsOf: URL(fileURLWithPath: errPath))) ?? Data()
    return (code, out, errData)
}

func parsePDFPages(_ pages: String, total: Int?) throws -> (Int, Int) {
    let pattern = "^\\s*(\\d{1,9})(?:\\s*(-)\\s*(\\d{1,9})?)?\\s*$"
    let re = try NSRegularExpression(pattern: pattern)
    let ns = pages as NSString
    guard let m = re.firstMatch(in: pages, range: NSRange(location: 0, length: ns.length)) else {
        throw ToolError("pages must be a page or range like \"3\", \"1-5\", or \"3-\".")
    }
    func group(_ i: Int) -> String {
        let r = m.range(at: i)
        return r.location == NSNotFound ? "" : ns.substring(with: r)
    }
    guard let start = Int(group(1)), start >= 1 else {
        throw ToolError("pages must use positive page numbers.")
    }
    var end = start
    if !group(2).isEmpty {
        if let e = Int(group(3)) { end = e } else { end = total ?? start }
    }
    if end < start { throw ToolError("pages range must be in ascending order.") }
    if let t = total {
        if start > t { throw ToolError("Page \(start) is out of range; the PDF has \(t) pages.") }
        end = min(end, t)
    }
    if end - start + 1 > 20 {
        throw ToolError("At most 20 PDF pages may be read per request.")
    }
    return (start, end)
}

func pdfPageCount(path: String) throws -> Int? {
    guard let pdfinfo = findExecutable("pdfinfo") else { return nil }
    let res: (code: Int, out: Data, err: Data)
    do {
        res = try runCapturedProcess(executable: pdfinfo, args: [path], timeout: 15)
    } catch {
        throw ToolError("pdfinfo failed")
    }
    if res.code != 0 {
        let msg = String(decoding: res.err, as: UTF8.self)
        throw ToolError("pdfinfo failed: \(String(msg.prefix(500)))")
    }
    let s = String(decoding: res.out, as: UTF8.self)
    let re = try NSRegularExpression(pattern: "(?m)^Pages:\\s+(\\d+)")
    let ns = s as NSString
    if let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
       m.range(at: 1).location != NSNotFound, let n = Int(ns.substring(with: m.range(at: 1))) {
        return n
    }
    return nil
}

func readPDFResult(path: String, pages: String?) throws -> ToolResult {
    guard let pdftotext = findExecutable("pdftotext") else {
        throw ToolError("pdftotext is not installed; cannot read PDF files.")
    }
    let total = try pdfPageCount(path: path)
    var start: Int? = nil
    var end: Int? = nil
    if let p = pages, !p.isEmpty {
        let (s, e) = try parsePDFPages(p, total: total)
        start = s; end = e
    } else if let t = total, t > 10 {
        throw ToolError("PDF has \(t) pages, which exceeds the 10-page limit for reading without pages. Pass pages (e.g., pages: \"1-5\"; maximum 20 pages per request).")
    }
    var args = ["-layout"]
    if let s = start, let e = end { args += ["-f", "\(s)", "-l", "\(e)"] }
    args += [path, "-"]
    let res: (code: Int, out: Data, err: Data)
    do {
        res = try runCapturedProcess(executable: pdftotext, args: args, timeout: 30)
    } catch {
        throw ToolError("pdftotext failed")
    }
    if res.code != 0 {
        let msg = String(decoding: res.err, as: UTF8.self)
        throw ToolError("pdftotext failed: \(String(msg.prefix(500)))")
    }
    var text = String(decoding: res.out, as: UTF8.self)
    if text.count > TOOL_MAX_READ_OUTPUT {
        text = String(text.prefix(TOOL_MAX_READ_OUTPUT)) + "\n[truncated; pass pages to read a smaller range]\n"
    }
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        text = "[No extractable text in the requested PDF pages.]"
    }
    ToolFileState.shared.remember(path: path, sha: try sha256File(path: path))
    return ToolResult.ok(text)
}

func renderReadText(content: String, path: String, offset: Int, limit: Int?) -> String {
    if content.isEmpty {
        return "<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>"
    }
    let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.components(separatedBy: "\n")
    let total = lines.count
    let start = max(1, offset == 0 ? 1 : offset)
    if start > total {
        return "<system-reminder>Warning: the file exists but is shorter than the provided offset (\(start)). The file has \(total) lines.</system-reminder>"
    }
    let count = (limit ?? 0) > 0 ? (limit ?? TOOL_DEFAULT_READ_LINES) : TOOL_DEFAULT_READ_LINES
    let end = min(total, start + count - 1)
    var out: [String] = []
    var size = 0
    var shown = start - 1
    for index in (start - 1)..<end {
        var rendered = "\(index + 1)\t\(lines[index])"
        if rendered.count > TOOL_MAX_READ_OUTPUT {
            rendered = String(rendered.prefix(TOOL_MAX_READ_OUTPUT)) + "...[line truncated]"
        }
        let added = rendered.count + (out.isEmpty ? 0 : 1)
        if !out.isEmpty && size + added > TOOL_MAX_READ_OUTPUT { break }
        out.append(rendered)
        size += added
        shown = index + 1
    }
    var text = out.joined(separator: "\n")
    if shown < total {
        let remaining = max(1, shown - start + 1)
        text += "\n[Truncated: PARTIAL view — \(path): showing lines \(start)-\(shown) of \(total). Call Read with offset=\(shown + 1) limit=\(remaining) for the next page.]"
    }
    return text
}

func notebookJoin(_ value: Any?) -> String {
    if let s = value as? String { return s }
    if let arr = value as? [Any] {
        return arr.compactMap { $0 as? String }.joined()
    }
    return ""
}

func notebookOutputText(_ out: [String: Any]) -> String {
    let kind = out["output_type"] as? String ?? ""
    if kind == "stream" { return notebookJoin(out["text"]) }
    if kind == "execute_result" || kind == "display_data" {
        if let data = out["data"] as? [String: Any] {
            return notebookJoin(data["text/plain"])
        }
        return ""
    }
    if kind == "error" {
        let ename = out["ename"] as? String ?? ""
        let evalue = out["evalue"] as? String ?? ""
        var tail = ""
        if let tb = out["traceback"] as? [Any] {
            tail = tb.map { ($0 as? String) ?? String(describing: $0) }.joined(separator: "\n")
        }
        return "\(ename): \(evalue)\n\(tail)"
    }
    return ""
}

func notebookImage(_ out: [String: Any]) -> (data: Data, format: String)? {
    guard let data = out["data"] as? [String: Any] else { return nil }
    for (mime, fmt) in [("image/png", "png"), ("image/jpeg", "jpeg"), ("image/jpg", "jpeg")] {
        // Python only checks image/png and image/jpeg.
        if mime == "image/jpg" { continue }
        guard let raw = data[mime] as? String else { continue }
        let filtered = raw.filter { !$0.isWhitespace }
        if let decoded = Data(base64Encoded: filtered) {
            return (decoded, fmt)
        }
        return nil
    }
    return nil
}

func readNotebookResult(raw: Data, path: String) throws -> ToolResult {
    guard let object = try? JSONSerialization.jsonObject(with: raw, options: []),
          let notebook = object as? [String: Any],
          let cells = notebook["cells"] as? [Any] else {
        throw ToolError(TOOL_INVALID_NOTEBOOK)
    }
    for cellAny in cells {
        guard let cell = cellAny as? [String: Any] else { throw ToolError(TOOL_INVALID_NOTEBOOK) }
        guard let source = cell["source"] else { throw ToolError(TOOL_INVALID_NOTEBOOK) }
        if source is String { continue }
        if let arr = source as? [Any], arr.allSatisfy({ $0 is String }) { continue }
        throw ToolError(TOOL_INVALID_NOTEBOOK)
    }
    var language = "python"
    if let metadata = notebook["metadata"] as? [String: Any],
       let kernel = metadata["kernelspec"] as? [String: Any],
       let lang = kernel["language"] as? String, !lang.isEmpty {
        language = lang
    }
    enum Piece { case text(String); case image(Data, String) }
    var pieces: [Piece] = []
    for (index, cellAny) in cells.enumerated() {
        let cell = cellAny as! [String: Any]
        let cellType = cell["cell_type"] as? String ?? ""
        let source: String
        if let s = cell["source"] as? String { source = s }
        else if let arr = cell["source"] as? [Any] { source = arr.compactMap { $0 as? String }.joined() }
        else { source = "" }
        let cellId: String
        if let cid = cell["id"] as? String, !cid.isEmpty { cellId = cid } else { cellId = "cell-\(index)" }
        var tags = ""
        if cellType != "code" { tags += "<cell_type>\(cellType)</cell_type>" }
        else if language != "python" { tags += "<language>\(language)</language>" }
        let block = "<cell id=\"\(cellId)\">\(tags)\(source)</cell id=\"\(cellId)\">"
        var outputText = ""
        var images: [(Data, String)] = []
        if cellType == "code", let outputs = cell["outputs"] as? [Any] {
            for outAny in outputs {
                guard let out = outAny as? [String: Any] else { continue }
                let text = notebookOutputText(out)
                if !text.isEmpty { outputText += "\n" + text }
                if let (data, fmt) = notebookImage(out) { images.append((data, fmt)) }
            }
        }
        if !images.isEmpty {
            pieces.append(.text(block + outputText))
            for (data, fmt) in images { pieces.append(.image(data, fmt)) }
        } else {
            pieces.append(.text(block + outputText))
        }
    }
    let hasImage = pieces.contains { if case .image = $0 { return true }; return false }
    var blocks: [[String: Any]] = []
    if !hasImage {
        let text = pieces.map { piece -> String in
            if case .text(let s) = piece { return s }
            return ""
        }.joined(separator: "\n\n")
        blocks.append(["type": "text", "text": text])
        ToolFileState.shared.remember(path: path, sha: sha256Hex(raw))
        return ToolResult(text: text, blocks: blocks, isError: false)
    }
    var merged: [Piece] = []
    for piece in pieces {
        if case .text(let s) = piece, !merged.isEmpty, case .text(let prev) = merged[merged.count - 1] {
            merged[merged.count - 1] = .text(prev + "\n\n" + s)
        } else {
            merged.append(piece)
        }
    }
    var textParts: [String] = []
    for piece in merged {
        switch piece {
        case .text(let s):
            textParts.append(s)
            blocks.append(["type": "text", "text": s])
        case .image(let data, let fmt):
            blocks.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/\(fmt)"])
        }
    }
    ToolFileState.shared.remember(path: path, sha: sha256Hex(raw))
    return ToolResult(text: textParts.joined(separator: "\n\n"), blocks: blocks, isError: false)
}

func executeReadTool(args: [String: Any]) throws -> ToolResult {
    let filePath = argString(args, "file_path")
    let path = try resolveToolPath(filePath)
    let st = try toolPathExistsInfo(path)
    if (st.st_mode & S_IFMT) == S_IFDIR {
        throw ToolError("EISDIR: illegal operation on a directory, read '\(path)'")
    }
    if (st.st_mode & S_IFMT) != S_IFREG {
        throw ToolError("Only regular files may be read.")
    }
    let offset = argInt(args, "offset", default: 0) ?? 0
    let limit = argInt(args, "limit", default: TOOL_DEFAULT_READ_LINES) ?? TOOL_DEFAULT_READ_LINES
    let pages = argString(args, "pages")
    let allowLarge = argBool(args, "allow_large", default: false)
    let suffix = (path as NSString).pathExtension.lowercased()
    if ["png", "jpg", "jpeg", "gif", "webp"].contains(suffix) {
        return try readImageResult(path: path)
    }
    if suffix == "pdf" {
        return try readPDFResult(path: path, pages: pages.isEmpty ? nil : pages)
    }
    let data = try readTextLimited(path: path, allowLarge: allowLarge)
    if suffix == "ipynb" {
        if data.isEmpty {
            ToolFileState.shared.remember(path: path, sha: sha256Hex(data))
            return ToolResult.ok("<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>")
        }
        return try readNotebookResult(raw: data, path: path)
    }
    let content = try decodeToolText(data)
    ToolFileState.shared.remember(path: path, sha: sha256Hex(data))
    let rendered = renderReadText(content: content, path: path, offset: offset, limit: limit)
    return ToolResult.ok(rendered)
}

// MARK: - Write / Edit

func executeWriteTool(args: [String: Any]) throws -> ToolResult {
    let filePath = argString(args, "file_path")
    let content = argString(args, "content")
    let path = try resolveToolPath(filePath)
    let data = Data(content.utf8)
    if data.count > TOOL_MAX_FILE { throw ToolError("Content exceeds the 8 MiB file limit.") }
    if content.contains("\0") { throw ToolError("Text files cannot contain NUL bytes.") }
    var st = stat()
    if stat(path, &st) == 0 {
        if (st.st_mode & S_IFMT) == S_IFDIR {
            throw ToolError("EISDIR: illegal operation on a directory, write '\(path)'")
        }
        let saved = try requireReadState(path)
        let (sha, _) = try readTextFileLimited(path)
        if sha != saved { throw ToolError(TOOL_STALE_MESSAGE) }
        try writeBytesAtomic(path: path, data: data, createParents: false, createOnly: false, expectedSHA: saved)
        ToolFileState.shared.remember(path: path, sha: sha256Hex(data))
        return ToolResult.ok("The file \(path) has been updated successfully.\(TOOL_FILE_STATE_SUFFIX)")
    }
    try writeBytesAtomic(path: path, data: data, createParents: true, createOnly: true, expectedSHA: nil)
    ToolFileState.shared.remember(path: path, sha: sha256Hex(data))
    return ToolResult.ok("File created successfully at: \(path)\(TOOL_FILE_STATE_SUFFIX)")
}

func executeEditTool(args: [String: Any]) throws -> ToolResult {
    let filePath = argString(args, "file_path")
    let oldString = argString(args, "old_string")
    let newString = argString(args, "new_string")
    let replaceAll = argBool(args, "replace_all", default: false)
    let path = try resolveToolPath(filePath)
    if oldString == newString {
        throw ToolError("No changes to make: old_string and new_string are exactly the same.")
    }
    let exists = FileManager.default.fileExists(atPath: path)
    if exists {
        var st = stat()
        if stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR {
            throw ToolError("EISDIR: illegal operation on a directory, read '\(path)'")
        }
        let oldView = oldString.replacingOccurrences(of: "\r\n", with: "\n")
        let newView = newString.replacingOccurrences(of: "\r\n", with: "\n")
        var after: String
        var crlf: Bool
        var replacedAll = false
        var saved: String
        if oldString.isEmpty {
            let (sha, raw) = try readTextFileLimited(path)
            let before = raw.replacingOccurrences(of: "\r\n", with: "\n")
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ToolError("Cannot create new file - file already exists.")
            }
            saved = try requireReadState(path)
            if sha != saved { throw ToolError(TOOL_STALE_MESSAGE) }
            after = newView
            crlf = raw.contains("\r\n")
        } else {
            saved = try requireReadState(path)
            let (sha, raw) = try readTextFileLimited(path)
            if sha != saved { throw ToolError(TOOL_STALE_MESSAGE) }
            let before = raw.replacingOccurrences(of: "\r\n", with: "\n")
            crlf = raw.contains("\r\n")
            let count = before.components(separatedBy: oldView).count - 1
            if count == 0 {
                throw ToolError("String to replace not found in file.\nString: \(oldString)")
            }
            if count > 1 && !replaceAll {
                throw ToolError("Found \(count) matches of the string to replace, but replace_all is false. To replace all occurrences, set replace_all to true. To replace only one occurrence, please provide more context to uniquely identify the instance.\nString: \(oldString)")
            }
            if replaceAll {
                after = before.replacingOccurrences(of: oldView, with: newView)
                replacedAll = true
            } else if let r = before.range(of: oldView) {
                after = before.replacingCharacters(in: r, with: newView)
            } else {
                after = before
            }
        }
        let stored = crlf ? after.replacingOccurrences(of: "\n", with: "\r\n") : after
        let data = Data(stored.utf8)
        if data.count > TOOL_MAX_FILE { throw ToolError("Result would exceed the 8 MiB file limit.") }
        if stored.contains("\0") { throw ToolError("Text files cannot contain NUL bytes.") }
        try writeBytesAtomic(path: path, data: data, createParents: false, createOnly: false, expectedSHA: saved)
        ToolFileState.shared.remember(path: path, sha: sha256Hex(data))
        if replacedAll {
            return ToolResult.ok("The file \(path) has been updated. All occurrences were successfully replaced.\(TOOL_FILE_STATE_SUFFIX)")
        }
        return ToolResult.ok("The file \(path) has been updated successfully.\(TOOL_FILE_STATE_SUFFIX)")
    }
    if !oldString.isEmpty {
        throw ToolError("File does not exist: \(path)")
    }
    let data = Data(newString.utf8)
    if data.count > TOOL_MAX_FILE { throw ToolError("Result would exceed the 8 MiB file limit.") }
    if newString.contains("\0") { throw ToolError("Text files cannot contain NUL bytes.") }
    try writeBytesAtomic(path: path, data: data, createParents: true, createOnly: true, expectedSHA: nil)
    ToolFileState.shared.remember(path: path, sha: sha256Hex(data))
    return ToolResult.ok("The file \(path) has been updated successfully.\(TOOL_FILE_STATE_SUFFIX)")
}

// MARK: - Bash + command jobs

let BASH_ENV_ALLOW: [String] = [
    "HOME", "PATH", "USER", "LOGNAME", "SHELL", "LANG", "LANGUAGE", "LC_ALL", "LC_CTYPE",
    "TZ", "TERM", "TMPDIR",
    "VIRTUAL_ENV", "CONDA_PREFIX", "CONDA_DEFAULT_ENV", "CONDA_SHLVL", "CONDA_EXE",
    "CONDA_PYTHON_EXE", "_CONDA_EXE", "_CONDA_ROOT", "CONDA_PROMPT_MODIFIER", "PYTHONPATH",
    "SSH_AUTH_SOCK", "SSH_AGENT_PID", "GPG_AGENT_INFO",
    "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
    "XDG_SESSION_TYPE", "XDG_SESSION_DESKTOP", "XDG_CURRENT_DESKTOP", "XDG_DATA_DIRS",
    "XDG_CONFIG_DIRS",
    "http_proxy", "https_proxy", "all_proxy", "no_proxy",
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "PROXY_PORT",
    "NPM_GLOBAL", "PNPM_HOME", "COREPACK_ENABLE_AUTO_PIN", "PIP_DISABLE_PIP_VERSION_CHECK",
    "TESSDATA_PREFIX",
]
let BASH_ENV_DENY_MARKERS = ["TOKEN", "SECRET", "PASSWORD", "API_KEY", "ACCESS_KEY", "PRIVATE_KEY"]
let BASH_TIMEOUT_DEFAULT = 120_000.0
let BASH_TIMEOUT_MAX = 600_000.0
let BASH_FOREGROUND_WAIT_CAP = 20.0
let BASH_STATUS_WAIT_MAX = 35.0
let BASH_LOG_LIMIT = 256_000
let BASH_DEFAULT_TAIL = 16_000
let BASH_MAX_ACTIVE = 6
let BASH_MAX_HISTORY = 48
let BASH_WRAPPER = """
__gb_cmd=$1
__gb_start=$2
__gb_pwd_file=$3
shift 3
cd -- "$__gb_start" || exit 1
trap '__gb_rc=$?; pwd -P > "$__gb_pwd_file" 2>/dev/null; exit $__gb_rc' EXIT
eval "$__gb_cmd"

"""

func bashChildEnvironment() -> [String: String] {
    let processEnv = ProcessInfo.processInfo.environment
    var env: [String: String] = [:]
    for key in BASH_ENV_ALLOW {
        guard let value = processEnv[key] else { continue }
        let up = key.uppercased()
        if BASH_ENV_DENY_MARKERS.contains(where: { up.contains($0) }) { continue }
        env[key] = value
    }
    let standard = shellEnvironment()
    let pathParts = (standard["PATH"] ?? "").split(separator: ":").map(String.init)
    let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
    var merged: [String] = []
    for p in pathParts + existing where !merged.contains(p) { merged.append(p) }
    env["PATH"] = merged.joined(separator: ":")
    env["HOME"] = HOME
    env["USER"] = NSUserName()
    env["LOGNAME"] = NSUserName()
    env["SHELL"] = env["SHELL"] ?? "/bin/bash"
    env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
    env["TERM"] = env["TERM"] ?? "dumb"
    env["TMPDIR"] = env["TMPDIR"] ?? NSTemporaryDirectory()
    return env
}

final class BashJob {
    let id: String
    let cwd: String
    let background: Bool
    let timeoutSeconds: Double?
    let started = Date()
    let pid: pid_t
    let outPath: String
    let errPath: String
    let cwdFile: String
    let trackCwd: Bool
    var exitCode: Int?
    var finished: Date?
    var stopReason: String?
    var reaped = false
    var done = false
    var terminatedAt: Date?
    var groupKillAt: Date?
    var cwdHandled = false

    init(id: String, cwd: String, background: Bool, timeoutSeconds: Double?, pid: pid_t,
         outPath: String, errPath: String, cwdFile: String, trackCwd: Bool) {
        self.id = id; self.cwd = cwd; self.background = background
        self.timeoutSeconds = timeoutSeconds; self.pid = pid
        self.outPath = outPath; self.errPath = errPath
        self.cwdFile = cwdFile; self.trackCwd = trackCwd
    }
}

final class BashJobManager {
    static let shared = BashJobManager()
    private let lock = NSLock()
    private var jobs: [String: BashJob] = [:]
    private var order: [String] = []
    private var currentCwd: String = HOME
    private var timer: DispatchSourceTimer?
    private var lastSignalCheck: [String: Date] = [:]

    init() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
        t.setEventHandler { [weak self] in self?.reapAll() }
        t.resume()
        timer = t
    }

    func hasActiveJobs() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return jobs.values.contains { !$0.done }
    }

    private func killGroup(_ pid: pid_t, _ sig: Int32) {
        if pid > 0 { _ = Darwin.kill(-pid, sig) }
    }

    private func parseStatus(_ status: Int32) -> Int {
        let sig = status & 0x7f
        if sig == 0 { return Int((status >> 8) & 0xff) }
        return -Int(sig)
    }

    private func finalizeCwdIfNeeded(_ job: BashJob) {
        if job.cwdHandled { return }
        job.cwdHandled = true
        if job.trackCwd, job.exitCode == 0, job.stopReason == nil {
            if let text = try? String(contentsOfFile: job.cwdFile, encoding: .utf8) {
                let p = text.trimmingCharacters(in: .whitespacesAndNewlines)
                var isDir: ObjCBool = false
                if !p.isEmpty, FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                    let resolved = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
                    var d: ObjCBool = false
                    if FileManager.default.fileExists(atPath: resolved, isDirectory: &d), d.boolValue {
                        currentCwd = resolved
                    }
                }
            }
        }
        try? FileManager.default.removeItem(atPath: job.cwdFile)
    }

    private func finishIfReapedLocked(_ job: BashJob, now: Date) {
        if let killAt = job.groupKillAt, now >= killAt {
            _ = Darwin.kill(-job.pid, SIGKILL)
            job.groupKillAt = nil
        }
        if job.exitCode == nil && !job.reaped {
            var status: Int32 = 0
            let r = waitpid(job.pid, &status, WNOHANG)
            if r == job.pid {
                job.reaped = true
                job.exitCode = parseStatus(status)
                job.finished = Date()
                _ = Darwin.kill(-job.pid, SIGTERM)
                job.groupKillAt = Date().addingTimeInterval(0.5)
                finalizeCwdIfNeeded(job)
            } else if r < 0 && errno == ECHILD {
                job.reaped = true
                job.exitCode = job.exitCode ?? -1
                job.finished = Date()
                finalizeCwdIfNeeded(job)
            }
        }
        if job.reaped && !job.done {
            job.done = true
        }
    }

    private func reapAll() {
        lock.lock()
        let now = Date()
        for id in order {
            guard let job = jobs[id], !job.done else { continue }
            if !job.reaped {
                if job.timeoutSeconds != nil && !job.background && job.stopReason == nil {
                    if let t = job.timeoutSeconds, now.timeIntervalSince(job.started) >= t {
                        job.stopReason = "timed_out"
                        killGroup(job.pid, SIGTERM)
                        job.terminatedAt = now
                    }
                }
                if job.stopReason != nil, job.terminatedAt == nil {
                    killGroup(job.pid, SIGTERM)
                    job.terminatedAt = now
                }
                if let termAt = job.terminatedAt, now.timeIntervalSince(termAt) >= 1.0 {
                    killGroup(job.pid, SIGKILL)
                }
            }
            finishIfReapedLocked(job, now: now)
            if job.reaped && job.done {
                // keep bounded history
                let finishedIDs = order.filter { jobs[$0]?.done == true }
                if finishedIDs.count > BASH_MAX_HISTORY {
                    for old in finishedIDs.prefix(finishedIDs.count - BASH_MAX_HISTORY) {
                        if let j = jobs.removeValue(forKey: old) {
                            try? FileManager.default.removeItem(atPath: j.outPath)
                            try? FileManager.default.removeItem(atPath: j.errPath)
                            try? FileManager.default.removeItem(atPath: j.cwdFile)
                        }
                        order.removeAll { $0 == old }
                    }
                }
            }
        }
        lock.unlock()
    }

    private func readTail(path: String, tailBytes: Int) -> (text: String, total: Int, truncated: Bool) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let total = (attrs[.size] as? NSNumber)?.intValue else {
            return ("", 0, false)
        }
        guard total > 0, let fh = FileHandle(forReadingAtPath: path) else { return ("", total, false) }
        defer { try? fh.close() }
        let take = min(max(0, tailBytes), total)
        let start = UInt64(total - take)
        do {
            try fh.seek(toOffset: start)
            let data = try fh.read(upToCount: take) ?? Data()
            return (String(decoding: data, as: UTF8.self), total, total > take)
        } catch {
            return ("", total, total > take)
        }
    }

    private func resultLocked(_ job: BashJob, tailBytes: Int) -> [String: Any] {
        let state: String
        if job.done {
            state = job.stopReason ?? (job.exitCode == 0 ? "succeeded" : "failed")
        } else {
            state = "running"
        }
        let out = readTail(path: job.outPath, tailBytes: tailBytes)
        let err = readTail(path: job.errPath, tailBytes: tailBytes)
        let end = job.finished ?? Date()
        let elapsed = (end.timeIntervalSince(job.started) * 1000).rounded() / 1000
        var hint: Any = NSNull()
        if state == "running" {
            hint = job.background
                ? "Background job started. Do not poll it; call command_status only when you need output or completion."
                : "Command still running. Call command_status(job_id, wait_seconds=35) until state != running."
        } else if state == "timed_out" {
            if let t = job.timeoutSeconds {
                hint = "Command timed out after \(String(format: "%g", t))s and was stopped. Re-run with a larger timeout or use run_in_background=true."
            } else {
                hint = "Command timed out and was stopped."
            }
        } else if out.truncated || err.truncated {
            hint = "Output was truncated (stdout \(out.total) bytes, stderr \(err.total) bytes). Re-run a narrower command (head, sed -n, rg) or call command_status with tail_bytes up to 256000."
        }
        var exitValue: Any = NSNull()
        if job.done, let code = job.exitCode { exitValue = code }
        return [
            "job_id": job.id,
            "project": "local",
            "cwd": job.cwd,
            "state": state,
            "exit_code": exitValue,
            "stdout_tail": out.text,
            "stderr_tail": err.text,
            "elapsed_seconds": elapsed,
            "stdout_total_bytes": out.total,
            "stderr_total_bytes": err.total,
            "stdout_truncated": out.truncated,
            "stderr_truncated": err.truncated,
            "hint": hint,
        ]
    }

    private func resultFor(_ job: BashJob, tailBytes: Int = BASH_DEFAULT_TAIL) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return resultLocked(job, tailBytes: tailBytes)
    }

    private func isDone(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return jobs[id]?.done ?? true
    }

    func bash(args: [String: Any], cancelPath: String?) throws -> ToolResult {
        let command = argString(args, "command")
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || command.contains("\0") {
            throw ToolError("Provide a non-empty shell command without NUL characters.")
        }
        let timeoutMs = argDouble(args, "timeout", default: BASH_TIMEOUT_DEFAULT) ?? BASH_TIMEOUT_DEFAULT
        if timeoutMs <= 0 || timeoutMs > BASH_TIMEOUT_MAX {
            throw ToolError("timeout must be > 0 and <= 600000")
        }
        let runInBackground = argBool(args, "run_in_background", default: false)
        let timeoutSeconds = timeoutMs / 1000.0
        let waitSeconds = min(timeoutSeconds, BASH_FOREGROUND_WAIT_CAP)

        lock.lock()
        let active = jobs.values.filter { !$0.done }.count
        lock.unlock()
        if active >= BASH_MAX_ACTIVE {
            throw ToolError("Too many commands are running. Stop a job and retry.")
        }

        lock.lock()
        var cwd = currentCwd
        lock.unlock()
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) || !isDir.boolValue {
            cwd = HOME
        }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let tmp = NSTemporaryDirectory()
        let outPath = tmp + "gb-bash-\(id).out"
        let errPath = tmp + "gb-bash-\(id).err"
        let cwdFile = tmp + ".gb-cwd-\(id)"
        FileManager.default.createFile(atPath: outPath, contents: nil, attributes: [.posixPermissions: NSNumber(value: 0o600)])
        FileManager.default.createFile(atPath: errPath, contents: nil, attributes: [.posixPermissions: NSNumber(value: 0o600)])
        FileManager.default.createFile(atPath: cwdFile, contents: nil, attributes: [.posixPermissions: NSNumber(value: 0o600)])

        let bashBin = FileManager.default.isExecutableFile(atPath: "/bin/bash") ? "/bin/bash" : "/bin/sh"
        let argv: [String]
        let trackCwd = !runInBackground
        if trackCwd {
            argv = ["-c", BASH_WRAPPER, bashBin, command, cwd, cwdFile]
        } else {
            argv = ["-c", command]
        }
        let (pid, spawnErr) = spawnProcess(executable: bashBin, arguments: argv,
                                           environment: bashChildEnvironment(), cwd: cwd,
                                           outPath: outPath, errPath: errPath)
        if let e = spawnErr {
            try? FileManager.default.removeItem(atPath: outPath)
            try? FileManager.default.removeItem(atPath: errPath)
            try? FileManager.default.removeItem(atPath: cwdFile)
            throw ToolError("failed to launch: \(e)")
        }
        let job = BashJob(id: id, cwd: cwd, background: runInBackground,
                          timeoutSeconds: runInBackground ? nil : timeoutSeconds,
                          pid: pid, outPath: outPath, errPath: errPath,
                          cwdFile: cwdFile, trackCwd: trackCwd)
        lock.lock()
        jobs[id] = job
        order.append(id)
        lock.unlock()

        if runInBackground {
            let d = resultFor(job)
            return ToolResult.json(d)
        }

        let waitEnd = Date().addingTimeInterval(waitSeconds)
        while Date() < waitEnd {
            if let cp = cancelPath, FileManager.default.fileExists(atPath: cp) {
                _ = self.stopJobID(id, reason: "cancelled", tailBytes: BASH_DEFAULT_TAIL)
                break
            }
            if isDone(id) { break }
            usleep(20_000)
        }
        if !isDone(id) && waitSeconds + 0.001 >= timeoutSeconds {
            _ = self.stopJobID(id, reason: "timed_out", tailBytes: BASH_DEFAULT_TAIL)
        }
        let d = resultFor(job)
        return ToolResult.json(d)
    }

    func status(args: [String: Any]) throws -> ToolResult {
        let jobID = argString(args, "job_id")
        let tailBytes = min(max(argInt(args, "tail_bytes", default: BASH_DEFAULT_TAIL) ?? BASH_DEFAULT_TAIL, 1), BASH_LOG_LIMIT)
        let wait = min(max(argDouble(args, "wait_seconds", default: 0) ?? 0, 0), BASH_STATUS_WAIT_MAX)
        lock.lock()
        guard let job = jobs[jobID] else {
            lock.unlock()
            throw ToolError("Unknown command job for this connection.")
        }
        lock.unlock()
        if wait > 0 {
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline && !isDone(jobID) {
                usleep(25_000)
            }
        }
        return ToolResult.json(resultFor(job, tailBytes: tailBytes))
    }

    func stopCommand(args: [String: Any]) throws -> ToolResult {
        let jobID = argString(args, "job_id")
        lock.lock()
        guard jobs[jobID] != nil else {
            lock.unlock()
            throw ToolError("Unknown command job for this connection.")
        }
        lock.unlock()
        let d = stopJobID(jobID, reason: "cancelled", tailBytes: BASH_DEFAULT_TAIL)
        return ToolResult.json(d)
    }

    private func stopJobID(_ id: String, reason: String, tailBytes: Int) -> [String: Any] {
        lock.lock()
        guard let job = jobs[id] else {
            lock.unlock()
            return [:]
        }
        if !job.done {
            if job.exitCode == nil && job.stopReason == nil { job.stopReason = reason }
            if job.exitCode == nil {
                killGroup(job.pid, SIGTERM)
                job.terminatedAt = Date()
            }
        }
        lock.unlock()
        let grace = Date().addingTimeInterval(1.0)
        while Date() < grace && !isDone(id) { usleep(20_000) }
        if !isDone(id) {
            lock.lock()
            if !job.done && job.exitCode == nil { killGroup(job.pid, SIGKILL) }
            lock.unlock()
            let hard = Date().addingTimeInterval(3.0)
            while Date() < hard && !isDone(id) { usleep(20_000) }
        }
        return resultFor(job, tailBytes: tailBytes)
    }
}

// MARK: - Dispatcher

func executePortedTool(name: String, args: [String: Any], cancelPath: String?) -> ToolResult? {
    do {
        switch name {
        case "Bash":
            return try BashJobManager.shared.bash(args: args, cancelPath: cancelPath)
        case "command_status":
            return try BashJobManager.shared.status(args: args)
        case "stop_command":
            return try BashJobManager.shared.stopCommand(args: args)
        case "Read":
            return try executeReadTool(args: args)
        case "Write":
            return try executeWriteTool(args: args)
        case "Edit":
            return try executeEditTool(args: args)
        default:
            return nil
        }
    } catch let e as ToolError {
        return ToolResult.error(e.message)
    } catch {
        return ToolResult.error("\(error)")
    }
}

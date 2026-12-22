// Embedded auto-clicker for Gemini for macOS permission cards.
//
// Originally the standalone gemini-autoclick project; now also runs inside the
// gemini-bypass-helper daemon (which is launched through Terminal.app, so it
// inherits Terminal's Accessibility TCC trust).
//
// Safety model: an allow button is only pressed when the same card container
// also exposes a deny/cancel button (e.g. "拒绝 / 不允许 / 取消 / Deny / Cancel").
// Deny buttons are never pressed.

import Cocoa
import ApplicationServices

final class Autoclicker {
    struct Config {
        var dryRun: Bool = false
        var intervalMs: Int = 2000
        var bundle: String = "com.google.GeminiMacOS"
        var lockPath: String = ""
        var runOnce: Bool = false
        var acquireLock: Bool = true
        var scanAllRowsEvery: Int = 10
    }

    // Allow-button labels, with priority (higher = preferred when a card offers
    // several allow options). Extend these for other UI languages if needed.
    static let allowLabels: [String: Int] = [
        "始终允许": 100, "Always allow": 100, "Always Allow": 100, "Allow always": 100,
        "在此对话中允许": 90, "Allow for this chat": 90,
        "允许": 80, "Allow": 80,
        "允许一次": 70, "Allow once": 70, "Allow Once": 70,
        "继续": 30, "Continue": 30,
    ]
    // Buttons that mark a container as a permission card. Never pressed.
    static let denyLabels: Set<String> = [
        "拒绝", "不允许", "取消", "以后再说", "否",
        "Deny", "Don't allow", "Don’t allow", "Dont allow", "Cancel", "Not now", "No",
    ]
    static let skipRoles: Set<String> = ["AXOutline", "AXScrollBar", "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuButton"]
    static let leafRoles: Set<String> = ["AXStaticText", "AXImage", "AXLink", "AXHeading", "AXTextField", "AXTextArea"]

    struct Candidate {
        let el: AXUIElement
        let label: String
        let priority: Int
        let ident: String
        let help: String
    }

    let cfg: Config
    let log: (String) -> Void
    var lockFD: Int32 = -1
    var fullScanTick = 0
    var gVisited = 0
    var lastPress: [String: (time: Date, count: Int)] = [:]

    init(_ cfg: Config, log: @escaping (String) -> Void) {
        self.cfg = cfg
        self.log = log
    }

    func norm(_ s: String) -> String {
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{00a0}", with: " ")
    }

    func acquireLock() -> Bool {
        let dir = (cfg.lockPath as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        lockFD = open(cfg.lockPath, O_CREAT | O_RDWR, 0o644)
        if lockFD < 0 { return true }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 { return false }
        ftruncate(lockFD, 0)
        let s = "\(getpid())\n"
        _ = s.withCString { write(lockFD, $0, strlen($0)) }
        return true
    }

    // MARK: - Accessibility helpers
    func axString(_ e: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let val = v else { return "" }
        if let s = val as? String { return s }
        if let n = val as? NSNumber { return n.stringValue }
        return ""
    }

    static let attrNames = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute,
                            kAXHelpAttribute, kAXEnabledAttribute, kAXChildrenAttribute] as [String]
    // indices: 0 role, 1 title, 2 desc, 3 ident, 4 help, 5 enabled, 6 children
    func axBatch(_ e: AXUIElement) -> [Any] {
        var out: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(e, Autoclicker.attrNames as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out)
        if err != .success || out == nil { return [String](repeating: "", count: 7) }
        return (out as? [Any]) ?? []
    }
    func strAt(_ arr: [Any], _ i: Int) -> String {
        guard i < arr.count else { return "" }
        let v = arr[i]
        if v is NSNull { return "" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    func kidsAt(_ arr: [Any]) -> [AXUIElement] {
        guard 6 < arr.count, let k = arr[6] as? [AXUIElement] else { return [] }
        return k
    }

    // MARK: - Scanning
    func scanSubtree(_ root: AXUIElement, collect: inout [Candidate], nodeBudget: inout Int, depth: Int = 0, allRows: Bool) {
        if depth > 40 || nodeBudget <= 0 { return }
        nodeBudget -= 1
        gVisited += 1
        let arr = axBatch(root)
        let role = strAt(arr, 0)
        let id = strAt(arr, 3)

        if role == "AXButton" {
            let title = norm(strAt(arr, 1))
            let desc = norm(strAt(arr, 2))
            let help = norm(strAt(arr, 4))
            let label = !desc.isEmpty ? desc : title
            if let p = Autoclicker.allowLabels[label] {
                let enabled = (arr.count > 5 ? (arr[5] as? NSNumber)?.boolValue : nil) ?? true
                if enabled {
                    collect.append(Candidate(el: root, label: label, priority: p, ident: id, help: help))
                }
            }
            return
        }

        if Autoclicker.skipRoles.contains(role) { return }
        let kids = kidsAt(arr)
        if kids.isEmpty { return }
        if Autoclicker.leafRoles.contains(role) { return }

        // The transcript container is an AXGroup whose last child is the
        // "AXColumn #content" anchor. Pending confirmation cards are always in the
        // newest rows, so only scan the last few rows (newest first) and stop as
        // soon as we find a candidate. Every ~10s scan more rows as a safety net.
        if kids.count > 1, let last = kids.last {
            let la = axBatch(last)
            if strAt(la, 0) == "AXColumn" && strAt(la, 3) == "content" {
                let rows = Array(kids.dropLast())
                let limit = allRows ? 10 : 3
                for r in rows.suffix(limit).reversed() {
                    scanSubtree(r, collect: &collect, nodeBudget: &nodeBudget, depth: depth + 1, allRows: allRows)
                    if !collect.isEmpty && !allRows { break }
                }
                return
            }
        }
        if role == "AXColumn" && id == "content" { return }
        for k in kids {
            scanSubtree(k, collect: &collect, nodeBudget: &nodeBudget, depth: depth + 1, allRows: allRows)
        }
    }

    // Collect button labels + text inside a container to validate that an allow
    // button really belongs to a permission card (must have a deny option).
    func inspectContainer(_ c: AXUIElement, depth: Int = 0, nodes: inout Int) -> (buttons: [String], text: String) {
        var btns: [String] = []
        var texts: [String] = []
        if depth > 8 || nodes <= 0 { return (btns, "") }
        nodes -= 1
        let arr = axBatch(c)
        let role = strAt(arr, 0)
        if role == "AXButton" {
            let t = norm(strAt(arr, 1)); let d = norm(strAt(arr, 2))
            btns.append(!d.isEmpty ? d : t)
        }
        let t = norm(strAt(arr, 1)); let d = norm(strAt(arr, 2)); let v = axString(c, kAXValueAttribute)
        for s in [t, d] where !s.isEmpty { texts.append(s) }
        if !v.isEmpty { texts.append(String(v.prefix(300))) }
        for k in kidsAt(arr) {
            let r = inspectContainer(k, depth: depth + 1, nodes: &nodes)
            btns.append(contentsOf: r.buttons)
            if !r.text.isEmpty { texts.append(r.text) }
        }
        return (btns, texts.joined(separator: " | "))
    }

    func handleWindow(_ win: AXUIElement, allRows: Bool) -> Bool {
        var candidates: [Candidate] = []
        var budget = 4000
        scanSubtree(win, collect: &candidates, nodeBudget: &budget, allRows: allRows)
        if candidates.isEmpty { return false }

        for cand in candidates.sorted(by: { $0.priority > $1.priority }) {
            var cur: AXUIElement? = cand.el
            var foundCard = false
            var summary = ""
            for _ in 0..<6 {
                var pv: CFTypeRef?
                guard let c = cur,
                      AXUIElementCopyAttributeValue(c, kAXParentAttribute as CFString, &pv) == .success,
                      let p = pv else { break }
                let parent = p as! AXUIElement
                cur = parent
                let prole = axString(parent, kAXRoleAttribute)
                if prole == "AXWindow" { break }
                var n = 80
                let info = inspectContainer(parent, nodes: &n)
                let hasDeny = info.buttons.contains(where: { Autoclicker.denyLabels.contains($0) })
                if hasDeny {
                    foundCard = true
                    summary = info.text
                    break
                }
            }
            if !foundCard { continue }

            let shortSummary = summary.replacingOccurrences(of: "\n", with: " ").prefix(160)
            let signature = "\(cand.ident)|\(cand.label)|\(shortSummary)"
            let now = Date()
            if let st = lastPress[signature], now.timeIntervalSince(st.time) < 5.0 {
                continue
            }
            if let st = lastPress[signature], st.count >= 4, now.timeIntervalSince(st.time) < 60.0 {
                continue
            }

            let action = cfg.dryRun ? "WOULD_PRESS" : "PRESS"
            log("\(action) label=\"\(cand.label)\" id=\"\(cand.ident)\" help=\"\(cand.help)\" card=\"\(shortSummary)\"")
            if !cfg.dryRun {
                let err = AXUIElementPerformAction(cand.el, kAXPressAction as CFString)
                if err == .success {
                    log("OK pressed \"\(cand.label)\"")
                } else {
                    log("FAILED press err=\(err.rawValue)")
                }
            }
            let prev = lastPress[signature]
            let cnt = (prev != nil && now.timeIntervalSince(prev!.time) < 60.0) ? prev!.count + 1 : 1
            lastPress[signature] = (now, cnt)
            if lastPress.count > 200 { lastPress = lastPress.filter { now.timeIntervalSince($0.value.time) < 300 } }
            return true
        }
        return false
    }

    func scanOnce() -> Bool {
        var any = false
        gVisited = 0
        fullScanTick += 1
        let interval = max(100, cfg.intervalMs)
        let allRows = (fullScanTick % max(1, Int(cfg.scanAllRowsEvery * 1000 / interval)) == 0)
        // Query LaunchServices directly on every scan: NSWorkspace.shared.runningApplications
        // can stay stale in a long-running CLI process after the target app restarts.
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: cfg.bundle) {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &v) == .success,
                  let wins = v as? [AXUIElement] else { continue }
            for w in wins {
                if handleWindow(w, allRows: allRows) { any = true }
            }
        }
        return any
    }

    // MARK: - Main loop
    func run() {
        if cfg.acquireLock && !acquireLock() {
            log("another autoclick instance is already running, exiting")
            return
        }
        log("=== autoclick starting pid=\(getpid()) dryRun=\(cfg.dryRun) interval=\(cfg.intervalMs)ms trusted=\(AXIsProcessTrusted()) ===")
        if cfg.runOnce {
            _ = scanOnce()
            return
        }

        var lastTrustWarn = Date.distantPast
        var lastHeartbeat = Date()
        while true {
            autoreleasepool {
                let trusted = AXIsProcessTrusted()
                if !trusted && Date().timeIntervalSince(lastTrustWarn) > 60 {
                    log("WARNING: Accessibility trust is FALSE — cannot read/press UI. Run from Terminal (TCC-allowed) or grant Accessibility to this binary.")
                    lastTrustWarn = Date()
                }
                if Date().timeIntervalSince(lastHeartbeat) > 300 {
                    log("heartbeat trusted=\(trusted)")
                    lastHeartbeat = Date()
                }
                if trusted {
                    let t0 = Date()
                    let pressed = scanOnce()
                    let ms = Date().timeIntervalSince(t0) * 1000
                    if ProcessInfo.processInfo.environment["GAC_DEBUG"] == "1" {
                        log("scan took \(String(format: "%.0f", ms))ms nodes=\(gVisited) trusted=\(trusted) pressed=\(pressed)")
                    } else if ms > 800 {
                        log("slow scan \(String(format: "%.0f", ms))ms")
                    }
                    if pressed {
                        usleep(useconds_t(1200 * 1000)) // give the UI time to update after a click
                        return
                    }
                }
            }
            usleep(useconds_t(max(100, cfg.intervalMs) * 1000))
        }
    }
}

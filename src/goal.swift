// Goal mode auto-continue supervisor.
//
// A single MCP tool (`goal` with enabled=true/false) writes a small state file.
// While enabled, the daemon watches the matching Gemini conversation. Whenever
// Gemini goes idle without turning goal mode off, it types "继续" and sends it.

import Cocoa
import ApplicationServices

final class GoalDriver {
    let statePath: String
    let log: (String) -> Void
    let bundleID = "com.google.GeminiMacOS"
    let maxNudges = 200
    let idleStableSeconds: TimeInterval = 10.0
    let minNudgeGap: TimeInterval = 30.0
    let retryGap: TimeInterval = 45.0

    var activeId: String?
    var boundTitle: String?
    var nudges = 0
    var lastNudgeAt: Date?
    var lastNudgeSig = ""
    var lastSig = ""
    var lastSigChange = Date()
    var exhausted = false
    var waitingOnBackground = false
    var waitingOnScheduled = false

    init(statePath: String, log: @escaping (String) -> Void) {
        self.statePath = statePath
        self.log = log
    }

    // MARK: - State file

    func readState() -> (enabled: Bool, id: String?)? {
        guard let data = FileManager.default.contents(atPath: statePath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let enabled = (obj["enabled"] as? Bool) ?? (obj["enabled"] as? NSNumber)?.boolValue ?? false
        return (enabled, obj["id"] as? String)
    }

    // MARK: - Accessibility helpers

    func axString(_ e: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let val = v else { return "" }
        if let s = val as? String { return s }
        if let n = val as? NSNumber { return n.stringValue }
        return ""
    }

    func axKids(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success,
              let a = v as? [AXUIElement] else { return [] }
        return a
    }

    func axFrame(_ e: AXUIElement) -> CGRect? {
        var p: CFTypeRef?
        var s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &s) == .success,
              let pv = p, let sv = s else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    static let skipRoles: Set<String> = ["AXOutline", "AXScrollBar", "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuButton"]

    func mainWindow() -> (AXUIElement, String)? {
        // Live LaunchServices lookup (NSWorkspace.shared.runningApplications can go stale).
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &v) == .success,
                  let wins = v as? [AXUIElement] else { continue }
            for w in wins {
                let t = axString(w, kAXTitleAttribute)
                if t.hasPrefix("Gemini - ") {
                    return (w, String(t.dropFirst("Gemini - ".count)))
                }
            }
        }
        return nil
    }

    func findTranscriptRows(_ root: AXUIElement, depth: Int = 0) -> [AXUIElement]? {
        if depth > 35 { return nil }
        let role = axString(root, kAXRoleAttribute)
        if GoalDriver.skipRoles.contains(role) { return nil }
        let kids = axKids(root)
        if kids.count > 1, let last = kids.last {
            let lr = axString(last, kAXRoleAttribute)
            let lid = axString(last, kAXIdentifierAttribute)
            if lr == "AXColumn" && lid == "content" {
                return Array(kids.dropLast())
            }
        }
        for k in kids {
            if let r = findTranscriptRows(k, depth: depth + 1) { return r }
        }
        return nil
    }

    func findInputTextArea(_ root: AXUIElement, depth: Int = 0) -> AXUIElement? {
        if depth > 40 { return nil }
        let role = axString(root, kAXRoleAttribute)
        if GoalDriver.skipRoles.contains(role) { return nil }
        if role == "AXTextArea" && !axString(root, kAXDescriptionAttribute).isEmpty {
            return root
        }
        for k in axKids(root) {
            if let r = findInputTextArea(k, depth: depth + 1) { return r }
        }
        return nil
    }

    func findBusyButton(_ root: AXUIElement, depth: Int = 0) -> Bool {
        if depth > 40 { return false }
        let role = axString(root, kAXRoleAttribute)
        if GoalDriver.skipRoles.contains(role) { return false }
        if role == "AXButton" {
            let t = axString(root, kAXTitleAttribute)
            let d = axString(root, kAXDescriptionAttribute)
            let label = d.isEmpty ? t : d
            if label == "停止回答" || label == "Stop responding" || label == "Stop" { return true }
        }
        for k in axKids(root) {
            if findBusyButton(k, depth: depth + 1) { return true }
        }
        return false
    }

    func collectRowInfo(_ e: AXUIElement, depth: Int = 0, budget: inout Int,
                        texts: inout [String], buttons: inout [String]) {
        if depth > 30 || budget <= 0 { return }
        budget -= 1
        let role = axString(e, kAXRoleAttribute)
        if GoalDriver.skipRoles.contains(role) { return }
        if role == "AXButton" {
            let t = axString(e, kAXTitleAttribute)
            let d = axString(e, kAXDescriptionAttribute)
            let label = d.isEmpty ? t : d
            if !label.isEmpty { buttons.append(label) }
            return
        }
        if role == "AXStaticText" || role == "AXHeading" || role == "AXTextArea" {
            let v = axString(e, kAXValueAttribute)
            let d = axString(e, kAXDescriptionAttribute)
            if !v.isEmpty { texts.append(String(v.prefix(600))) }
            if !d.isEmpty { texts.append(String(d.prefix(200))) }
        }
        for k in axKids(e) {
            collectRowInfo(k, depth: depth + 1, budget: &budget, texts: &texts, buttons: &buttons)
        }
    }

    func fnvHash(_ parts: [String]) -> String {
        var h: UInt64 = 1469598103934665603
        for s in parts {
            for b in s.utf8 {
                h ^= UInt64(b)
                h = h &* 1099511628211
            }
            h ^= 255
            h = h &* 1099511628211
        }
        return String(h, radix: 16)
    }

    // MARK: - UI actions

    func click(_ pt: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(60_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(60_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)!.post(tap: .cghidEventTap)
    }

    func pressKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .hidSystemState)
        let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)!
        d.flags = flags
        d.post(tap: .cghidEventTap)
        usleep(35_000)
        let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)!
        u.flags = flags
        u.post(tap: .cghidEventTap)
        usleep(35_000)
    }

    func typeString(_ s: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        let utf16 = Array(s.utf16)
        for chunk in stride(from: 0, to: utf16.count, by: 12) {
            let slice = Array(utf16[chunk..<min(chunk + 12, utf16.count)])
            let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)!
            slice.withUnsafeBufferPointer { p in
                d.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: p.baseAddress!)
            }
            d.post(tap: .cghidEventTap)
            usleep(15_000)
            let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)!
            slice.withUnsafeBufferPointer { p in
                u.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: p.baseAddress!)
            }
            u.post(tap: .cghidEventTap)
            usleep(15_000)
        }
    }

    func sendContinue(win: AXUIElement) -> Bool {
        guard let ta = findInputTextArea(win), let f = axFrame(ta), f.width > 10, f.height > 5 else { return false }
        // Bring Gemini to the front reliably (cooperative activation can be ignored).
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-a", "Gemini"]
        try? open.run()
        open.waitUntilExit()
        usleep(350_000)
        click(CGPoint(x: f.midX, y: f.midY))
        usleep(180_000)
        pressKey(0, flags: [.maskCommand]) // Cmd+A
        usleep(60_000)
        pressKey(51) // Delete
        usleep(60_000)
        typeString("继续")
        usleep(180_000)
        pressKey(36) // Return
        return true
    }

    // MARK: - Main loop

    func resetState() {
        activeId = nil
        boundTitle = nil
        nudges = 0
        lastNudgeAt = nil
        lastNudgeSig = ""
        lastSig = ""
        lastSigChange = Date()
        exhausted = false
        waitingOnBackground = false
        waitingOnScheduled = false
    }

    func scheduleWaitReason(texts: [String], buttons: [String]) -> String? {
        let lower = texts.joined(separator: "\n").lowercased()
        let needles = [
            "定时任务", "定时轮询", "已排定", "排定", "已排好", "排好", "已安排",
            "定时检查", "定时执行", "等待期间", "周期性任务", "周期任务",
            "scheduled task", "scheduled tasks", "recurring task", "one-time task",
            "one-off task", "poll every", "polling every", "remind me", "reminder"
        ]
        if let n = needles.first(where: { lower.contains($0) }) {
            return "\(n) in transcript"
        }
        // Scheduled-task chip buttons in the transcript look like
        // “轮询 Phase 2e 进度一、2026年12月22日” or include recurrence labels.
        let zhDate = try? NSRegularExpression(pattern: "、\\s*\\d{4}年\\d{1,2}月\\d{1,2}日")
        let enDate = try? NSRegularExpression(
            pattern: "\\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\\s+\\d{1,2},\\s*20\\d{2}\\b",
            options: [.caseInsensitive])
        for b in buttons {
            let range = NSRange(b.startIndex..<b.endIndex, in: b)
            if zhDate?.firstMatch(in: b, range: range) != nil || enDate?.firstMatch(in: b, range: range) != nil {
                return "scheduled task chip: \(b.prefix(80))"
            }
            let lb = b.lowercased()
            if lb.contains("一次性") || lb.contains("每小时") || lb.contains("每天")
                || lb.contains("每周") || lb.contains("每月") || lb.contains("recurring")
                || lb.contains("one-time") || lb.contains("scheduled") {
                return "scheduled task label: \(b.prefix(80))"
            }
        }
        return nil
    }

    func tick() {
        guard let st = readState(), st.enabled else {
            if activeId != nil {
                log("goal stopped")
                resetState()
            }
            return
        }
        guard let (win, title) = mainWindow() else { return }

        if activeId != st.id {
            resetState()
            activeId = st.id
            boundTitle = title
            log("goal enabled id=\(st.id ?? "?") conversation=\"\(title)\"")
            return
        }

        // Only supervise the conversation where the goal was enabled.
        if let bt = boundTitle, bt != title {
            // A brand-new conversation's placeholder title may be replaced by an auto title.
            if bt == "新对话" && title != "新对话" {
                boundTitle = title
                log("goal rebound to auto title \"\(title)\"")
            } else {
                return
            }
        }
        if boundTitle == nil { boundTitle = title }

        let rows = findTranscriptRows(win) ?? []
        let scanRows = Array(rows.suffix(6))
        var texts: [String] = []
        var buttons: [String] = []
        var waitTexts: [String] = []
        var waitButtons: [String] = []
        let recentStart = max(0, scanRows.count - 3)
        for (idx, r) in scanRows.enumerated() {
            var rowTexts: [String] = []
            var rowButtons: [String] = []
            var budget = 600
            collectRowInfo(r, budget: &budget, texts: &rowTexts, buttons: &rowButtons)
            waitTexts.append(contentsOf: rowTexts)
            waitButtons.append(contentsOf: rowButtons)
            if idx >= recentStart {
                texts.append(contentsOf: rowTexts)
                buttons.append(contentsOf: rowButtons)
            }
        }
        let sig = fnvHash(texts + buttons)
        if sig != lastSig {
            lastSig = sig
            lastSigChange = Date()
        }

        let busyButton = findBusyButton(win)
        let busyText = texts.contains(where: { $0.contains("正在深入思考") || $0.contains("正在思考") || $0.contains("正在生成") })
        let busy = busyButton || busyText
        if busy {
            lastSigChange = Date()
            return
        }

        let hasAllow = buttons.contains(where: { Autoclicker.allowLabels[$0] != nil })
        let hasDeny = buttons.contains(where: { Autoclicker.denyLabels.contains($0) })
        if hasAllow && hasDeny {
            // A permission card is pending; the embedded auto-clicker handles it first.
            return
        }

        // Gemini may still be waiting on a Local Shell job (e.g. sleep/poll/upload).
        if helperHasActiveJobs() {
            lastSigChange = Date()
            return
        }
        // Or it may have left a background timer/wait loop running in its own pgroup.
        let bgWaits = helperActiveBackgroundWaits()
        if !bgWaits.isEmpty {
            if !waitingOnBackground {
                waitingOnBackground = true
                log("waiting for background process: \(bgWaits[0])")
            }
            lastSigChange = Date()
            return
        }
        waitingOnBackground = false

        // Gemini itself may be waiting on native Scheduled tasks / polling reminders.
        if let reason = scheduleWaitReason(texts: waitTexts, buttons: waitButtons) {
            if !waitingOnScheduled {
                waitingOnScheduled = true
                log("waiting for scheduled/polling task: \(reason)")
            }
            lastSigChange = Date()
            return
        }
        if waitingOnScheduled {
            waitingOnScheduled = false
            log("scheduled/polling wait cleared")
        }

        let now = Date()
        if let ln = lastNudgeAt {
            let since = now.timeIntervalSince(ln)
            if since < minNudgeGap { return }
            if sig == lastNudgeSig && since < retryGap { return }
        }
        if now.timeIntervalSince(lastSigChange) < idleStableSeconds { return }
        if nudges >= maxNudges {
            if !exhausted {
                exhausted = true
                log("max auto-continues (\(maxNudges)) reached; waiting for goal stop/re-enable")
            }
            return
        }
        if sendContinue(win: win) {
            nudges += 1
            lastNudgeAt = Date()
            lastNudgeSig = sig
            lastSigChange = Date()
            log("auto-continue #\(nudges) sent in \"\(title)\"")
        }
    }

    func run() {
        while true {
            autoreleasepool { tick() }
            usleep(2_000_000)
        }
    }
}

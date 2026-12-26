import AppKit
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit
import Foundation

// SATFinderDriver — A small GUI app used ONLY to drive real Finder UI interactions via Accessibility
// (drag-and-drop, Quick Look, keyboard shortcuts, context menus) and capture screenshots after user
// explicitly grants Accessibility and Screen Recording permission in macOS System Settings.
//
// Protocol:
//   - On launch requests Accessibility & Screen Recording permission prompts and creates status file.
//   - Polls /tmp/sat-finder-driver/cmd.json for JSON command objects. Writes /tmp/sat-finder-driver/result_<id>.json.
// Commands supported:
//   {"id":"screenshot","path":"/tmp/shot.png"}
//   {"id":"open_finder","path":"/Volumes/Samsung Galaxy A25","bounds":[x,y,w,h]}
//   {"id":"open_local","path":"/tmp/finder_src","bounds":[x,y,w,h]}
//   {"id":"activate_finder"}
//   {"id":"click","x":123,"y":456,"clicks":1}
//   {"id":"drag","from":[x,y],"to":[x,y],"durationMs":900}
//   {"id":"key","keyCode":49,"flags":["cmd","shift"]}  (keyCode 49 = space for Quick Look)
//   {"id":"find_text","text":"file.txt","maxDepth":8}  -> returns AX element frame centers matching label/value/title
//   {"id":"click_text","text":"Replace","double":false}
//   {"id":"frontmost"} -> returns frontmost app name + window titles

let workDir = "/tmp/sat-finder-driver"
try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
let statusPath = workDir + "/status.json"

func writeJSON(_ path: String, _ obj: Any) {
    if JSONSerialization.isValidJSONObject(obj), let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

func axValueAttr(_ elem: AXUIElement, _ attr: String) -> Any? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &val)
    return err == .success ? val : nil
}

func axFrame(_ elem: AXUIElement) -> NSRect? {
    guard let posVal = axValueAttr(elem, kAXPositionAttribute) else { return nil }
    guard let sizeVal = axValueAttr(elem, kAXSizeAttribute) else { return nil }
    var pos = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(posVal as! AXValue, .cgPoint, &pos)
    AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
    return NSRect(origin: pos, size: size)
}

func collectMatches(_ elem: AXUIElement, target: String, depth: Int, maxDepth: Int, out: inout [[String: Any]]) {
    if depth > maxDepth || out.count > 80 { return }
    var labels: [String] = []
    for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
        if let s = axValueAttr(elem, attr) as? String { labels.append(s) }
    }
    let match = labels.contains { $0.localizedCaseInsensitiveCompare(target) == .orderedSame || $0.localizedCaseInsensitiveContains(target) }
    if match, let rect = axFrame(elem) {
        let role = (axValueAttr(elem, kAXRoleAttribute) as? String) ?? ""
        out.append([
            "text": labels.first ?? target,
            "role": role,
            "x": rect.origin.x,
            "y": rect.origin.y,
            "w": rect.size.width,
            "h": rect.size.height,
            "cx": rect.origin.x + rect.size.width / 2,
            "cy": rect.origin.y + rect.size.height / 2
        ])
    }
    if let children = axValueAttr(elem, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children { collectMatches(c, target: target, depth: depth + 1, maxDepth: maxDepth, out: &out) }
    }
}

func pressKey(_ keyCode: CGKeyCode, flags: [String]) {
    let src = CGEventSource(stateID: .hidSystemState)
    var mask = CGEventFlags(rawValue: 0)
    for f in flags {
        switch f.lowercased() {
        case "cmd": mask.insert(.maskCommand)
        case "shift": mask.insert(.maskShift)
        case "alt", "option": mask.insert(.maskAlternate)
        case "ctrl": mask.insert(.maskControl)
        default: break
        }
    }
    let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
    down?.flags = mask
    let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
    up?.flags = mask
    down?.post(tap: .cghidEventTap)
    usleep(40_000)
    up?.post(tap: .cghidEventTap)
}

func typeString(_ text: String) {
    let src = CGEventSource(stateID: .hidSystemState)
    for ch in text.utf16 {
        let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
        var buf = [UniChar(ch)]
        down?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &buf)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

func clickAt(x: CGFloat, y: CGFloat, double: Bool) {
    let pt = CGPoint(x: x, y: y)
    let src = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(50_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    if double {
        usleep(80_000)
        let d1 = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
        d1?.setIntegerValueField(.mouseEventClickState, value: 2)
        d1?.post(tap: .cghidEventTap)
        let d2 = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
        d2?.setIntegerValueField(.mouseEventClickState, value: 2)
        d2?.post(tap: .cghidEventTap)
    }
}

func drag(from f: [CGFloat], to t: [CGFloat], durationMs: Int) {
    let src = CGEventSource(stateID: .hidSystemState)
    let p0 = CGPoint(x: f[0], y: f[1])
    let p1 = CGPoint(x: t[0], y: t[1])
    CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p0, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(180_000)
    let steps = 32
    let total = Double(max(durationMs, 400)) / 1000.0
    for i in 1...steps {
        let frac = CGFloat(i) / CGFloat(steps)
        let pt = CGPoint(x: p0.x + (p1.x - p0.x) * frac, y: p0.y + (p1.y - p0.y) * frac)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: total / Double(steps))
    }
    usleep(180_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p1, mouseButton: .left)?.post(tap: .cghidEventTap)
}

func takeScreenshot(to path: String) -> Bool {
    let sem = DispatchSemaphore(value: 0)
    let okBox = NSClassFromString("NSObject") as Any
    _ = okBox
    final class Flag: @unchecked Sendable { var value = false }
    let flag = Flag()
    Task.detached(priority: .userInitiated) {
        defer { sem.signal() }
        do {
            let content = try await SCShareableContent.current
            guard let display = content.displays.first else { return }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.captureResolution = .best
            cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let rep = NSBitmapImageRep(cgImage: img)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                flag.value = true
            }
        } catch {
            // Fallback to screencapture binary
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", path]
            try? p.run()
            p.waitUntilExit()
            flag.value = (p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path))
        }
    }
    _ = sem.wait(timeout: .now() + 15)
    return flag.value
}

func findFinderWindows() -> [AXUIElement] {
    var found: [AXUIElement] = []
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
            found.append(contentsOf: wins)
        }
    }
    return found
}

func handleCommand(_ cmd: [String: Any]) -> [String: Any] {
    let id = cmd["id"] as? String ?? UUID().uuidString
    let action = cmd["action"] as? String ?? ""
    var resp: [String: Any] = ["id": id, "ok": true, "action": action]

    switch action {
    case "status":
        resp["axTrusted"] = AXIsProcessTrusted()
        resp["screenCapture"] = CGPreflightScreenCaptureAccess()
    case "request_permissions":
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        let scr = CGRequestScreenCaptureAccess()
        resp["axTrusted"] = trusted
        resp["screenCapture"] = scr
    case "screenshot":
        let path = cmd["path"] as? String ?? (workDir + "/screen.png")
        let ok = takeScreenshot(to: path)
        resp["ok"] = ok
        resp["path"] = path
    case "open_finder":
        if let path = cmd["path"] as? String {
            let url = URL(fileURLWithPath: path)
            NSWorkspace.shared.open(url)
            Thread.sleep(forTimeInterval: 1.5)
            if let b = cmd["bounds"] as? [Double], b.count == 4 {
                for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
                    let ax = AXUIElementCreateApplication(app.processIdentifier)
                    if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                        for w in wins {
                            var pos = CGPoint(x: b[0], y: b[1])
                            var sz = CGSize(width: b[2], height: b[3])
                            if let pv = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
                            if let sv = AXValueCreate(.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
                        }
                    }
                }
            }
        }
    case "set_view_icon":
        // Cmd+1 = Icon view in Finder
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
            app.activate(options: .activateIgnoringOtherApps)
        }
        Thread.sleep(forTimeInterval: 0.6)
        pressKey(18, flags: ["cmd"]) // keyCode 18 = '1'
    case "activate_finder":
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
            app.activate(options: .activateIgnoringOtherApps)
        }
        Thread.sleep(forTimeInterval: 0.5)
    case "click":
        if let x = (cmd["x"] as? NSNumber)?.doubleValue, let y = (cmd["y"] as? NSNumber)?.doubleValue {
            clickAt(x: CGFloat(x), y: CGFloat(y), double: (cmd["double"] as? Bool) ?? false)
            resp["clicked"] = [x, y]
        }
    case "right_click":
        if let x = (cmd["x"] as? NSNumber)?.doubleValue, let y = (cmd["y"] as? NSNumber)?.doubleValue {
            let pt = CGPoint(x: x, y: y)
            let src = CGEventSource(stateID: .hidSystemState)
            CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right)?.post(tap: .cghidEventTap)
            usleep(40_000)
            CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right)?.post(tap: .cghidEventTap)
        }
    case "drag":
        if let f = cmd["from"] as? [CGFloat], let t = cmd["to"] as? [CGFloat], f.count == 2, t.count == 2 {
            let dur = (cmd["durationMs"] as? Int) ?? 900
            drag(from: f, to: t, durationMs: dur)
            resp["drag"] = ["from": f, "to": t]
        }
    case "key":
        if let kc = (cmd["keyCode"] as? NSNumber)?.intValue {
            pressKey(CGKeyCode(kc), flags: (cmd["flags"] as? [String]) ?? [])
        }
    case "type":
        if let t = cmd["text"] as? String { typeString(t) }
    case "find_text":
        let target = cmd["text"] as? String ?? ""
        let maxDepth = (cmd["maxDepth"] as? Int) ?? 10
        var matches: [[String: Any]] = []
        let pid = cmd["pid"] as? Int32
        let targetApps = pid != nil ? NSWorkspace.shared.runningApplications.filter { $0.processIdentifier == pid! } : [NSWorkspace.shared.frontmostApplication].compactMap { $0 }
        for app in targetApps {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            collectMatches(ax, target: target, depth: 0, maxDepth: maxDepth, out: &matches)
        }
        resp["matches"] = matches
    case "click_text":
        let target = cmd["text"] as? String ?? ""
        var matches: [[String: Any]] = []
        let pid = cmd["pid"] as? Int32
        let targetApps = pid != nil ? NSWorkspace.shared.runningApplications.filter { $0.processIdentifier == pid! } : [NSWorkspace.shared.frontmostApplication].compactMap { $0 }
        for app in targetApps {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            collectMatches(ax, target: target, depth: 0, maxDepth: 14, out: &matches)
        }
        // Prefer buttons or static texts with exact match
        let exact = matches.first { ($0["text"] as? String)?.localizedCaseInsensitiveCompare(target) == .orderedSame } ?? matches.first
        if let m = exact, let cx = m["cx"] as? CGFloat, let cy = m["cy"] as? CGFloat {
            clickAt(x: cx, y: cy, double: (cmd["double"] as? Bool) ?? false)
            resp["clicked"] = m
        } else {
            resp["ok"] = false
            resp["matches"] = matches
        }
    case "frontmost":
        resp["frontmost"] = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
        resp["frontmostPid"] = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        resp["finderWindows"] = findFinderWindows().count
    case "list_windows":
        var list: [[String: Any]] = []
        for app in NSWorkspace.shared.runningApplications {
            if app.localizedName == "Finder" || (cmd["all"] as? Bool == true) {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        var entry: [String: Any] = [
                            "app": app.localizedName ?? "",
                            "pid": app.processIdentifier,
                            "title": (axValueAttr(w, kAXTitleAttribute) as? String) ?? ""
                        ]
                        if let f = axFrame(w) {
                            entry["x"] = f.origin.x; entry["y"] = f.origin.y
                            entry["w"] = f.size.width; entry["h"] = f.size.height
                        }
                        list.append(entry)
                    }
                }
            }
        }
        resp["windows"] = list
    case "terminate_self":
        writeJSON(workDir + "/result_\(id).json", resp)
        exit(0)
    default:
        resp["ok"] = false
        resp["error"] = "Unknown action \(action)"
    }
    return resp
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        writeJSON(statusPath, [
            "running": true,
            "axTrusted": AXIsProcessTrusted(),
            "screenCapture": CGPreflightScreenCaptureAccess(),
            "pid": ProcessInfo.processInfo.processIdentifier
        ])

        // Auto-prompt permission once at start
        _ = handleCommand(["id": "init-perm", "action": "request_permissions"])

        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            let cmdPath = workDir + "/cmd.json"
            guard FileManager.default.fileExists(atPath: cmdPath) else { return }
            let tmp = workDir + "/cmd_working_\(UUID().uuidString).json"
            do {
                try FileManager.default.moveItem(atPath: cmdPath, toPath: tmp)
                if let data = try? Data(contentsOf: URL(fileURLWithPath: tmp)),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let resp = handleCommand(obj)
                    let id = resp["id"] as? String ?? "unknown"
                    writeJSON(workDir + "/result_\(id).json", resp)
                    writeJSON(statusPath, ["running": true, "axTrusted": AXIsProcessTrusted(), "screenCapture": CGPreflightScreenCaptureAccess()])
                }
                try? FileManager.default.removeItem(atPath: tmp)
            } catch { }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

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

func collectRoleElements(_ elem: AXUIElement, roleFilter: String, depth: Int, maxDepth: Int, out: inout [[String: Any]]) {
    if depth > maxDepth { return }
    let role = (axValueAttr(elem, kAXRoleAttribute) as? String) ?? ""
    if role == roleFilter, let rect = axFrame(elem) {
        let t = (axValueAttr(elem, kAXValueAttribute) as? String) ?? (axValueAttr(elem, kAXTitleAttribute) as? String) ?? ""
        if !t.isEmpty {
            out.append(["x": rect.origin.x, "y": rect.origin.y, "text": t])
        }
    }
    if let children = axValueAttr(elem, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children { collectRoleElements(c, roleFilter: roleFilter, depth: depth + 1, maxDepth: maxDepth, out: &out) }
    }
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
    let src = CGEventSource(stateID: .combinedSessionState)
    var mods: [(CGKeyCode, CGEventFlags)] = []
    for f in flags {
        switch f.lowercased() {
        case "cmd": mods.append((55, .maskCommand))
        case "shift": mods.append((56, .maskShift))
        case "alt", "option": mods.append((58, .maskAlternate))
        case "ctrl": mods.append((59, .maskControl))
        default: break
        }
    }
    // Press modifiers in order
    var currentMask = CGEventFlags(rawValue: 0)
    for (mk, mf) in mods {
        currentMask.insert(mf)
        let md = CGEvent(keyboardEventSource: src, virtualKey: mk, keyDown: true)
        md?.flags = currentMask
        md?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
    let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
    down?.flags = currentMask
    down?.post(tap: .cghidEventTap)
    usleep(35_000)
    let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
    up?.flags = currentMask
    up?.post(tap: .cghidEventTap)
    // Release modifiers in reverse order so HID modifier state is fully cleared
    for (mk, mf) in mods.reversed() {
        currentMask.remove(mf)
        let mu = CGEvent(keyboardEventSource: src, virtualKey: mk, keyDown: false)
        mu?.flags = currentMask
        mu?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

func typeString(_ text: String) {
    let src = CGEventSource(stateID: .hidSystemState)
    for ch in text.utf16 {
        let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
        var buf = [UniChar(ch)]
        down?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &buf)
        down?.flags = []
        let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
        up?.flags = []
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

func listSCWindows() -> [[String: Any]] {
    let sem = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var list: [[String: Any]] = [] }
    let box = Box()
    Task.detached(priority: .userInitiated) {
        defer { sem.signal() }
        if let content = try? await SCShareableContent.current {
            for w in content.windows {
                box.list.append([
                    "windowID": Int(w.windowID),
                    "owner": w.owningApplication?.applicationName ?? "",
                    "bundleID": w.owningApplication?.bundleIdentifier ?? "",
                    "title": w.title ?? "",
                    "x": w.frame.origin.x, "y": w.frame.origin.y,
                    "w": w.frame.size.width, "h": w.frame.size.height,
                    "layer": w.windowLayer
                ])
            }
        }
    }
    _ = sem.wait(timeout: .now() + 10)
    return box.list
}

func takeWindowScreenshot(to path: String, windowID: Int?, appName: String?, titleContains: String?) -> [String: Any] {
    let sem = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var ok = false; var info = "" }
    let box = Box()
    Task.detached(priority: .userInitiated) {
        defer { sem.signal() }
        do {
            let content = try await SCShareableContent.current
            let target = content.windows.first { w in
                if let wid = windowID { return Int(w.windowID) == wid }
                let owner = w.owningApplication?.applicationName ?? ""
                if let an = appName, owner.localizedCaseInsensitiveCompare(an) != .orderedSame { return false }
                if let tc = titleContains, !(w.title ?? "").localizedCaseInsensitiveContains(tc) { return false }
                return appName != nil
            }
            guard let win = target else { box.info = "window not found"; return }
            let filter = SCContentFilter(desktopIndependentWindow: win)
            let cfg = SCStreamConfiguration()
            cfg.captureResolution = .best
            let scale = CGFloat(filter.pointPixelScale)
            cfg.width = Int((filter.contentRect.size.width * scale).rounded())
            cfg.height = Int((filter.contentRect.size.height * scale).rounded())
            cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let rep = NSBitmapImageRep(cgImage: img)
            if let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: path), options: .atomic)
                box.ok = true
                box.info = "\(win.owningApplication?.applicationName ?? "") / \(win.title ?? "") [\(img.width)x\(img.height)]"
            }
        } catch {
            box.info = "\(error.localizedDescription)"
        }
    }
    _ = sem.wait(timeout: .now() + 15)
    return ["ok": box.ok, "info": box.info, "path": path]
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


func findAncestorRow(_ elem: AXUIElement) -> AXUIElement? {
    var cur: AXUIElement? = elem
    for _ in 0..<8 {
        guard let c = cur else { return nil }
        let r = (axValueAttr(c, kAXRoleAttribute) as? String) ?? ""
        if r == "AXRow" || r == "AXCell" || r == "AXButton" || r == "AXImage" {
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(c, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue {
                return c
            }
        }
        cur = axValueAttr(c, kAXParentAttribute) as! AXUIElement?
    }
    return nil
}

func selectItem(text: String, pid: Int32?, inWindowTitle: String?) -> [String: Any] {
    var matches: [[String: Any]] = []
    let apps: [NSRunningApplication] = {
        if let pid = pid { return NSWorkspace.shared.runningApplications.filter { $0.processIdentifier == pid } }
        return [NSWorkspace.shared.frontmostApplication].compactMap { $0 }
    }()
    var targetFrameCenter: (CGFloat, CGFloat)? = nil
    var setOK = false
    var selectedRole = ""

    for app in apps {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        // If window title specified, restrict search to that window
        var roots: [AXUIElement] = [ax]
        if let wt = inWindowTitle, let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
            roots = wins.filter { (axValueAttr($0, kAXTitleAttribute) as? String) == wt }
        }
        for root in roots {
            var all: [[String: Any]] = []
            collectRawElements(root, depth: 0, maxDepth: 16, out: &all)
            for item in all {
                guard let el = item["element"] else { continue }
                let axEl = unsafeDowncast(el as AnyObject, to: AXUIElement.self)
                let vals = [
                    axValueAttr(axEl, kAXTitleAttribute) as? String,
                    axValueAttr(axEl, kAXValueAttribute) as? String,
                    axValueAttr(axEl, kAXDescriptionAttribute) as? String
                ].compactMap { $0 }
                if vals.contains(where: { $0 == text || $0.localizedCaseInsensitiveCompare(text) == .orderedSame }) {
                    // Exclude menu items offscreen
                    if let f = axFrame(axEl), f.size.width > 0 {
                        targetFrameCenter = (f.origin.x + f.size.width/2, f.origin.y + f.size.height/2)
                        if let row = findAncestorRow(axEl) {
                            let err = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                            selectedRole = (axValueAttr(row, kAXRoleAttribute) as? String) ?? ""
                            setOK = (err == .success)
                            if setOK {
                                AXUIElementSetAttributeValue(row, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                            }
                        } else {
                            let err = AXUIElementSetAttributeValue(axEl, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                            selectedRole = (axValueAttr(axEl, kAXRoleAttribute) as? String) ?? ""
                            setOK = (err == .success)
                        }
                        break
                    }
                }
            }
            if setOK { break }
        }
        if setOK { break }
    }
    return ["ok": setOK, "role": selectedRole, "center": targetFrameCenter.map { [$0.0, $0.1] } ?? NSNull()]
}

func collectRawElements(_ elem: AXUIElement, depth: Int, maxDepth: Int, out: inout [[String: Any]]) {
    if depth > maxDepth { return }
    out.append(["element": elem])
    if let children = axValueAttr(elem, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children { collectRawElements(c, depth: depth + 1, maxDepth: maxDepth, out: &out) }
    }
}

func pressMenu(menuPath: [String], pid: Int32?) -> [String: Any] {
    guard let first = menuPath.first else { return ["ok": false, "error": "Empty menu path"] }
    var targetApps: [NSRunningApplication]
    if let pid = pid { targetApps = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier == pid } }
    else { targetApps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == "Finder" } }
    guard let app = targetApps.first else { return ["ok": false, "error": "Target app not running"] }
    app.activate(options: .activateIgnoringOtherApps)
    Thread.sleep(forTimeInterval: 0.3)
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    guard let menubar = axValueAttr(ax, kAXMenuBarAttribute) else { return ["ok": false, "error": "No AXMenuBar"] }
    guard let topItems = axValueAttr(menubar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] else { return ["ok": false, "error": "No menubar children"] }

    func pressTop(_ elems: [AXUIElement]) -> AXUIElement? {
        for e in elems {
            if let t = axValueAttr(e, kAXTitleAttribute) as? String, t.localizedCaseInsensitiveCompare(first) == .orderedSame {
                return e
            }
        }
        return nil
    }
    guard let topMenu = pressTop(topItems) else { return ["ok": false, "error": "Menu not found: \(first)"] }
    // Open menu
    AXUIElementPerformAction(topMenu, kAXPressAction as CFString)
    Thread.sleep(forTimeInterval: 0.4)

    var curContainer: AXUIElement? = topMenu
    for (idx, segment) in menuPath.enumerated() {
        if idx == 0 { continue }
        guard let parent = curContainer else { return ["ok": false, "error": "Nil parent menu"] }
        var menus = axValueAttr(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
        // Sometimes submenu list is nested under child menu element
        var searchRoots = menus
        for m in menus {
            if (axValueAttr(m, kAXRoleAttribute) as? String) == "AXMenu" { searchRoots.append(m) }
        }
        var foundItem: AXUIElement? = nil
        for m in menus {
            if let children = axValueAttr(m, kAXChildrenAttribute) as? [AXUIElement] {
                for c in children {
                    if let t = axValueAttr(c, kAXTitleAttribute) as? String {
                        let cleanSeg = segment.replacingOccurrences(of: "...", with: "")
                        if t == segment || t == cleanSeg || t.hasPrefix(cleanSeg) || t.hasPrefix(segment) {
                            foundItem = c
                            break
                        }
                    }
                }
            }
        }
        if foundItem == nil {
            // Try pressing child AXMenu's items directly
            for m in menus {
                if (axValueAttr(m, kAXRoleAttribute) as? String) == "AXMenu" {
                    if let cs = axValueAttr(m, kAXChildrenAttribute) as? [AXUIElement] {
                        for c in cs {
                            if let t = axValueAttr(c, kAXTitleAttribute) as? String, t.contains(segment.replacingOccurrences(of: "...", with: "")) {
                                foundItem = c; break
                            }
                        }
                    }
                }
            }
        }
        guard let item = foundItem else { return ["ok": false, "error": "Menu item not found: \(segment)"] }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        Thread.sleep(forTimeInterval: 0.4)
        // For submenu, item's child AXMenu becomes next container
        if let cs = axValueAttr(item, kAXChildrenAttribute) as? [AXUIElement], let nextMenu = cs.first {
            curContainer = nextMenu
        }
    }
    return ["ok": true, "pressed": menuPath.joined(separator: " > ")]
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
    case "list_sc_windows":
        resp["windows"] = listSCWindows()
    case "window_screenshot":
        let path = cmd["path"] as? String ?? (workDir + "/window.png")
        let r = takeWindowScreenshot(to: path, windowID: cmd["windowID"] as? Int, appName: cmd["appName"] as? String, titleContains: cmd["titleContains"] as? String)
        resp["ok"] = r["ok"] as? Bool ?? false
        resp["info"] = r["info"] as? String ?? ""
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
                            if let pv = AXValueCreate(AXValueType.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
                            if let sv = AXValueCreate(AXValueType.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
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
    case "move_window":
        if let title = cmd["title"] as? String, let b = cmd["bounds"] as? [Double], b.count == 4 {
            var moved = 0
            for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        if let t = axValueAttr(w, kAXTitleAttribute) as? String, t == title {
                            var pos = CGPoint(x: b[0], y: b[1])
                            var sz = CGSize(width: b[2], height: b[3])
                            if let pv = AXValueCreate(AXValueType.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
                            if let sv = AXValueCreate(AXValueType.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
                            moved += 1
                        }
                    }
                }
            }
            resp["moved"] = moved
        }
    case "focus_window":
        if let title = cmd["title"] as? String {
            for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
                app.activate(options: .activateIgnoringOtherApps)
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        if let t = axValueAttr(w, kAXTitleAttribute) as? String, t == title {
                            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                        }
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
    case "close_window":
        if let title = cmd["title"] as? String {
            for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        if let t = axValueAttr(w, kAXTitleAttribute) as? String, t == title {
                            if let closeBtn = axValueAttr(w, kAXCloseButtonAttribute) {
                                AXUIElementPerformAction(closeBtn as! AXUIElement, kAXPressAction as CFString)
                            }
                        }
                    }
                }
            }
        }
    case "activate_finder":
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
            app.activate(options: .activateIgnoringOtherApps)
        }
        Thread.sleep(forTimeInterval: 0.5)
    case "press_ax":
        let target = cmd["text"] as? String ?? ""
        let roleWanted = cmd["role"] as? String
        let pid = cmd["pid"] as? Int32
        let apps = pid != nil ? NSWorkspace.shared.runningApplications.filter { $0.processIdentifier == pid! } : [NSWorkspace.shared.frontmostApplication].compactMap { $0 }
        var found = false
        outerPress: for app in apps {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            var all: [[String: Any]] = []
            collectRawElements(ax, depth: 0, maxDepth: 16, out: &all)
            for item in all {
                guard let elObj = item["element"] else { continue }
                let el = unsafeDowncast(elObj as AnyObject, to: AXUIElement.self)
                let role = (axValueAttr(el, kAXRoleAttribute) as? String) ?? ""
                if let rw = roleWanted, role != rw { continue }
                var labels: [String] = []
                for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                    if let s = axValueAttr(el, attr) as? String, !s.isEmpty { labels.append(s) }
                    else if let a = axValueAttr(el, attr) as? NSAttributedString, !a.string.isEmpty { labels.append(a.string) }
                }
                if labels.contains(where: { $0 == target || $0.localizedCaseInsensitiveCompare(target) == .orderedSame }) {
                    let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
                    resp["pressed"] = labels.first ?? target
                    resp["axError"] = Int(err.rawValue)
                    found = (err == .success)
                    break outerPress
                }
            }
        }
        resp["ok"] = found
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
    case "list_sidebar":
        var labels: [String] = []
        let wins = findFinderWindows()
        for w in wins {
            if let t = axValueAttr(w, kAXTitleAttribute) as? String, !t.isEmpty {
                var subtree: [[String: Any]] = []
                collectRoleElements(w, roleFilter: "AXStaticText", depth: 0, maxDepth: 18, out: &subtree)
                // Sidebar scroll areas are typically positioned near left edge of window (within 230pt of window x)
                if let wf = axFrame(w) {
                    for el in subtree {
                        if let x = el["x"] as? CGFloat, let y = el["y"] as? CGFloat,
                           let text = el["text"] as? String,
                           x >= wf.origin.x - 2 && x <= wf.origin.x + 220 && y > wf.origin.y + 55 {
                            if !labels.contains(text) { labels.append(text) }
                        }
                    }
                }
            }
        }
        resp["sidebarLabels"] = labels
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
    case "menu":
        let path = (cmd["path"] as? [String]) ?? []
        let res = pressMenu(menuPath: path, pid: cmd["pid"] as? Int32)
        for (k, v) in res { resp[k] = v }
    case "select_item":
        let text = cmd["text"] as? String ?? ""
        let r = selectItem(text: text, pid: cmd["pid"] as? Int32, inWindowTitle: cmd["windowTitle"] as? String)
        for (k, v) in r { resp[k] = v }
    case "close_non_browser_windows":
        // Close Quick Look panels, floating windows, dialogs/sheets on Finder
        var closed = 0
        let pids: [Int32] = {
            if let p = cmd["pid"] as? Int32 { return [p] }
            return NSWorkspace.shared.runningApplications.filter { $0.localizedName == "Finder" || $0.localizedName == "Quick Look" }.map { $0.processIdentifier }
        }()
        for p in pids {
            let ax = AXUIElementCreateApplication(p)
            if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                for w in wins {
                    let t = (axValueAttr(w, kAXTitleAttribute) as? String) ?? ""
                    let subrole = (axValueAttr(w, kAXSubroleAttribute) as? String) ?? ""
                    let role = (axValueAttr(w, kAXRoleAttribute) as? String) ?? ""
                    let shouldClose = (role == "AXWindow" || role == "AXDrawer") && (t == "" || subrole != "AXStandardWindow")
                    if shouldClose, let btn = axValueAttr(w, kAXCloseButtonAttribute) {
                        AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                        closed += 1
                    }
                }
            }
        }
        resp["closed"] = closed
    case "scroll_sidebar_to":
        // Scroll the vertical scrollbar inside Finder sidebar to given fraction (0..1)
        let targetVal = (cmd["value"] as? Double) ?? 0.0
        for w in findFinderWindows() {
            if let t = axValueAttr(w, kAXTitleAttribute) as? String, !t.isEmpty {
                var scrollbars: [[String: Any]] = []
                collectRoleElements(w, roleFilter: "AXScrollBar", depth: 0, maxDepth: 14, out: &scrollbars)
                if let wf = axFrame(w) {
                    for sb in scrollbars {
                        if let x = sb["x"] as? CGFloat, x <= wf.origin.x + 220 {
                            // Find the scrollbar AXUIElement by matching position via traversal
                            var raws: [[String: Any]] = []
                            collectRawElements(w, depth: 0, maxDepth: 14, out: &raws)
                            for r in raws {
                                if let rawEl = r["element"], (axValueAttr(unsafeDowncast(rawEl as AnyObject, to: AXUIElement.self), kAXRoleAttribute) as? String) == "AXScrollBar" {
                                    let axEl = unsafeDowncast(rawEl as AnyObject, to: AXUIElement.self)
                                    if let f = axFrame(axEl), f.origin.x <= wf.origin.x + 220, f.size.height > 100 {
                                        AXUIElementSetAttributeValue(axEl, kAXValueAttribute as CFString, NSNumber(value: targetVal))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    case "move_app_window":
        if let appName = cmd["appName"] as? String, let b = cmd["bounds"] as? [Double], b.count == 4 {
            for app in NSWorkspace.shared.runningApplications where app.localizedName == appName {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        var pos = CGPoint(x: b[0], y: b[1])
                        var sz = CGSize(width: b[2], height: b[3])
                        if let pv = AXValueCreate(AXValueType.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
                        if let sv = AXValueCreate(AXValueType.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
                    }
                }
            }
        }
    case "minimize_app":
        if let name = cmd["name"] as? String {
            for app in NSWorkspace.shared.runningApplications where app.localizedName == name {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins { AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue) }
                }
            }
        }
    case "close_window_fuzzy":
        if let substr = cmd["titleContains"] as? String {
            for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.apple.finder" {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                if let wins = axValueAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        let t = (axValueAttr(w, kAXTitleAttribute) as? String) ?? ""
                        if t.contains(substr), let btn = axValueAttr(w, kAXCloseButtonAttribute) {
                            AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                        }
                    }
                }
            }
        }
    case "activate_app":
        if let name = cmd["name"] as? String {
            for app in NSWorkspace.shared.runningApplications where app.localizedName == name || app.bundleIdentifier == name {
                app.activate(options: .activateIgnoringOtherApps)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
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

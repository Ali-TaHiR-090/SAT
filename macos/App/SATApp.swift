import SwiftUI
import AppKit
import SATCore

extension Notification.Name {
    static let satOpenMainWindow = Notification.Name("app.sat.openMainWindow")
    static let satOpenTransfersWindow = Notification.Name("app.sat.openTransfersWindow")
}

@main
struct SATApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppViewModel()

    var body: some Scene {
        WindowGroup("SAT", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 680, minHeight: 520)
        }
        .defaultSize(width: 860, height: 640)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("Quit SAT (Unmount)") {
                    model.quitApplication()
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }

        Window("SAT Transfers", id: "transfers") {
            TransferManagerView()
                .environmentObject(model)
                .frame(minWidth: 720, minHeight: 440)
        }

        Settings {
            ScrollView {
                SettingsFormView()
                    .padding(20)
            }
            .environmentObject(model)
            .frame(width: 540, height: 540)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let showMainDistributedName = "app.sat.showMainDistributed"
    private var isQuitting = false
    private var localObservers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.sat.macos")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            // Tell the already-running instance to show its main window (works even from .accessory background mode),
            // then terminate this extra instance immediately.
            isQuitting = true
            DistributedNotificationCenter.default().post(
                name: Notification.Name(AppDelegate.showMainDistributedName),
                object: nil,
                userInfo: nil
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NSApp.terminate(nil)
            }
            return
        }

        // Distributed notification lets a fresh Launchpad / Spotlight / `open -a SAT` launch wake us from hidden background.
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppDelegate.showMainDistributedName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showMainWindow()
        }

        let nc = NotificationCenter.default
        localObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self, !self.isQuitting, let w = note.object as? NSWindow else { return }
            if w.level == .normal, w.styleMask.contains(.titled), !(w is NSPanel) {
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                    self.writeRuntimeState()
                }
            }
        })
        localObservers.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.hideDockIfNoVisibleWindows()
            }
        })
        writeRuntimeState()

        #if DEBUG
        if CommandLine.arguments.contains("--selftest-close-keeps-running") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self = self else { return }
                for w in NSApp.windows where w.isVisible && w.level == .normal && w.styleMask.contains(.titled) {
                    w.close()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.writeRuntimeState()
                }
            }
        }
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Never quit or unmount just because the window was closed — hide Dock icon and keep serving.
        DispatchQueue.main.async { [weak self] in
            self?.hideDockIfNoVisibleWindows()
        }
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            for w in NSApp.windows where w.canBecomeMain {
                w.makeKeyAndOrderFront(nil)
                break
            }
            writeRuntimeState()
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> Bool {
        isQuitting = true
        writeRuntimeState()
        return true // NSApplication.willTerminateNotification in AppViewModel performs clean unmount
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open SAT Window", action: #selector(dockOpenMain), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let bgItem = NSMenuItem(title: "Close Window & Run in Background (Keep Mounted)", action: #selector(dockHideToBackground), keyEquivalent: "")
        bgItem.target = self
        menu.addItem(bgItem)
        menu.addItem(.separator())
        // AppKit appends the standard Quit item automatically below.
        return menu
    }

    @objc private func dockOpenMain() {
        showMainWindow()
    }

    @objc private func dockHideToBackground() {
        for w in NSApp.windows where w.isVisible && w.level == .normal && w.styleMask.contains(.titled) && !(w is NSPanel) {
            w.close() // NSWindow close never unmounts — unmount happens only on process termination
        }
        hideDockIfNoVisibleWindows()
    }

    private func showMainWindow() {
        guard !isQuitting else { return }
        NSApp.setActivationPolicy(.regular) // Show Dock icon while user is interacting with window
        NotificationCenter.default.post(name: .satOpenMainWindow, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        writeRuntimeState()
    }

    private func hideDockIfNoVisibleWindows() {
        guard !isQuitting else { return }
        let hasVisibleWindows = NSApp.windows.contains { w in
            w.isVisible && w.level == .normal && w.styleMask.contains(.titled) && !(w is NSPanel)
        }
        if !hasVisibleWindows, NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory) // Removes SAT icon from the Dock while SAT stays running
        }
        writeRuntimeState()
    }

    private func writeRuntimeState() {
        guard !isQuitting else { return }
        let ap: NSApplication.ActivationPolicy = NSApp.activationPolicy()
        let policy = ap == .regular ? "regular" : (ap == .accessory ? "accessory" : "prohibited")
        let visibleCount = NSApp.windows.filter { $0.isVisible && $0.level == .normal }.count
        let info: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "activationPolicy": policy,
            "isQuitting": isQuitting,
            "visibleWindows": visibleCount,
            "timestamp": Int(Date().timeIntervalSince1970)
        ]
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("SAT", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: info) {
            try? data.write(to: dir.appendingPathComponent("runtime-state.json"), options: .atomic)
        }
    }
}

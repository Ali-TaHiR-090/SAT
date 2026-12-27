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
                Button("Quit SAT") {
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
    func applicationDidFinishLaunching(_ notification: Notification) {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.sat.macos")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            others.first?.activate(options: .activateIgnoringOtherApps)
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false // Keep background auto-mount alive when window closed (even with menu bar icon hidden)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NotificationCenter.default.post(name: .satOpenMainWindow, object: nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            for w in NSApp.windows where w.canBecomeMain {
                w.makeKeyAndOrderFront(nil)
                break
            }
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> Bool {
        return true
    }
}

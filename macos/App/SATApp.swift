import SwiftUI
import SATCore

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

        MenuBarExtra("SAT", systemImage: "externaldrive.connected.to.line.below") {
            MenuBarMenuContent()
                .environmentObject(model)
        }
        .menuBarExtraStyle(.menu)

        Window("SAT Transfers", id: "transfers") {
            TransferManagerView()
                .environmentObject(model)
                .frame(minWidth: 720, minHeight: 440)
        }

        Settings {
            SettingsFormView()
                .environmentObject(model)
                .frame(width: 520, height: 440)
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
        return false // Keep menu bar / background auto-mount alive when window closed
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> Bool {
        return true
    }
}

struct MenuBarMenuContent: View {
    @EnvironmentObject var model: AppViewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let mountedCount = model.discoveredDevices.filter { model.isMounted($0.installId) }.count
        Text(mountedCount > 0 ? "SAT: \(mountedCount) drive(s) mounted" : "SAT: Idle")
        Divider()

        ForEach(model.discoveredDevices) { device in
            if model.isMounted(device.installId) {
                Button("Open \(device.displayName) in Finder") {
                    model.openVolumeInFinder(device.installId)
                }
                Button("Unmount \(device.displayName)") {
                    model.unmountDevice(device.installId)
                }
            } else if model.pairedDevice(forInstallId: device.installId) != nil {
                Button("Mount \(device.displayName)") {
                    model.mountFromUI(installId: device.installId)
                }
            } else {
                Button("Pair \(device.displayName)…") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    model.startPairing(device: device)
                }
            }
        }

        if model.discoveredDevices.isEmpty {
            Text("No Android devices found on Wi-Fi")
        }

        Divider()
        Button("Open SAT") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Transfers…") {
            openWindow(id: "transfers")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Settings…") {
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit SAT") {
            model.quitApplication()
        }
    }
}

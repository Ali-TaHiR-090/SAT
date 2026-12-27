import AppKit
import SATCore

/// Native AppKit status item controller. Uses NSStatusBar directly (not SwiftUI MenuBarExtra)
/// so hiding/showing the menu bar icon never mutates SwiftUI's scene graph at runtime.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private weak var model: AppViewModel?

    init(model: AppViewModel) {
        self.model = model
        super.init()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                let img = NSImage(systemSymbolName: "externaldrive.connected.to.line.below", accessibilityDescription: "SAT")
                img?.isTemplate = true
                item.button?.image = img
                item.button?.toolTip = "SAT — Simple As That"
                let menu = NSMenu()
                menu.delegate = self
                item.menu = menu
                statusItem = item
            }
            statusItem?.isVisible = true
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    var isVisibleInMenuBar: Bool { statusItem?.isVisible == true && statusItem?.button != nil }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let model = model else { return }
        menu.removeAllItems()

        let mountedCount = model.discoveredDevices.filter { model.isMounted($0.installId) }.count
        let header = NSMenuItem(title: mountedCount > 0 ? "SAT: \(mountedCount) drive(s) mounted" : "SAT: Idle", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        for device in model.discoveredDevices {
            if model.isMounted(device.installId) {
                menu.addItem(makeItem("Open \(device.displayName) in Finder", #selector(openVolumeInFinder(_:)), represented: device.installId))
                menu.addItem(makeItem("Unmount \(device.displayName)", #selector(unmountDevice(_:)), represented: device.installId))
            } else if model.pairedDevice(forInstallId: device.installId) != nil {
                menu.addItem(makeItem("Mount \(device.displayName)", #selector(mountDevice(_:)), represented: device.installId))
            } else {
                menu.addItem(makeItem("Pair \(device.displayName)…", #selector(pairDevice(_:)), represented: device.installId))
            }
        }
        if model.discoveredDevices.isEmpty {
            let empty = NSMenuItem(title: "No Android devices found on Wi-Fi", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("Open SAT", #selector(openMain), key: "0"))
        menu.addItem(makeItem("Transfers…", #selector(openTransfers)))
        menu.addItem(makeItem("Settings…", #selector(openSettings), key: ","))
        menu.addItem(.separator())

        let iconToggle = makeItem("Show SAT icon in menu bar", #selector(toggleMenuBarIcon))
        iconToggle.state = model.showMenuBarIcon ? .on : .off
        menu.addItem(iconToggle)

        menu.addItem(.separator())
        menu.addItem(makeItem("Quit SAT", #selector(quitSAT), key: "q"))
    }

    private func makeItem(_ title: String, _ sel: Selector, key: String = "", represented: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        item.target = self
        if let represented = represented { item.representedObject = represented }
        return item
    }

    @objc private func openVolumeInFinder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model?.openVolumeInFinder(id)
    }

    @objc private func unmountDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model?.unmountDevice(id)
    }

    @objc private func mountDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model?.mountFromUI(installId: id)
    }

    @objc private func pairDevice(_ sender: NSMenuItem) {
        guard let model = model, let id = sender.representedObject as? String,
              let device = model.discoveredDevices.first(where: { $0.installId == id }) else { return }
        NotificationCenter.default.post(name: .satOpenMainWindow, object: nil)
        model.startPairing(device: device)
    }

    @objc private func openMain() {
        NotificationCenter.default.post(name: .satOpenMainWindow, object: nil)
    }

    @objc private func openTransfers() {
        NotificationCenter.default.post(name: .satOpenTransfersWindow, object: nil)
    }

    @objc private func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }

    @objc private func toggleMenuBarIcon() {
        model?.showMenuBarIcon.toggle()
    }

    @objc private func quitSAT() {
        model?.quitApplication()
    }
}

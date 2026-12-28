import SwiftUI
import AppKit
import SATCore

struct ContentView: View {
    @EnvironmentObject var model: AppViewModel
    @Environment(\.openWindow) private var openWindow
    @State private var selectedTab: String = "devices"

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedTab) {
                Label("Devices", systemImage: "smartphone")
                    .tag("devices")
                Label("Transfers", systemImage: "arrow.up.arrow.down")
                    .tag("transfers")
                Label("Settings", systemImage: "gearshape")
                    .tag("settings")
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 220)
        } detail: {
            switch selectedTab {
            case "transfers":
                TransferManagerView()
                    .environmentObject(model)
            case "settings":
                ScrollView {
                    SettingsFormView()
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            default:
                DevicesView()
                    .environmentObject(model)
            }
        }
        .sheet(item: $model.pairingSheet) { sheet in
            PairingSheetView(sheet: sheet)
                .environmentObject(model)
        }
        .onReceive(NotificationCenter.default.publisher(for: .satOpenMainWindow)) { _ in
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .satOpenTransfersWindow)) { _ in
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "transfers")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

struct DevicesView: View {
    @EnvironmentObject var model: AppViewModel

    private var rememberedOffline: [PairedDevice] {
        model.pairedDevices.filter { p in !model.discoveredDevices.contains { $0.installId == p.installId } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SAT")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                        Text("Simple As That — Wireless Drive for Mac")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Transfers") {
                        model.statusBanner = "Open the Transfers tab in the sidebar for transfer management."
                    }
                    .hidden()
                }

                if let banner = model.statusBanner {
                    HStack {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(banner)
                            .font(.callout)
                            .textSelection(.enabled)
                        Spacer()
                        Button("Dismiss") { model.statusBanner = nil }
                            .buttonStyle(.borderless)
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.1))
                    .cornerRadius(8)
                }

                GroupBox {
                    HStack {
                        Label("Nearby Android Devices", systemImage: "bonjour")
                            .font(.headline)
                        Spacer()
                        Text(model.discoveredDevices.isEmpty ? "Searching via Bonjour…" : "\(model.discoveredDevices.count) found on Wi-Fi")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if model.discoveredDevices.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Make sure SAT is running on your Android phone on the same Wi-Fi network.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text("If a macOS Local Network permission prompt appears, click Allow so SAT can use Bonjour.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(model.discoveredDevices) { device in
                            DiscoveredDeviceCard(device: device)
                                .environmentObject(model)
                            if device.id != model.discoveredDevices.last?.id { Divider() }
                        }
                    }
                }
                .padding(4)

                if !rememberedOffline.isEmpty {
                    GroupBox(label: Text("Remembered Devices (Not on Wi-Fi Right Now)").font(.headline)) {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(rememberedOffline) { p in
                                HStack {
                                    Image(systemName: "smartphone")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(p.displayName).font(.body.bold())
                                        Text("Last connected: \(p.lastConnectedMs > 0 ? Date(timeIntervalSince1970: TimeInterval(p.lastConnectedMs / 1000)).formatted() : "never")")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Toggle("Auto-mount", isOn: Binding(
                                        get: { p.autoMount },
                                        set: { model.updatePairedSettings(installId: p.installId, autoMount: $0) }
                                    ))
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    Button("Forget") { model.forgetDevice(installId: p.installId) }
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .padding(4)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Automatically mount trusted paired devices when they appear on Wi-Fi", isOn: $model.globalAutoMount)
                        Toggle("Automatically reconnect to trusted paired devices", isOn: $model.globalAutoReconnect)
                        Text("Only devices you explicitly paired and confirmed on both screens are trusted. Auto-mount never trusts unknown devices.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(4)
            }
            .padding(20)
        }
        .navigationTitle("SAT Devices")
    }
}

struct DiscoveredDeviceCard: View {
    @EnvironmentObject var model: AppViewModel
    let device: DiscoveredDevice
    @State private var showAdvancedToggles = false

    var body: some View {
        let paired = model.pairedDevice(forInstallId: device.installId)
        let state = model.stateFor(installId: device.installId)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: paired != nil ? "smartphone" : "smartphone.badge.plus")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32)

                VStack(alignment: .leading, spacing: 3) {
                    Text(device.displayName)
                        .font(.headline)
                    Text("\(device.modelId)  ·  \(statusLabel(paired: paired, state: state))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                statusBadge(paired: paired, state: state)
            }

            if case .mounted = state, let bps = model.deviceRates[device.installId], bps > 1024 {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(String(format: "Active I/O: %.2f MB/s", bps / (1024 * 1024)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let count = model.activeMountTransfers[device.installId], count > 0 {
                        Text("(\(count) file op(s))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                if paired == nil {
                    Button("Pair…") {
                        model.startPairing(device: device)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    if model.isMounted(device.installId) {
                        Button("Open in Finder") {
                            model.openVolumeInFinder(device.installId)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Unmount") {
                            model.unmountDevice(device.installId)
                        }
                    } else {
                        Button("Connect & Mount") {
                            model.mountFromUI(installId: device.installId)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button("Send Files to Download…") {
                        pickAndUpload(deviceInstallId: device.installId)
                    }

                    Button("Forget", role: .destructive) {
                        model.forgetDevice(installId: device.installId)
                    }
                }
            }

            if let p = paired {
                HStack(spacing: 16) {
                    Toggle("Auto-connect", isOn: Binding(
                        get: { p.autoConnect },
                        set: { model.updatePairedSettings(installId: device.installId, autoConnect: $0) }
                    ))
                    .toggleStyle(.checkbox)
                    Toggle("Auto-mount", isOn: Binding(
                        get: { p.autoMount },
                        set: { model.updatePairedSettings(installId: device.installId, autoMount: $0) }
                    ))
                    .toggleStyle(.checkbox)
                    Toggle("Confirm before auto-mount", isOn: Binding(
                        get: { p.confirmBeforeMount },
                        set: { model.updatePairedSettings(installId: device.installId, confirmBeforeMount: $0) }
                    ))
                    .toggleStyle(.checkbox)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
    }

    private func statusLabel(paired: PairedDevice?, state: DeviceConnectionState) -> String {
        if paired == nil { return "Discovered on Wi-Fi (unpaired)" }
        return "Paired  ·  \(state.label)"
    }

    @ViewBuilder
    private func statusBadge(paired: PairedDevice?, state: DeviceConnectionState) -> some View {
        if model.isMounted(device.installId) {
            Label("Mounted", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption.bold())
        } else if paired != nil {
            Text("Paired")
                .font(.caption.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.15))
                .cornerRadius(6)
        } else {
            Text("New device")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func pickAndUpload(deviceInstallId: String) {
        let panel = NSOpenPanel()
        panel.title = "Choose files to upload to Android"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK {
            model.transferManager.enqueueUploads(
                localURLs: panel.urls,
                deviceInstallId: deviceInstallId,
                remoteDirectory: "/Download"
            )
            model.statusBanner = "Upload queued — see the Transfers tab for progress."
        }
    }
}

struct PairingSheetView: View {
    @EnvironmentObject var model: AppViewModel
    let sheet: PairingSheetModel

    var body: some View {
        VStack(spacing: 18) {
            Text("Pair with \(sheet.device.displayName)")
                .font(.title2.bold())

            Text("Verification Code")
                .font(.headline)
                .foregroundStyle(.secondary)

            Text(sheet.sas)
                .font(.system(size: 52, weight: .bold, design: .monospaced))
                .tracking(6)
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(12)

            Text(sheet.stageMessage)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)

            if let err = sheet.errorText {
                Text(err)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            if sheet.isBusy {
                ProgressView()
                    .controlSize(.small)
            }

            HStack(spacing: 12) {
                Button("Cancel") {
                    model.cancelPairing()
                }
                .keyboardShortcut(.cancelAction)

                if !sheet.isBusy && sheet.sas != "------" {
                    Button(sheet.errorText != nil ? "Try Again" : "Codes Match — Continue") {
                        if sheet.errorText != nil {
                            model.startPairing(device: sheet.device)
                        } else {
                            model.confirmPairingOnMac()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else if sheet.sas == "------" && sheet.errorText != nil {
                    Button("Retry") {
                        model.startPairing(device: sheet.device)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(28)
        .frame(width: 500)
    }
}

struct TransferManagerView: View {
    @EnvironmentObject var model: AppViewModel
    @State private var selectedDeviceId: String = ""
    @State private var remoteDownloadPath: String = "/Download"
    @State private var showDownloadSheet = false
    @State private var manualDownloadPathsText: String = ""

    var body: some View {
        let tm = model.transferManager
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transfer Manager")
                        .font(.title2.bold())
                    Text("Verified resumable transfers with SHA-256 integrity. Finder copies also stream directly via the mounted volume.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh Devices") {
                    if selectedDeviceId.isEmpty { selectedDeviceId = firstPairedId() }
                }
                .hidden()
            }

            HStack {
                Picker("Device:", selection: $selectedDeviceId) {
                    Text("Select paired device…").tag("")
                    ForEach(model.pairedDevices) { p in
                        Text(p.displayName + (model.discoveredDevice(forInstallId: p.installId) != nil ? " (online)" : " (offline)"))
                            .tag(p.installId)
                    }
                }
                .frame(maxWidth: 320)
                .onAppear {
                    if selectedDeviceId.isEmpty { selectedDeviceId = firstPairedId() }
                }

                Button("Upload Files…") {
                    guard !selectedDeviceId.isEmpty else { model.statusBanner = "Pair a device first."; return }
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK {
                        tm.enqueueUploads(localURLs: panel.urls, deviceInstallId: selectedDeviceId, remoteDirectory: "/Download")
                    }
                }
                .buttonStyle(.borderedProminent)

                Button("Download Remote Paths…") {
                    guard !selectedDeviceId.isEmpty else { return }
                    showDownloadSheet = true
                }

                Spacer()

                Picker("Conflict:", selection: Binding(
                    get: { tm.defaultConflictPolicy },
                    set: { tm.defaultConflictPolicy = $0 }
                )) {
                    ForEach(ConflictPolicy.allCases, id: \.self) { p in
                        Text(p.label).tag(p)
                    }
                }
                .frame(maxWidth: 220)

                Button("Clear Completed") { tm.clearCompleted() }
            }

            Divider()

            if tm.items.isEmpty {
                Spacer()
                HStack {
                    Spacer()
                    Text("No transfers in queue. Finder copies work directly on the mounted volume, or queue verified transfers above.")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Spacer()
            } else {
                List(tm.items) { item in
                    TransferRowView(item: item)
                }
            }
        }
        .padding(16)
        .sheet(isPresented: $showDownloadSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Download files from phone").font(.headline)
                Text("Enter phone paths one per line (for example /DCIM/Camera/IMG_0001.jpg). Downloads go to ~/Downloads and are verified with SHA-256.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $manualDownloadPathsText)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 120)
                    .border(Color.gray.opacity(0.3))
                HStack {
                    Spacer()
                    Button("Cancel") { showDownloadSheet = false }
                    Button("Start Download") {
                        let lines = manualDownloadPathsText
                            .split(separator: "\n")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        let dest = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
                        tm.enqueueDownloads(remotePaths: lines, deviceInstallId: selectedDeviceId, localDirectory: dest)
                        manualDownloadPathsText = ""
                        showDownloadSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 520)
        }
    }

    private func firstPairedId() -> String {
        model.pairedDevices.first(where: { model.discoveredDevice(forInstallId: $0.installId) != nil })?.installId
            ?? model.pairedDevices.first?.installId ?? ""
    }
}

struct TransferRowView: View {
    @EnvironmentObject var model: AppViewModel
    let item: TransferItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.direction.rawValue)
                    .font(.caption.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(item.direction == .upload ? Color.blue.opacity(0.15) : Color.green.opacity(0.15))
                    .cornerRadius(4)
                Text(item.sourceDescription)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "arrow.right")
                    .font(.caption)
                Text(item.destinationDescription)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
            }

            ProgressView(value: item.progressFraction)
                .progressViewStyle(.linear)

            HStack {
                Text("\(item.progressPercent)%  ·  \(formatBytes(item.bytesDone)) / \(formatBytes(item.fileSize))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if item.status == .active {
                    Text("\(item.speedString)  ·  ETA \(item.etaString)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if !item.status.isTerminal {
                    Button("Cancel") { model.transferManager.cancel(id: item.id) }
                        .font(.caption)
                        .buttonStyle(.borderless)
                } else if item.status != .completed && item.status != .queued {
                    Button("Retry") {
                        if let id = findInstallId(for: item) {
                            model.transferManager.retry(id: item.id, deviceInstallId: id)
                        }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func findInstallId(for item: TransferItem) -> String? {
        model.pairedDevices.first(where: {
            model.discoveredDevice(forInstallId: $0.installId) != nil || model.isMounted($0.installId)
        })?.installId
    }

    private var statusLabel: String { item.status.label }

    private var statusColor: Color {
        switch item.status {
        case .completed: return .green
        case .failed: return .red
        case .canceled: return .orange
        case .skipped: return .secondary
        default: return .accentColor
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 { return String(format: "%.2f GB", b / 1_073_741_824) }
        if b >= 1_048_576 { return String(format: "%.1f MB", b / 1_048_576) }
        if b >= 1024 { return String(format: "%.0f KB", b / 1024) }
        return "\(bytes) B"
    }
}

struct SettingsFormView: View {
    @EnvironmentObject var model: AppViewModel
    @AppStorage("sat.chunkSizeKB") private var chunkSizeKB: Int = 2048
    @AppStorage("sat.poolSize") private var poolSize: Int = 6
    @AppStorage("sat.cacheTtl") private var cacheTtl: Double = 15.0
    @AppStorage("sat.maxConcurrentTransfers") private var maxConcurrent: Int = 3
    @AppStorage("sat.verifySha256") private var verifySha256: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox(label: Text("Connection & Mounting").font(.headline)) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Automatically mount trusted paired devices", isOn: $model.globalAutoMount)
                    Toggle("Automatically reconnect to trusted devices", isOn: $model.globalAutoReconnect)
                    Toggle("Mount at login (launch SAT in background)", isOn: $model.mountAtLogin)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox(label: Text("Performance & Caching").font(.headline)) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Chunk size:")
                        Picker("Chunk size", selection: $chunkSizeKB) {
                            Text("512 KB").tag(512)
                            Text("1 MB").tag(1024)
                            Text("2 MB").tag(2048)
                            Text("4 MB").tag(4096)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    HStack {
                        Text("Connection pool size: \(poolSize)")
                        Slider(value: Binding(get: { Double(poolSize) }, set: { poolSize = Int($0) }), in: 2...16, step: 1)
                    }
                    HStack {
                        Text("Metadata cache TTL: \(cacheTtl, specifier: "%.1f") s")
                        Slider(value: $cacheTtl, in: 0...30, step: 0.5)
                    }
                    HStack {
                        Text("Max concurrent manager transfers: \(maxConcurrent)")
                        Slider(value: Binding(get: { Double(maxConcurrent) }, set: { maxConcurrent = Int($0) }), in: 1...8, step: 1)
                    }
                    Text("Changes to chunk size and pool size apply on next mount.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox(label: Text("Menu Bar").font(.headline)) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Show SAT icon in menu bar", isOn: $model.showMenuBarIcon)
                    Text("Turn this off for a clean menu bar. SAT keeps running in the background and stays available through its Dock icon, Launchpad, or Spotlight — click the Dock icon to reopen this window. Can also be toggled directly from the menu bar dropdown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox(label: Text("Transfer Integrity").font(.headline)) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Verify SHA-256 checksums on Transfer Manager uploads and downloads", isOn: $verifySha256)
                    Text("Interrupted transfers resume from partial files and commit atomically only after verification passes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox(label: Text("About").font(.headline)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SAT — Simple As That  ·  Version 0.2.2")
                    Text("Uses macFUSE's user-space FSKit backend (no kernel extensions, SIP unchanged). Encryption: TLS 1.3 + Ed25519 mutual authentication.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 4)
    }
}

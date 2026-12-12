import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class ShenglinAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var mainWindow: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        if NSApp.isActive { showMainWindow() }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        if mainWindow == nil { showMainWindow() }
    }
    func showMainWindow() {
        model.refreshSources()
        if mainWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 280, y: 160, width: 600, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = L("Shenglin")
            window.minSize = NSSize(width: 540, height: 500)
            window.setFrameAutosaveName("ShenglinMainWindow")
            window.contentView = NSHostingView(rootView: MainPanel(model: model))
            if !window.setFrameUsingName("ShenglinMainWindow") { window.center() }
            mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainWindow()
        return true
    }
}

@main @MainActor struct ShenglinMacApp: App {
    @NSApplicationDelegateAdaptor(ShenglinAppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--browser-native-host") { BrowserNativeHost.run() }
        if CommandLine.arguments.contains("--output-validation") { ApplicationOutputValidation.run() }
        if CommandLine.arguments.contains("--microphone-agent") { MicrophoneAgent.run() }
        if CommandLine.arguments.contains("--microphone-agent-stop") {
            do { try MicrophoneAgentStatus.service.unregister(); exit(0) }
            catch { fputs(L("Could not stop the background microphone service: %@\n", error), stderr); exit(1) }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            QuickPanel(model: delegate.model, showMainWindow: delegate.showMainWindow)
                .frame(width: 340)
                .onAppear { delegate.model.refreshSources() }
        } label: {
            MenuBarStatus(model: delegate.model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsPanel(model: delegate.model)
                .frame(width: 600, height: 650)
            .onAppear { delegate.model.refreshSources() }
        }

        Window(L("Diagnostics"), id: "diagnostics") {
            DiagnosticsPanel(model: delegate.model)
                .frame(minWidth: 540, minHeight: 400)
        }
        .defaultSize(width: 600, height: 550)
    }
}

private struct MenuBarStatus: View {
    @ObservedObject var model: AppModel
    private static let templateIcon: NSImage? = {
        guard let image = Bundle.main.image(forResource: "MenuBarIcon") else { return nil }
        image.isTemplate = true
        return image
    }()

    var body: some View {
        Group {
            if model.iconName == "waveform" || model.iconName == "waveform.circle.fill" {
                if let icon = Self.templateIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 18, height: 18)
                        .overlay(alignment: .bottomTrailing) {
                            if model.inputState.localRecording {
                                Circle().fill(.primary).frame(width: 4, height: 4).offset(x: 2, y: 2)
                            }
                        }
                } else {
                    Image(systemName: model.iconName)
                }
            } else {
                Image(systemName: model.iconName)
            }
        }
        .accessibilityLabel(L("Shenglin: %@", model.coordinationStatus))
    }
}

private struct QuickPanel: View {
    @ObservedObject var model: AppModel
    let showMainWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Shenglin")).font(.headline)
                Spacer()
                Button(L("Open Main Window…"), action: showMainWindow)
            }
            Text(model.coordinationStatus).foregroundStyle(.secondary)
            Divider()
            Toggle(isOn: Binding(get: { model.enabled }, set: model.setEnabled)) {
                Text(L("Auto Coordination")).frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle(isOn: Binding(get: { model.localDuckingEnabled }, set: model.setLocalDuckingEnabled)) {
                Text(L("Local Coordination")).frame(maxWidth: .infinity, alignment: .leading)
            }
                .disabled(!model.enabled)
                .help(L("Keep audio from apps using the microphone and lower other apps. Use the extension to include individual tabs."))
            if let error = model.inputError {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if model.localInputActive {
                Label(L("Recording on this device"), systemImage: "mic.fill")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let microphones = model.sources.filter { $0.microphoneName != nil }
            if !microphones.isEmpty {
                Divider()
                Text(L("Dedicated mic mute")).font(.caption).foregroundStyle(.secondary)
                ForEach(microphones) { source in
                    Toggle(isOn: Binding(get: { source.isMuted }, set: { _ in model.toggleMute(source) })) {
                        Text(source.name).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityLabel(L("Mute %@", source.name))
                    .help(L("Mute or unmute the dedicated microphone for %@", source.name))
                }
            }
            if !model.errorMessage.isEmpty {
                Text(model.errorMessage).font(.caption).foregroundStyle(.red)
            }
            Divider()
            HStack {
                Spacer()
                Button(L("Quit")) { model.quit() }
            }
        }
        .toggleStyle(.switch)
        .padding(16)
    }
}

private struct VolumeTargetControl: View {
    let title: String
    @Binding var value: Double
    let onEditingChanged: (Bool) -> Void
    var relative = false

    private var sliderRange: ClosedRange<Double> { 0...(relative ? 1 : 0.5) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(relative ? L("Keep %@%%", Int((value * 100).rounded())) : "\(Int((value * 100).rounded()))%")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: $value, in: sliderRange, step: 0.05, onEditingChanged: onEditingChanged)
                .labelsHidden()
                .accessibilityLabel(relative ? L("%@ background volume", title) : title)
                .help(relative ? L("Adjust each app relative to its own volume. Keep 25% for a quarter of the original volume, or 100% to leave it unchanged.") : L("Maximum media volume on this device."))
        }
        .frame(maxWidth: .infinity)
    }
}

private struct MainPanel: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: AppModel
    @State private var showingPairing = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { model.enabled }, set: model.setEnabled)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("Auto Coordination")).font(.headline)
                            Text(model.coordinationStatus).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    if let error = model.inputError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red).font(.caption)
                    } else {
                        Label(model.localInputActive ? L("Recording or call detected") : L("No active recordings or calls to coordinate"),
                              systemImage: model.localInputActive ? "mic.fill" : "mic")
                            .foregroundStyle(.secondary)
                            .help(L("Active inputs coordinating across devices: %@. Excluded apps can still trigger local coordination.", model.inputCount))
                    }
                }
                Section {
                    VolumeTargetControl(title: L("When another device records"), value: $model.macTarget,
                                        onEditingChanged: model.macTargetEditChanged, relative: true)
                    Toggle(L("Local Coordination"), isOn: Binding(
                        get: { model.localDuckingEnabled }, set: model.setLocalDuckingEnabled))
                        .toggleStyle(.switch)
                        .help(L("Keep audio from all apps using an input and lower other controllable apps. Browsers require the extension."))
                    if model.localDuckingEnabled {
                        VolumeTargetControl(title: L("When this Mac records"), value: $model.localDuckingTarget,
                                            onEditingChanged: model.localDuckingTargetEditChanged, relative: true)
                    }
                    if let notice = model.outputNotice {
                        Label(notice, systemImage: "info.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(L("Background app volume"))
                } footer: {
                    Text(L("Recording and calling apps keep their volume. Other apps play at a fraction of their usual volume."))
                }
                Section {
                    if model.peerDisplays.isEmpty {
                        Text(L("Add a nearby device to start coordinating volume.")).foregroundStyle(.secondary)
                    }
                    ForEach(model.peerDisplays) { peer in
                        PeerRow(model: model, peer: peer)
                    }
                    Button(L("Add Device…")) {
                        model.beginDeviceDiscovery()
                        showingPairing = true
                    }
                } header: {
                    Text(L("Devices"))
                }
                Section(L("Remote Speaker")) {
                    if #available(macOS 14.2, *) {
                        if model.speakerDriverReady {
                            Text(L("Enable reception and grant access on the other device, then select it in System Settings → Sound → Output."))
                            Button(L("Open Sound Settings")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            Text(model.speakerStatus).foregroundStyle(.secondary)
                        } else {
                            Button(L("Update Shenglin Driver…"), action: model.installDriver).disabled(model.driverInstalling)
                            if !model.driverInstallStatus.isEmpty {
                                Text(model.driverInstallStatus).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(L("Requires macOS 14.2 or later.")).foregroundStyle(.secondary)
                    }
                }
                let microphones = model.sources.filter { $0.microphoneName != nil }
                if !microphones.isEmpty {
                    Section(L("Dedicated Microphone")) {
                        ForEach(microphones) { source in
                            Toggle(isOn: Binding(get: { source.isMuted }, set: { _ in model.toggleMute(source) })) {
                                HStack(spacing: 10) {
                                    ApplicationLabel(source: source)
                                    Spacer(minLength: 8)
                                    Text(model.sourceActivityUnknown ? L("Usage unknown") :
                                         source.microphoneInUse ? L("In use") : L("Idle"))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(L("Mute")).foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.switch)
                            .accessibilityLabel(L("Mute %@", source.name))
                            .help(model.microphoneShortcuts[source.selector]?.title ?? L("Set a shortcut in Settings"))
                        }
                    }
                }
                if !model.errorMessage.isEmpty {
                    Section {
                        Label(model.errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button(L("Settings…")) { openSettings() }
                Button(L("Diagnostics…")) { openWindow(id: "diagnostics") }
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .sheet(isPresented: $showingPairing, onDismiss: model.endDevicePairingPresentation) {
            PairingSheet(model: model)
        }
        .onAppear { showingPairing = model.showPairing || model.macPairCode != nil || model.macPairBrowsing }
        .onChange(of: model.showPairing) { _, visible in
            if visible { showingPairing = true }
        }
    }
}

private struct PeerRow: View {
    @ObservedObject var model: AppModel
    let peer: PeerDisplay
    @State private var confirmingRemoval = false
    @State private var editingAudio = false

    var body: some View {
        DisclosureGroup {
            LabeledContent(L("Connection"), value: peer.link)
            LabeledContent(L("Proximity requirements"), value: peer.spaceAllowed ? L("Met") : L("Not met"))
            if !peer.pending {
                if peer.supportsAudio {
                    Button(L("Direct Audio…")) { editingAudio = true }
                        .sheet(isPresented: $editingAudio) { AudioAddressSheet(model: model, peer: peer) }
                }
                Button(L("Unpair"), role: .destructive) { confirmingRemoval = true }
                    .confirmationDialog(L("Unpair %@?", peer.name), isPresented: $confirmingRemoval) {
                        Button(L("Unpair"), role: .destructive) { model.removePeer(peer.id) }
                        Button(L("Keep Paired"), role: .cancel) {}
                    } message: { Text(L("Coordination will stop for this device only.")) }
            }
            if peer.pending {
                Text(L("Code verified. Coordination will start once the connection is confirmed.")).foregroundStyle(.secondary)
            }
            if let target = model.padPeerDisplays.first(where: { $0.id == peer.id }) {
                if target.targetKnown {
                    VolumeTargetControl(title: L("Device volume limit"), value: Binding(
                        get: { model.padPeerDisplays.first(where: { $0.id == peer.id })?.target ?? target.target },
                        set: { model.setPadTarget(peer.id, value: $0) }),
                        onEditingChanged: { model.padTargetEditChanged(peer.id, $0) })
                } else {
                    LabeledContent(L("Device volume limit"), value: L("Available when connected"))
                }
            } else {
                Text(L("Adjust the volume limit in Shenglin on that device.")).foregroundStyle(.secondary)
            }
        } label: {
            HStack {
                Text(peer.name).lineLimit(2)
                Spacer(minLength: 10)
                Text(peer.summary).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

private struct ApplicationLabel: View {
    let source: SourceCandidate
    @State private var icon: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "app").resizable() }
            }
            .frame(width: 24, height: 24).accessibilityHidden(true)
            Text(source.name).lineLimit(2)
        }
        .onAppear {
            if source.selector.hasPrefix("bundle:"),
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: String(source.selector.dropFirst(7))) {
                icon = NSWorkspace.shared.icon(forFile: url.path)
            }
        }
    }
}

private struct SettingsPanel: View {
    @ObservedObject var model: AppModel
    @State private var showingAppPicker = false
    @State private var addingMicrophone = false
    @State private var showingIPadInstaller = false
    @State private var showingRemoteMicrophone = false

    var body: some View {
        Form {
            Section(L("General")) {
                Toggle(L("Open at login"), isOn: Binding(get: { model.loginEnabled }, set: { model.updateLoginItem($0) }))
                    .disabled(model.loginItemBusy)
                    .help(model.loginItemBusy ? L("Waiting for the login item status") : L("Start Shenglin when you log in to your Mac"))
                Picker(L("Network"), selection: Binding(get: { model.networkScope }, set: model.setNetworkScope)) {
                    Text(L("Same Wi-Fi")).tag(NetworkScope.wifi)
                    Text(L("Same LAN")).tag(NetworkScope.lan)
                }
                Picker(L("Bluetooth requirement"), selection: Binding(get: { model.spaceMode }, set: model.setSpaceMode)) {
                    Text(L("Bluetooth or selected network")).tag(SpaceMode.nearbyOrWiFi)
                    Text(L("Bluetooth and selected network")).tag(SpaceMode.nearbyAndWiFi)
                }
                Text(L("Same Wi-Fi requires both devices to authenticate over Wi-Fi. LAN also allows Ethernet. Strict mode also requires Bluetooth proximity verification."))
                    .font(.caption).foregroundStyle(.secondary)
                if model.macPeerDisplays.contains(where: { $0.platform == .mac }) && model.spaceMode == .nearbyAndWiFi {
                    Text(L("Bluetooth verification between Macs is unavailable. Macs cannot coordinate with each other in strict mode."))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section {
                DisclosureGroup(L("Excluded apps: %@", model.sources.filter(\.isExcluded).count)) {
                    ForEach(model.sources) { source in
                        Toggle(isOn: Binding(get: { source.isExcluded }, set: { _ in model.toggleExclusion(source) })) {
                            HStack {
                                ApplicationLabel(source: source)
                                Spacer()
                                if source.isActive {
                                    Text(L("Recording")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityLabel(L("Exclude %@", source.name))
                        .help(source.selector)
                    }
                }
                HStack {
                    Button(L("Add Exclusion…")) { addingMicrophone = false; showingAppPicker = true }
                    Button(L("Refresh Apps")) { model.refreshSources() }
                }
            } header: {
                Text(L("Excluded Apps"))
            } footer: {
                Text(L("Recording in these apps will not lower volume on other devices. Local coordination still applies."))
            }
            Section {
                if model.virtualMicrophoneAvailable {
                    ForEach(model.sources.filter { $0.microphone != nil }) { source in
                        if let device = source.microphone {
                            MicrophoneConfiguration(model: model, source: source, device: device)
                        }
                    }
                    Button(L("Add App…")) { addingMicrophone = true; showingAppPicker = true }
                    Button(L("Mount Remote Mic…")) { showingRemoteMicrophone = true }
                } else {
                    Button(L("Install Driver…")) { model.installDriver() }.disabled(model.driverInstalling)
                }
                if !model.driverInstallStatus.isEmpty {
                    Text(model.driverInstallStatus).font(.caption).foregroundStyle(.secondary)
                }
                if model.virtualMicrophoneAvailable {
                    DisclosureGroup(L("Driver")) {
                        Text(L("Driver installed")).foregroundStyle(.secondary)
                        Button(L("Reinstall Driver…")) { model.installDriver() }.disabled(model.driverInstalling)
                    }
                }
            } header: {
                Text(L("Dedicated Microphone"))
            } footer: {
                Text(L("Add a microphone for each app you want to mute independently, then select it as the input in that app."))
            }
            if model.virtualMicrophoneAvailable {
                Section(L("Keyboard Shortcuts")) {
                    Toggle(L("Also send the shortcut to the active app"), isOn: Binding(
                        get: { model.sharedShortcutEnabled }, set: model.setSharedShortcutEnabled))
                    if model.sharedShortcutEnabled {
                        if let status = model.sharedShortcutStatus {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                        if !model.sharedShortcutActive && !model.microphoneShortcuts.isEmpty {
                            Button(L("Check Access Again")) { model.retrySharedShortcutAuthorization() }
                        }
                    }
                    if !model.shortcutMessage.isEmpty {
                        Text(model.shortcutMessage).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            Section(L("Browser Coordination")) {
                Button(L("Set Up Browser Extension…"), action: model.installBrowserAdapter)
                Text(L("Open the extension on each tab. Select “Call” before starting Voice, or “Background” for other audio. Select again after reloading a tab."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("iPad Installation")) {
                Button(L("Install on iPad…")) { showingIPadInstaller = true }
            }
            if !model.errorMessage.isEmpty {
                Section {
                    Text(model.errorMessage).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingRemoteMicrophone) {
            RemoteMicrophonePanel(model: model)
        }
        .sheet(isPresented: $showingIPadInstaller) {
            IPadInstallationPanel(model: model.iPadInstallation)
        }
        .fileImporter(isPresented: $showingAppPicker, allowedContentTypes: [.applicationBundle]) { result in
            switch result {
            case .success(let url): model.addApp(url, microphone: addingMicrophone)
            case .failure(let error): model.errorMessage = L("Could not select the app: %@", error.localizedDescription)
            }
        }
        .onDisappear { model.cancelShortcutRecording() }
    }
}

private struct MicrophoneConfiguration: View {
    @ObservedObject var model: AppModel
    let source: SourceCandidate
    let device: DedicatedMicrophone
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            LabeledContent(L("Input"), value: source.microphoneName ?? "")
            LabeledContent(L("Status"), value: model.sourceActivityUnknown ? L("Usage unknown") :
                           source.microphoneInUse ? L("In use") : L("Idle"))
            if source.isExcluded { Text(L("Excluded from cross-device coordination")).foregroundStyle(.secondary) }
            if device.remoteSource != nil {
                Picker(L("Input gain"), selection: Binding(
                    get: { device.inputGain },
                    set: { model.setMicrophoneGain(source.selector, gain: $0) }
                )) {
                    ForEach(MicrophoneGain.values, id: \.self) { gain in
                        Text(gain == 1 ? L("Original (1×)") : L("%@×", Int(gain))).tag(gain)
                    }
                }
            }
            HStack {
                Text(model.microphoneSourceDescription(device)).foregroundStyle(.secondary)
                Spacer()
                if device.remoteSource == nil {
                    Button(L("Change Source…")) { model.changeMicrophoneSource(source) }
                        .disabled(model.sourceActivityUnknown || source.microphoneInUse)
                }
            }
            HStack {
                Text(model.recordingShortcutFor == source.selector ? L("Press a shortcut or Esc to cancel") :
                     L("Shortcut: %@", model.microphoneShortcuts[source.selector]?.title ?? L("Not set")))
                Spacer()
                Button(model.recordingShortcutFor == source.selector ? L("Cancel") : L("Record…")) {
                    if model.recordingShortcutFor == source.selector { model.cancelShortcutRecording() }
                    else { model.recordShortcut(for: source) }
                }
                if model.microphoneShortcuts[source.selector] != nil {
                    Button(L("Clear")) { model.clearShortcut(for: source.selector) }
                }
            }
            if let warning = model.microphoneShortcuts[source.selector]?.systemShortcutWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            Button(L("Remove Dedicated Microphone"), role: .destructive) { model.removeMicrophone(source) }
                .disabled(model.sourceActivityUnknown || source.microphoneInUse)
        } label: {
            ApplicationLabel(source: source)
        }
        .onChange(of: expanded) { _, visible in
            if !visible && model.recordingShortcutFor == source.selector { model.cancelShortcutRecording() }
        }
    }
}

private struct DiagnosticsPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(L("Activity")) {
                    LabeledContent(L("Auto Coordination"), value: model.coordinationStatus)
                    LabeledContent(L("Active inputs coordinating across devices"), value: "\(model.inputCount)")
                    LabeledContent(L("Proximity requirements"), value: model.spaceStatus)
                    LabeledContent(L("Last volume change"), value: model.lastAction)
                    ForEach(model.peerDisplays) { peer in
                        LabeledContent(peer.name, value: "\(peer.link) · \(peer.summary)")
                    }
                    if let error = model.inputError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                Section(L("Audio Coordination")) {
                    LabeledContent(L("Local output"), value: model.outputStatus)
                    LabeledContent(L("Output protection"), value: model.protectedOutputStatus)
                    LabeledContent(L("Browser tabs"), value: model.browserStatus)
                }
                .textSelection(.enabled)
                Section(L("Audio History")) {
                    ForEach(model.sources.filter { $0.microphoneName != nil }) { source in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                ApplicationLabel(source: source)
                                Spacer()
                                Button(L("Mark Event")) { model.markForensics(source) }
                            }
                            Text(model.forensicDescription(for: source.selector)).foregroundStyle(.secondary)
                            if let warning = model.forensicWarning(for: source.selector) {
                                Text(warning).font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                    LabeledContent(L("Diagnostics folder")) {
                        Button(L("Change…")) { model.chooseForensicLocation() }
                    }
                    Picker(L("Storage limit"), selection: Binding(
                        get: { model.forensicLimitGB }, set: model.setForensicLimitGB)) {
                        ForEach([10, 40, 100, 250, 500], id: \.self) { amount in
                            Text("\(amount) GB").tag(amount)
                        }
                    }
                    Text(model.forensicLocation).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(L("Audio stays on this Mac. The oldest recordings are deleted when storage reaches the limit."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.diagnosticMessage.isEmpty || !model.errorMessage.isEmpty {
                    Section {
                        Text(model.diagnosticMessage).foregroundStyle(.secondary)
                        Text(model.errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button(L("Export Diagnostics…")) { model.exportForensics() }
                Text(L("Diagnostics may include private conversations. Review the contents before sharing."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
    }
}

private struct PairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AppModel
    @State private var selectedName: String?
    @State private var initialPeerIDs: Set<String>
    @FocusState private var codeFocused: Bool

    init(model: AppModel) {
        self.model = model
        _initialPeerIDs = State(initialValue: Set(model.peerDisplays.map(\.id)))
    }

    private var completedPeer: PeerDisplay? {
        model.peerDisplays.first { !$0.pending && !initialPeerIDs.contains($0.id) }
    }
    private var pendingPeer: PeerDisplay? {
        model.peerDisplays.first { $0.pending && !initialPeerIDs.contains($0.id) }
    }
    private var code: String {
        (model.pairingAwaitingCode ? model.pairingCodeInput : model.macPairCodeInput)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var validCode: Bool { code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) } }

    private func findDevices() {
        selectedName = nil
        model.beginDeviceDiscovery()
    }
    private func submitCode() {
        guard validCode else { return }
        if model.pairingAwaitingCode { model.submitPairingCode(code) }
        else { model.submitMacPairCode() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Add Device")).font(.title2).fontWeight(.semibold)
            Group {
                if let peer = completedPeer {
                    Label(L("Added %@", peer.name), systemImage: "checkmark.circle.fill")
                        .font(.headline)
                } else if let peer = pendingPeer {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(L("Code verified"), systemImage: "checkmark.circle")
                        Text(L("Waiting for %@ to confirm the connection. You can close this window.", peer.name))
                            .foregroundStyle(.secondary)
                    }
                } else if let code = model.macPairCode {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.localMacName).font(.headline)
                        Text(code).font(.system(size: 34, weight: .medium, design: .monospaced))
                            .textSelection(.enabled)
                        Text(L("Select this device in Shenglin on a device that can search nearby, then enter the code within two minutes."))
                            .foregroundStyle(.secondary)
                        Text(model.macPairStatus).font(.caption).foregroundStyle(.secondary)
                    }
                } else if model.pairingAwaitingCode || model.macPairAwaitingCode {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.pairingAwaitingCode ? model.pairingPadName : selectedName ?? L("Selected device"))
                            .font(.headline)
                        TextField(L("6-digit code on the device"), text: model.pairingAwaitingCode ?
                                  $model.pairingCodeInput : $model.macPairCodeInput)
                            .textFieldStyle(.roundedBorder).focused($codeFocused)
                            .onSubmit(submitCode)
                        Text(model.pairingAwaitingCode ? model.pairingStatus : model.macPairStatus)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if selectedName != nil {
                    VStack(alignment: .leading, spacing: 12) {
                        if (model.pairingActive || model.macPairBrowsing) && model.errorMessage.isEmpty {
                            HStack { ProgressView().controlSize(.small); Text(L("Pairing with %@", selectedName ?? "")) }
                        } else {
                            Label(L("Pairing incomplete"), systemImage: "exclamationmark.circle")
                        }
                        let status = model.showPairing ? model.pairingStatus : model.macPairStatus
                        if status != model.errorMessage {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("Start pairing in Shenglin on the other device, then select it here."))
                            .foregroundStyle(.secondary)
                        if model.nearbyPads.isEmpty && model.nearbyMacs.isEmpty {
                            if model.pairingActive || model.macPairBrowsing {
                                HStack { ProgressView().controlSize(.small); Text(L("Searching for nearby devices…")) }
                            } else {
                                Text(L("Pairing ended. Search again.")).foregroundStyle(.secondary)
                            }
                        } else {
                            ScrollView {
                                VStack(spacing: 8) {
                                    ForEach(model.nearbyPads) { peer in
                                        Button {
                                            selectedName = peer.name
                                            model.choosePad(peer.id)
                                        } label: {
                                            HStack { Text(peer.name); Spacer(); Text(L("Bluetooth")).foregroundStyle(.secondary) }
                                                .frame(maxWidth: .infinity)
                                        }
                                    }
                                    ForEach(model.nearbyMacs) { peer in
                                        Button {
                                            selectedName = peer.name
                                            model.chooseMac(peer.id)
                                        } label: {
                                            HStack { Text(peer.name); Spacer(); Text(L("LAN")).foregroundStyle(.secondary) }
                                                .frame(maxWidth: .infinity)
                                        }
                                    }
                                }.buttonStyle(.bordered)
                            }
                            .frame(maxHeight: 180)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 170, alignment: .topLeading)
            if !model.errorMessage.isEmpty {
                Text(model.errorMessage).font(.caption).foregroundStyle(.red)
            }
            Divider()
            HStack {
                if completedPeer == nil && pendingPeer == nil {
                    if selectedName == nil && model.macPairCode == nil && !model.pairingAwaitingCode && !model.macPairAwaitingCode {
                        Button(L("Show Pairing Code")) { model.offerDevicePairingCode() }
                        Button(L("Search Again"), action: findDevices)
                    } else {
                        Button(L("Back to Search"), action: findDevices)
                    }
                }
                Spacer()
                Button(completedPeer != nil || pendingPeer != nil ? L("Done") : L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if model.pairingAwaitingCode || model.macPairAwaitingCode {
                    Button(L("Verify and Pair"), action: submitCode)
                        .keyboardShortcut(.defaultAction).disabled(!validCode)
                }
            }
        }
        .padding(24).frame(width: 500)
        .onAppear { codeFocused = model.pairingAwaitingCode || model.macPairAwaitingCode }
        .onChange(of: model.pairingAwaitingCode || model.macPairAwaitingCode) { _, awaiting in
            codeFocused = awaiting
        }
    }
}

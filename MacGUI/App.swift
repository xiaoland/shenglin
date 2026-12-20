import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class ShenglinAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var mainWindow: NSWindow?
    private var statusItem: StatusItemController?
    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        statusItem = StatusItemController(model: model) { [weak self] in self?.showMainWindow() }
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
            window.contentView = NSHostingView(rootView: MainPanel(model: model)
                .modifier(InterfaceLanguage { [weak self] in
                    self?.mainWindow?.title = L("Shenglin")
                }))
            if !window.setFrameUsingName("ShenglinMainWindow") { window.center() }
            mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    // The menu bar owns the device links even when no windows are visible.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainWindow()
        return true
    }
}

// Each AppKit host has its own SwiftUI root. Observe the setting inside the
// view hierarchy so native titles also update when a different window changes it.
struct InterfaceLanguage: ViewModifier {
    var didChange: () -> Void = {}

    func body(content: Content) -> some View {
        let language = LanguageSettings.shared.selection
        content.environment(\.locale, language.locale)
            .onChange(of: language) { _, _ in didChange() }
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
        Settings {
            SettingsPanel(model: delegate.model)
                .frame(width: 724, height: 590)
                .modifier(InterfaceLanguage())
                .onAppear { delegate.model.refreshSources() }
        }

        Window(L("Diagnostics"), id: "diagnostics") {
            DiagnosticsPanel(model: delegate.model)
                .frame(minWidth: 540, minHeight: 400)
                .modifier(InterfaceLanguage())
        }
        .defaultSize(width: 600, height: 550)
    }
}

struct VolumeTargetControl: View {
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
            NativeSlider(title: title, value: $value, maximum: sliderRange.upperBound, editing: onEditingChanged)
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
                    HStack {
                        Text(L("My Devices")).font(.title2.weight(.semibold))
                        Spacer()
                        NativeButton(L("Add Device…"), symbol: "plus") {
                            model.beginDeviceDiscovery()
                            showingPairing = true
                        }
                    }
                    if model.peerDisplays.isEmpty {
                        Text(L("Add a device to share audio or lower volume automatically.")).foregroundStyle(.secondary)
                    }
                    ForEach(model.peerDisplays) { peer in
                        PeerRow(model: model, peer: peer)
                    }
                }
                Section {
                    SwitchRow(L("Auto Coordination"), detail: model.coordinationStatus,
                              isOn: Binding(get: { model.enabled }, set: model.setEnabled))
                    if let error = model.inputError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    } else if model.localInputActive {
                        Label(L("Recording or calling on this Mac"), systemImage: "mic.fill").foregroundStyle(.secondary)
                    }
                    if let notice = model.outputNotice {
                        Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                }
                SpeakerSection(model: model)
                let microphones = model.sources.filter { $0.microphoneName != nil }
                if !microphones.isEmpty {
                    Section(L("Mute microphones")) {
                        ForEach(microphones) { source in
                            HStack(spacing: 10) {
                                ApplicationLabel(source: source)
                                Spacer(minLength: 8)
                                Text(model.sourceActivityUnknown ? L("Usage unknown") :
                                     source.microphoneInUse ? L("In use") : L("Idle"))
                                    .font(.callout).foregroundStyle(.secondary)
                                NativeSwitch(L("Mute %@", source.name), isOn: Binding(
                                    get: { source.isMuted }, set: { _ in model.toggleMute(source) })).fixedSize()
                                    .help(model.microphoneShortcuts[source.selector]?.title ?? L("Set a shortcut in Settings"))
                            }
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
                NativeButton(L("Settings…"), symbol: "gearshape") { openSettings() }
                NativeButton(L("Diagnostics…"), symbol: "stethoscope") { openWindow(id: "diagnostics") }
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
    @State private var showingMicrophone = false
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if peer.pending {
                Text(L("Code verified. Coordination will start once the connection is confirmed.")).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 11) {
                    if peer.platform == .ipad {
                        SwitchRow(L("Let this iPad lower volume remotely"), detail: L("When the iPad records, lower background volume here. To lower iPad volume when this Mac records, allow this Mac on the iPad."),
                                  isOn: Binding(get: { peer.acceptsRemote }, set: { model.setRemoteDucking($0, for: peer.id) }))
                    }
                    HStack {
                        if peer.supportsAudio {
                            NativeButton(peer.platform == .ipad ? L("Manual Address…") : L("Direct Audio…")) { editingAudio = true }
                                .sheet(isPresented: $editingAudio) { AudioAddressSheet(model: model, peer: peer) }
                            NativeButton(L("Mount Microphone…")) { showingMicrophone = true }
                                .disabled(!model.virtualMicrophoneAvailable)
                                .help(model.virtualMicrophoneAvailable ? L("Choose an authorized microphone") : L("Install the driver in Audio Devices first"))
                                .sheet(isPresented: $showingMicrophone) {
                                    RemoteMicrophonePanel(model: model, initialPeer: peer.id)
                                }
                        }
                        Spacer()
                        NativeButton(L("Unpair…"), flat: true, destructive: true) { confirmingRemoval = true }
                            .confirmationDialog(L("Unpair %@?", peer.name), isPresented: $confirmingRemoval) {
                                Button(L("Unpair"), role: .destructive) { model.removePeer(peer.id) }
                                Button(L("Keep Paired"), role: .cancel) {}
                            } message: { Text(L("Coordination will stop for this device only.")) }
                    }
                    if let target = model.padPeerDisplays.first(where: { $0.id == peer.id }), target.connected || !peer.direct {
                        if target.targetKnown {
                            VolumeTargetControl(title: L("Device volume limit"), value: Binding(
                                get: { model.padPeerDisplays.first(where: { $0.id == peer.id })?.target ?? target.target },
                                set: { model.setPadTarget(peer.id, value: $0) }),
                                onEditingChanged: { model.padTargetEditChanged(peer.id, $0) })
                        } else {
                            LabeledContent(L("Device volume limit"), value: L("Available when connected"))
                        }
                    } else {
                        Text(L("Adjust the volume limit in Shenglin on that device.")).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 16).padding(.vertical, 6)
            }
        } label: {
            HStack {
                Image(systemName: peer.platform.symbol).font(.title3).frame(width: 24)
                    .foregroundStyle(peer.connected ? Color.teal : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(peer.name).fontWeight(.medium).lineLimit(1)
                    Text(peer.connected ? L("Connected · %@", peer.route) : peer.route)
                        .font(.callout).foregroundStyle(.secondary)
                }.padding(.vertical, 3)
                Spacer(minLength: 10)
                Text(peer.activity(enabled: model.enabled)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

struct ApplicationLabel: View {
    let source: SourceCandidate
    @State private var icon: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: source.microphone?.remoteSource == nil ? "mic" : "mic.and.signal.meter").foregroundStyle(.secondary) }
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

struct MicrophoneConfiguration: View {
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
                HStack {
                    Text(L("Input gain"))
                    Spacer()
                    NativePicker(label: L("Input gain"), options: MicrophoneGain.values,
                                 selection: Binding(get: { device.inputGain }, set: { model.setMicrophoneGain(source.selector, gain: $0) }),
                                 title: { $0 == 1 ? L("Original (1×)") : L("%@×", Int($0)) }).frame(width: 120)
                }
            }
            HStack {
                Text(model.microphoneSourceDescription(device)).foregroundStyle(.secondary)
                Spacer()
                if device.remoteSource == nil {
                    NativeButton(L("Change Input…")) { model.changeMicrophoneSource(source) }
                        .disabled(model.sourceActivityUnknown || source.microphoneInUse)
                }
            }
            HStack {
                Text(model.recordingShortcutFor == source.selector ? L("Press a shortcut or Esc to cancel") :
                     L("Shortcut: %@", model.microphoneShortcuts[source.selector]?.title ?? L("Not set")))
                Spacer()
                NativeButton(model.recordingShortcutFor == source.selector ? L("Cancel") : L("Record…")) {
                    if model.recordingShortcutFor == source.selector { model.cancelShortcutRecording() }
                    else { model.recordShortcut(for: source) }
                }
                if model.microphoneShortcuts[source.selector] != nil {
                    NativeButton(L("Clear")) { model.clearShortcut(for: source.selector) }
                }
            }
            if let warning = model.microphoneShortcuts[source.selector]?.systemShortcutWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            NativeButton(L("Remove Dedicated Microphone"), destructive: true) { model.removeMicrophone(source) }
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
                        LabeledContent(peer.name, value: "\(peer.route) · \(peer.activity(enabled: model.enabled))")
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

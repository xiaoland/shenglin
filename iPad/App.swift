import MediaPlayer
import SwiftUI

struct SystemVolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView { MPVolumeView(frame: .zero) }
    func updateUIView(_ view: MPVolumeView, context: Context) {}
}

@main struct ShenglinPadApp: App {
    @StateObject private var server = BLEServer()

    var body: some Scene {
        WindowGroup {
            MainView(server: server).tint(.teal)
                .environment(\.locale, LanguageSettings.shared.selection.locale)
        }
    }
}

private enum PresentedSheet: String, Identifiable {
    case settings, pairing
    var id: String { rawValue }
}

private struct MainView: View {
    @ObservedObject var server: BLEServer
    @AppStorage("targetVolume") private var targetVolume = 0.0
    @State private var presentedSheet: PresentedSheet?
    @State private var removingPeer: PairedPeerDisplay?
    @State private var confirmPeerRemoval = false

    private var coordinationStatus: (title: String, symbol: String) {
        guard server.enabled else { return (L("Paused"), "pause.circle") }
        guard server.startupIssue == nil else { return (L("Coordination unavailable"), "exclamationmark.circle") }
        guard server.isPaired else { return (L("No devices added"), "link") }
        let available = server.pairedPeerDisplays.filter(\.allowsCoordination).count
        if available > 0 { return (L("Devices ready: %@", available), "checkmark.circle") }
        let title = server.pairedPeerDisplays.contains(where: \.connected) ? L("Waiting for proximity requirements") : L("Waiting for devices to connect")
        return (title, "clock")
    }

    var body: some View {
        let status = coordinationStatus
        NavigationStack {
            Form {
                Section {
                    DeviceSwitch(L("Auto Coordination"), value: Binding(get: { server.enabled }, set: server.setEnabled))
                    Label(status.title, systemImage: status.symbol)
                        .foregroundStyle(.secondary)
                    Label(server.recordingStatus.description, systemImage: "mic")
                        .foregroundStyle(.secondary)
                    if let issue = server.startupIssue?.description ?? server.bluetoothIssue?.description ?? (server.spaceAllowed ? nil : server.wifiIssue) {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    DeviceSwitch(L("Share Built-in Microphone"), value: Binding(get: { server.microphoneEnabled }, set: server.setMicrophoneEnabled))
                    Text(server.microphoneStatus.description).foregroundStyle(.secondary)
                }

                Section {
                    DeviceSwitch(L("Use as Remote Speaker"), value: Binding(get: { server.speakerEnabled }, set: server.setSpeakerEnabled))
                    Text(server.speakerStatus.description).foregroundStyle(.secondary)
                }

                Section {
                    HStack {
                        Text(L("Lower media volume to"))
                        Spacer()
                        Text(targetVolume, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $targetVolume, in: 0...0.5, step: 0.05)
                        .accessibilityLabel(L("Media volume when another device records"))
                        .accessibilityValue(Text(targetVolume, format: .percent.precision(.fractionLength(0))))
                    Button(L("Restore Volume Now"), systemImage: "speaker.wave.2") { server.restoreNow() }
                        .disabled(server.startupIssue != nil)
                } header: {
                    Text(L("When another device records"))
                } footer: {
                    Text(L("Volume can only decrease. Changes apply next time."))
                }

                Section(L("Devices")) {
                    if server.pairingPendingActivation {
                        Button { presentedSheet = .pairing } label: {
                            Label(L("New device waiting to connect"), systemImage: "hourglass")
                        }
                    }
                    ForEach(server.pairedPeerDisplays) { peer in
                        DisclosureGroup {
                            LabeledContent(L("Connection"), value: peer.link)
                            LabeledContent(L("Automatic volume reduction"), value: server.enabled ? peer.space : L("Paused"))
                            if peer.canSendToSpeaker {
                                DeviceSwitch(L("Allow direct connections"), value: Binding(
                                    get: { peer.directControlPort != nil },
                                    set: { server.changeCoordination(peer.id, direct: $0) }))
                                if let port = peer.directControlPort {
                                    Text(L("Device TCP %@ · Stays connected with audio sharing off.", String(port))).foregroundStyle(.secondary)
                                }
                                DeviceSwitch(L("Let this Mac lower volume here remotely"), value: Binding(
                                    get: { peer.remoteDucking },
                                    set: { server.changeCoordination(peer.id, ducking: $0) }))
                            }
                            DeviceSwitch(L("Allow microphone access"), value: Binding(
                                get: { peer.microphoneShared }, set: { server.setMicrophoneShared(peer.id, shared: $0) }))
                            if peer.canSendToSpeaker {
                                DeviceSwitch(L("Allow audio playback"), value: Binding(
                                    get: { peer.speakerShared }, set: { server.setSpeakerShared(peer.id, shared: $0) }))
                                DeviceSwitch(L("Allow cross-network audio"), value: Binding(
                                    get: { peer.directAudioPort != nil }, set: { server.setDirectAudio(peer.id, enabled: $0) }))
                                if let port = peer.directAudioPort {
                                    Text(L("Microphone TCP %@ · Speaker TCP %@. Only enabled features with permission are available.", String(port), String(Int(port) + 1)))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(L("Allow this Mac to connect by IP address or hostname, including over VPN or mobile networks.")).foregroundStyle(.secondary)
                                }
                            }
                            Button(L("Unpair"), role: .destructive) {
                                removingPeer = peer
                                confirmPeerRemoval = true
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(peer.name).foregroundStyle(.primary)
                                Text(server.enabled ? peer.summary : L("%@ · Paused", peer.link))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    if let error = server.peerRemovalError { Text(error).foregroundStyle(.red) }
                    Button(L("Add Device"), systemImage: "plus") { presentedSheet = .pairing }
                }
            }
            .confirmationDialog(L("Unpair %@?", removingPeer?.name ?? L("Device")), isPresented: $confirmPeerRemoval, titleVisibility: .visible) {
                Button(L("Unpair"), role: .destructive) {
                    if let peer = removingPeer { server.removePeer(peer.id) }
                    removingPeer = nil
                }
                Button(L("Keep Paired"), role: .cancel) { removingPeer = nil }
            } message: {
                Text(L("Remove the pairing on this device and revoke access to its microphone and speaker."))
            }
            .navigationTitle(L("Shenglin"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Settings"), systemImage: "gearshape") { presentedSheet = .settings }
                }
            }
            .sheet(item: $presentedSheet) { sheet in
                switch sheet {
                case .settings: SettingsView(server: server)
                case .pairing: PairingView(server: server)
                }
            }
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var server: BLEServer
    @Environment(\.dismiss) private var dismiss
    @Bindable private var language = LanguageSettings.shared
    @State private var deviceNameInput = ""

    private var trimmedName: String { deviceNameInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !trimmedName.isEmpty && trimmedName.count <= 32 && !server.pairingMode && trimmedName != server.deviceName
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(L("Language")) {
                        DeviceMenu(options: AppLanguage.allCases, selection: $language.selection, title: { $0.title })
                    }
                }
                Section {
                    TextField(L("Device name"), text: $deviceNameInput)
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                        .onSubmit(saveName)
                        .disabled(server.pairingMode)
                    Button(L("Save Name"), action: saveName).disabled(!canSave)
                } header: {
                    Text(L("Device name"))
                } footer: {
                    if server.pairingMode {
                        Text(L("You cannot rename this device while pairing."))
                    } else if trimmedName.isEmpty || trimmedName.count > 32 {
                        Text(L("Enter 1–32 characters.")).foregroundStyle(.red)
                    }
                }
                Section {
                    LabeledContent(L("Requirement")) {
                        DeviceMenu(options: [.bluetoothOnly, .networkOnly, .nearbyOrWiFi, .nearbyAndWiFi],
                                   selection: Binding(get: { server.spaceMode }, set: server.setSpaceMode), title: { $0.title })
                    }
                    if server.spaceMode != .bluetoothOnly {
                        LabeledContent(L("Network")) {
                            DeviceMenu(options: NetworkScope.allCases,
                                       selection: Binding(get: { server.networkScope }, set: server.setNetworkScope),
                                       title: { $0 == .wifi ? L("Wi-Fi on both devices") : L("LAN including Ethernet") })
                        }
                    }
                } header: {
                    Text(L("Nearby devices"))
                } footer: {
                    Text(L("Only verified local connections count. Set remote access separately for each device."))
                }
                Section {
                    NavigationLink(L("Activity Details")) { DiagnosticsView(server: server) }
                }
            }
            .navigationTitle(L("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("Done")) { dismiss() } }
            }
            .onAppear { deviceNameInput = server.deviceName }
        }
    }

    private func saveName() {
        guard canSave else { return }
        server.setDeviceName(deviceNameInput)
        deviceNameInput = server.deviceName
    }
}

private struct PairingView: View {
    @ObservedObject var server: BLEServer
    @Environment(\.dismiss) private var dismiss
    @State private var completed = false
    @State private var codeInput = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(L("This device"), value: server.deviceName)
                    if let code = server.shortCode {
                        Text(code)
                            .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                            .tracking(6)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                            .accessibilityLabel(L("Pairing code %@", code))
                            .textSelection(.enabled)
                    }
                } footer: {
                    if server.shortCode != nil {
                        Text(L("Add “%@” in Shenglin on the other device and enter this code within two minutes.", server.deviceName))
                    }
                }
                Section(L("Connection method")) {
                    Button(L("Show Code on LAN")) { server.beginWiFiPairing() }
                    Button(L("Pair with a Mac via Bluetooth")) { server.beginPairing() }
                    Button(L("Find Devices and Enter Code")) { server.browseWiFiPairing() }
                    ForEach(server.nearbyPairingPeers) { peer in
                        Button(peer.name) { server.chooseWiFiPeer(peer.id) }
                    }
                    if server.awaitingWiFiCode {
                        TextField(L("6-digit code from the other device"), text: $codeInput)
                            .keyboardType(.numberPad)
                        Button(L("Verify and Add")) { server.submitWiFiCode(codeInput); codeInput = "" }
                            .disabled(codeInput.count != 6)
                    }
                }.disabled(!server.enabled || server.pairingPendingActivation)
                Section {
                    HStack {
                        if server.pairingPendingActivation { ProgressView() }
                        else if completed { Image(systemName: "checkmark.circle") }
                        Text(server.pairingStatus).foregroundStyle(.secondary)
                    }
                } footer: {
                    if !server.enabled { Text(L("Turn on Auto Coordination on the main screen first.")) }
                }
            }
            .navigationTitle(L("Add Device"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(server.pairingMode ? L("Cancel") : L("Done")) { dismiss() }
                }
            }
            .onAppear {
                if !server.pairingMode && !server.pairingPendingActivation { server.beginWiFiPairing() }
            }
            .onChange(of: server.pairedCount) { previous, current in
                if current > previous { completed = true }
            }
            .onDisappear {
                // An unseen code must not keep accepting new pairing attempts.
                if server.pairingMode { server.rejectPairing() }
            }
        }
    }
}

private struct DiagnosticsView: View {
    @ObservedObject var server: BLEServer

    var body: some View {
        Form {
            Section(L("Activity")) {
                Text(server.status.description)
                Text(server.recordingStatus.description)
                Text(server.spaceStatus)
            }
            Section(L("Last volume adjustment")) { Text(server.lastAction) }
            Section(L("Current media volume")) { SystemVolumeView().frame(height: 44) }
            Section {
                Text(L("Audio is captured only when sharing is on and an authorized device uses the microphone."))
            }
        }
        .navigationTitle(L("Activity Details"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DeviceSwitch: View {
    let label: String
    @Binding var value: Bool
    init(_ label: String, value: Binding<Bool>) { self.label = label; _value = value }
    var body: some View {
        LabeledContent(label) { Control(label: label, value: $value).fixedSize() }
    }

    private struct Control: UIViewRepresentable {
        let label: String
        @Binding var value: Bool
        final class Handler: NSObject {
            var binding: Binding<Bool>
            init(_ binding: Binding<Bool>) { self.binding = binding }
            @objc func changed(_ sender: UISwitch) { binding.wrappedValue = sender.isOn }
        }
        func makeCoordinator() -> Handler { Handler($value) }
        func makeUIView(context: Context) -> UISwitch {
            let control = UISwitch()
            control.onTintColor = .systemTeal
            control.addTarget(context.coordinator, action: #selector(Handler.changed), for: .valueChanged)
            return control
        }
        func updateUIView(_ view: UISwitch, context: Context) {
            context.coordinator.binding = $value
            view.accessibilityLabel = label
            view.setOn(value, animated: false)
        }
    }
}

private struct DeviceMenu<Value: Equatable>: UIViewRepresentable {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.showsMenuAsPrimaryAction = true
        button.changesSelectionAsPrimaryAction = true
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.menu = UIMenu(children: options.map { option in
            UIAction(title: title(option), state: selection == option ? .on : .off) { _ in selection = option }
        })
        button.setTitle(title(selection) + " ⌄", for: .normal)
    }
}

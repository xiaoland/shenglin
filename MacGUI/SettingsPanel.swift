import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: CaseIterable {
    case coordination, exceptions, audio, general
    var title: String {
        switch self {
        case .coordination: L("Coordination")
        case .exceptions: L("App Exceptions")
        case .audio: L("Audio Devices")
        case .general: L("General")
        }
    }
    var symbol: String {
        switch self {
        case .coordination: "waveform"
        case .exceptions: "app.badge"
        case .audio: "hifispeaker"
        case .general: "gearshape"
        }
    }
}

private struct SettingsSidebar: NSViewRepresentable {
    @Binding var selection: SettingsPage
    final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var selection: Binding<SettingsPage>
        init(_ selection: Binding<SettingsPage>) { self.selection = selection }
        func numberOfRows(in tableView: NSTableView) -> Int { SettingsPage.allCases.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let page = SettingsPage.allCases[row]
            let item = NSTableCellView()
            let icon = NSImageView(image: NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil) ?? NSImage())
            let text = NSTextField(labelWithString: page.title)
            icon.contentTintColor = .systemTeal
            text.textColor = .labelColor
            text.lineBreakMode = .byTruncatingTail
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            item.imageView = icon
            item.textField = text
            for child in [icon, text] as [NSView] {
                child.translatesAutoresizingMaskIntoConstraints = false
                item.addSubview(child)
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 6),
                icon.widthAnchor.constraint(equalToConstant: 20),
                icon.centerYAnchor.constraint(equalTo: item.centerYAnchor),
                text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
                text.trailingAnchor.constraint(lessThanOrEqualTo: item.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: item.centerYAnchor)
            ])
            return item
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table = notification.object as? NSTableView, table.selectedRow >= 0 else { return }
            let page = SettingsPage.allCases[table.selectedRow]
            if selection.wrappedValue != page { selection.wrappedValue = page }
        }
    }
    func makeCoordinator() -> Rows { Rows($selection) }
    func makeNSView(context: Context) -> NSTableView {
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("Sections")))
        table.headerView = nil
        table.rowHeight = 32
        table.style = .inset
        table.backgroundColor = .clear
        table.allowsEmptySelection = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.setAccessibilityLabel(L("Settings categories"))
        table.reloadData()
        return table
    }
    func updateNSView(_ table: NSTableView, context: Context) {
        context.coordinator.selection = $selection
        if let index = SettingsPage.allCases.firstIndex(of: selection), table.selectedRow != index {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
    }
}

struct SettingsPanel: View {
    @ObservedObject var model: AppModel
    @Environment(\.locale) private var locale
    @State var page = SettingsPage.coordination
    @State private var showingAppPicker = false
    @State private var addingMicrophone = false
    @State private var showingIPadInstaller = false
    @State private var showingRemoteMicrophone = false
    @State private var showingApplications = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $page)
                .padding(.horizontal, 5).padding(.top, 14)
                .frame(maxHeight: .infinity, alignment: .top)
                .frame(width: 186)
                .background(.bar)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(page.title).font(.title2.weight(.semibold)).padding(.horizontal, 21).padding(.top, 18).padding(.bottom, 6)
                Form {
                    switch page {
                    case .coordination: coordination
                    case .exceptions: exceptions
                    case .audio: audio
                    case .general: general
                    }
                    if !model.errorMessage.isEmpty {
                        Section { Text(model.errorMessage).foregroundStyle(.red).textSelection(.enabled) }
                    }
                }.formStyle(.grouped).id(page)
            }
        }
        .id(locale)
        .onChange(of: page) { _, _ in model.cancelShortcutRecording() }
        .onDisappear { model.cancelShortcutRecording() }
        .sheet(isPresented: $showingRemoteMicrophone) { RemoteMicrophonePanel(model: model) }
        .sheet(isPresented: $showingIPadInstaller) { IPadInstallationPanel(model: model.iPadInstallation) }
        .fileImporter(isPresented: $showingAppPicker, allowedContentTypes: [.applicationBundle]) { result in
            switch result {
            case .success(let url): model.addApp(url, microphone: addingMicrophone)
            case .failure(let error): model.errorMessage = L("Could not select the app: %@", error.localizedDescription)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var coordination: some View {
        Section {
            SwitchRow(L("Auto Coordination"), detail: L("Direct connections and audio sharing stay available when paused."), isOn: Binding(
                get: { model.enabled }, set: model.setEnabled))
        }
        Section {
            HStack {
                Text(L("Requirement"))
                Spacer()
                NativePicker(label: L("Requirement"), options: [.bluetoothOnly, .networkOnly, .nearbyOrWiFi, .nearbyAndWiFi],
                             selection: Binding(get: { model.spaceMode }, set: model.setSpaceMode), title: { $0.title })
                    .frame(width: 188)
            }
            if model.spaceMode != .bluetoothOnly {
                HStack {
                    Text(L("Network"))
                    Spacer()
                    NativePicker(label: L("Network"), options: NetworkScope.allCases,
                                 selection: Binding(get: { model.networkScope }, set: model.setNetworkScope),
                                 title: { $0 == .wifi ? L("Wi-Fi on both devices") : L("LAN including Ethernet") })
                        .frame(width: 188)
                }
            }
            if model.spaceMode.requiresBluetooth && model.peerDisplays.contains(where: { $0.platform == .mac }) {
                Text(L("This rule requires Bluetooth, which is unavailable between Macs.")).foregroundStyle(.orange)
            }
        } header: { Text(L("Nearby devices")) }
        let pads = model.peerDisplays.filter { !$0.pending && $0.platform == .ipad }
        if !pads.isEmpty {
            Section {
                ForEach(pads) { peer in
                    SwitchRow(peer.name, isOn: Binding(get: { peer.acceptsRemote },
                        set: { model.setRemoteDucking($0, for: peer.id) }))
                }
            } header: { Text(L("Also lower volume when these devices record remotely")) }
        }
        Section {
            VolumeTargetControl(title: L("When another device records"), value: $model.macTarget,
                                onEditingChanged: model.macTargetEditChanged, relative: true)
            SwitchRow(L("Also lower background volume when recording locally"), isOn: Binding(
                get: { model.localDuckingEnabled }, set: model.setLocalDuckingEnabled))
            if model.localDuckingEnabled {
                VolumeTargetControl(title: L("When this Mac records"), value: $model.localDuckingTarget,
                                    onEditingChanged: model.localDuckingTargetEditChanged, relative: true)
            }
        } header: { Text(L("Background volume on Mac")) }
        footer: { note(L("Recording and calling apps keep their volume. Each background app keeps the percentage shown.")) }
    }

    @ViewBuilder private var exceptions: some View {
        Section {
            let exceptions = model.sources.filter(\.isExcluded)
            if exceptions.isEmpty && !showingApplications {
                Text(L("No exceptions")).foregroundStyle(.secondary)
            }
            ForEach(showingApplications ? model.sources : exceptions) { source in
                HStack {
                    ApplicationLabel(source: source)
                    Spacer()
                    if source.isActive { Text(L("Recording")).font(.caption).foregroundStyle(.secondary) }
                    NativeSwitch(L("Exclude %@", source.name), isOn: Binding(
                        get: { source.isExcluded }, set: { _ in model.toggleExclusion(source) })).fixedSize()
                }
            }
            HStack {
                NativeButton(L("Add App…"), symbol: "plus") { addingMicrophone = false; showingAppPicker = true }
                Spacer()
                NativeButton(showingApplications ? L("Exceptions only") : L("All Apps")) {
                    model.refreshSources()
                    showingApplications.toggle()
                }
                if showingApplications { NativeButton(L("Refresh"), action: model.refreshSources) }
            }
        } header: { Text(L("Skip requests to other devices")) }
        footer: { note(L("These apps can still lower other apps on this Mac when recording.")) }
        Section {
            NativeButton(L("Set Up Browser Extension…"), action: model.installBrowserAdapter)
        } header: { Text(L("Browser tabs")) }
        footer: { note(L("Use the extension on each page and choose Call or Background. Rejoin after reloading.")) }
    }

    @ViewBuilder private var audio: some View {
        Section {
            SwitchRow(L("Share microphone"), isOn: Binding(
                get: { model.microphoneSharing }, set: model.setMicrophoneSharing))
            let inputs = model.sharedInputs
            let available = model.physicalInputNames.keys.sorted()
            DisclosureGroup(inputs.ids == nil ? L("All microphones") : L("Selected microphones")) {
                Toggle(L("All microphones"), isOn: Binding(
                    get: { inputs.ids == nil },
                    set: { model.selectMicrophones(SharedInputs($0 ? nil : [])) }))
                    .toggleStyle(.checkbox)
                ForEach(available + (inputs.ids ?? []).subtracting(available).sorted(), id: \.self) { id in
                    Toggle(model.physicalInputNames[id] ?? L("Source disconnected"), isOn: Binding(
                        get: { inputs.allows(id) },
                        set: { _ in model.selectMicrophones(inputs.toggling(id, available: available)) }))
                        .toggleStyle(.checkbox)
                }
            }
            if inputs.ids?.isEmpty == true { Text(L("No microphones selected")).foregroundStyle(.secondary) }
        } footer: { note(L("All current and future paired devices can use shared audio on any reachable network.")) }

        Section {
            if model.virtualMicrophoneAvailable {
                ForEach(model.sources.filter { $0.microphone != nil }) { source in
                    if let device = source.microphone {
                        MicrophoneConfiguration(model: model, source: source, device: device)
                    }
                }
                HStack {
                    NativeButton(L("Add App…"), symbol: "plus") { addingMicrophone = true; showingAppPicker = true }
                    NativeButton(L("Mount Remote Mic…")) { showingRemoteMicrophone = true }
                }
            } else { Text(L("Install the Shenglin driver to use dedicated microphones.")).foregroundStyle(.secondary) }
        } header: { Text(L("Dedicated Microphone")) }
        footer: { note(L("Select the new input in your recording app.")) }
        if model.virtualMicrophoneAvailable {
            Section(L("Mute shortcuts")) {
                SwitchRow(L("Also send the shortcut to the active app"), isOn: Binding(
                    get: { model.sharedShortcutEnabled }, set: model.setSharedShortcutEnabled))
                if model.sharedShortcutEnabled {
                    if let status = model.sharedShortcutStatus { Text(status).foregroundStyle(.secondary) }
                    if !model.sharedShortcutActive && !model.microphoneShortcuts.isEmpty {
                        NativeButton(L("Check Access Again"), action: model.retrySharedShortcutAuthorization)
                    }
                }
                if !model.shortcutMessage.isEmpty { Text(model.shortcutMessage).foregroundStyle(.orange) }
            }
        }
        SpeakerSection(model: model)
        Section(L("Shenglin driver")) {
            HStack {
                Text(model.virtualMicrophoneAvailable ? L("Installed") : L("Not installed"))
                Spacer()
                NativeButton(model.virtualMicrophoneAvailable ? L("Reinstall Driver…") : L("Install Driver…"),
                             action: model.installDriver).disabled(model.driverInstalling)
            }
            if !model.driverInstallStatus.isEmpty { Text(model.driverInstallStatus).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var general: some View {
        Section {
            LabeledContent(L("Language")) {
                NativePicker(label: L("Language"), options: AppLanguage.allCases,
                             selection: Binding(get: { LanguageSettings.shared.selection },
                                                set: { LanguageSettings.shared.selection = $0 }), title: { $0.title })
            }
            SwitchRow(L("Open Shenglin at login"), isOn: Binding(
                get: { model.loginEnabled }, set: { model.updateLoginItem($0) }))
                .disabled(model.loginItemBusy)
                .help(model.loginItemBusy ? L("Waiting for the login item status") : L("Start Shenglin when you log in to your Mac"))
        }
        Section(L("Device installation")) {
            NativeButton(L("Install on iPad…")) { showingIPadInstaller = true }
        }
    }
}

struct SpeakerSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section(L("Remote Speaker")) {
            if #available(macOS 14.2, *) {
                if model.speakerDriverReady {
                    HStack {
                        Text(model.speakerStatus).foregroundStyle(.secondary)
                        Spacer()
                        NativeButton(L("Choose Output…")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                } else {
                    NativeButton(L("Update Shenglin Driver…"), action: model.installDriver).disabled(model.driverInstalling)
                }
            } else { Text(L("Requires macOS 14.2 or later.")).foregroundStyle(.secondary) }
        }
    }
}

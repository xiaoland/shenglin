import AppKit
import SwiftUI

@MainActor final class IPadInstallationModel: ObservableObject {
    @Published private(set) var repository: String
    @Published var teamID: String {
        didSet { MacPreferences.defaults.set(teamID, forKey: "iPadInstallationTeam") }
    }
    @Published var selectedDeviceID = ""
    @Published private(set) var devices = [IPadInstaller.Device]()
    @Published private(set) var refreshing = false
    @Published private(set) var installing = false
    @Published private(set) var status = ""

    init() {
        let defaults = MacPreferences.defaults
        let buildRepository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().path
        repository = defaults.string(forKey: "iPadInstallationRepository") ??
            (FileManager.default.fileExists(atPath: buildRepository + "/iPad/ShenglinPad.xcodeproj/project.pbxproj")
                ? buildRepository : "")
        teamID = defaults.string(forKey: "iPadInstallationTeam") ?? ""
    }

    func chooseRepository() {
        guard !installing else { return }
        let panel = NSOpenPanel()
        panel.message = L("Choose the Shenglin source folder to build and install its iPad app.")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if !repository.isEmpty { panel.directoryURL = URL(fileURLWithPath: repository) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent("iPad/ShenglinPad.xcodeproj/project.pbxproj").path) else {
            status = L("No iPad project found. Choose the Shenglin source folder.")
            return
        }
        repository = url.path
        MacPreferences.defaults.set(repository, forKey: "iPadInstallationRepository")
        status = ""
    }

    func refreshDevices() {
        guard !refreshing && !installing else { return }
        refreshing = true
        status = L("Searching for iPads…")
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IPadInstaller.devices() }
            }.value
            refreshing = false
            switch result {
            case .success(let found):
                devices = found
                if !found.contains(where: { $0.id == selectedDeviceID }) {
                    selectedDeviceID = found.first?.id ?? ""
                }
                status = found.isEmpty ? L("No iPad found. Check that Xcode can reach your paired iPad over USB or the network, then refresh.") : ""
            case .failure(let error):
                devices = []
                selectedDeviceID = ""
                status = error.localizedDescription
            }
        }
    }

    func install() {
        guard !installing && !refreshing,
              devices.contains(where: { $0.id == selectedDeviceID }) else { return }
        let source = URL(fileURLWithPath: repository)
        let deviceID = selectedDeviceID
        let team = teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        teamID = team
        installing = true
        status = L("Building, signing and installing on iPad…")
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IPadInstaller.install(repository: source, deviceID: deviceID, teamID: team) }
            }.value
            installing = false
            switch result {
            case .success: status = L("Installed on iPad.")
            case .failure(let error): status = L("Installation incomplete: %@", error.localizedDescription)
            }
        }
    }
}

struct IPadInstallationPanel: View {
    @ObservedObject var model: IPadInstallationModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Install on iPad")).font(.title2)
            Form {
                HStack {
                    Text(L("Source folder"))
                    Text(model.repository.isEmpty ? L("None selected") : model.repository)
                        .lineLimit(2).truncationMode(.middle).help(model.repository)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(L("Choose…"), action: model.chooseRepository)
                        .accessibilityLabel(L("Choose Shenglin Source Folder"))
                        .disabled(model.installing)
                }
                TextField(L("Signing team ID"), text: $model.teamID)
                    .disabled(model.installing)
                HStack {
                    Picker("iPad", selection: $model.selectedDeviceID) {
                        Text(L("Select an iPad")).tag("")
                        ForEach(model.devices) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    Button(L("Refresh"), action: model.refreshDevices)
                }
                .disabled(model.installing || model.refreshing)
            }
            Text(L("Sign in to Xcode with the signing team’s Apple Account. For first-time pairing, connect via USB, unlock your iPad and trust this Mac. After pairing, Xcode can also install over the network. The selected version will replace the installed app."))
                .font(.caption).foregroundStyle(.secondary)
            if !model.status.isEmpty {
                ScrollView {
                    Text(model.status).font(.caption).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 100)
            }
            HStack {
                if model.installing || model.refreshing {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(L("Close")) { dismiss() }.disabled(model.installing)
                Button(L("Install"), action: model.install)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.installing || model.refreshing || model.repository.isEmpty ||
                        model.teamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        model.selectedDeviceID.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .interactiveDismissDisabled(model.installing)
        .onAppear { model.refreshDevices() }
    }
}

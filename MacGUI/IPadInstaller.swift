import Foundation

enum IPadInstaller {
    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let xcodeDestinationID: String
    }

    private struct ResponseInfo: Decodable {
        let commandType: String
        let outcome: String
    }

    private struct DeviceList: Decodable {
        struct Result: Decodable { let devices: [RawDevice] }
        let info: ResponseInfo
        let result: Result
    }

    private struct RawDevice: Decodable {
        struct Hardware: Decodable { let platform: String; let deviceType: String; let udid: String }
        struct Connection: Decodable { let pairingState: String }
        struct Properties: Decodable { let name: String; let bootState: String? }
        let identifier: String
        let hardwareProperties: Hardware
        let connectionProperties: Connection
        let deviceProperties: Properties
    }

    private struct InstallResult: Decodable {
        struct Result: Decodable {
            struct InstalledApplication: Decodable { let bundleID: String }
            let deviceIdentifier: String
            let installedApplications: [InstalledApplication]
        }
        let info: ResponseInfo
        let result: Result
    }

    private struct ProvisioningProfile {
        let teams: [String]
        let devices: [String]
        let applicationIdentifier: String
        let expiration: Date
    }

    private final class CapturedOutput {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }

    private enum InstallerError: LocalizedError {
        case invalidRepository
        case invalidTeam
        case unavailableDevice
        case commandFailed(String, Int32, String)
        case invalidOutput(String)
        case signingMismatch(String)

        var errorDescription: String? {
            switch self {
            case .invalidRepository: return L("Select a Shenglin repository containing the iPad project and Rust build script.")
            case .invalidTeam: return L("Team ID must contain 10 uppercase letters or digits.")
            case .unavailableDevice: return L("The selected iPad is no longer available for installation. Select a device again.")
            case let .commandFailed(step, status, details):
                return details.isEmpty ? L("%@ failed (exit code %@).", step, status) : L("%@ failed (exit code %@): %@", step, status, details)
            case let .invalidOutput(step): return L("Unrecognized output from %@.", step)
            case let .signingMismatch(reason): return L("Signature verification failed: %@", reason)
            }
        }
    }

    static func devices() throws -> [Device] {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("shenglin-devices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let json = temporary.appendingPathComponent("devices.json")
        _ = try run(L("List paired devices"), executable: "/usr/bin/xcrun", arguments: [
            // CoreDevice can open a tunnel on demand. A paired network iPad may have
            // no bootState until then. Exclude offline records using its live State.
            "devicectl", "list", "devices", "--filter",
            "hardwareProperties.deviceType == 'iPad' AND (State BEGINSWITH 'available' OR State == 'connected')",
            "--json-output", json.path, "--timeout", "30"
        ])
        return try parseDevices(Data(contentsOf: json))
    }

    static func parseDevices(_ data: Data) throws -> [Device] {
        let response: DeviceList
        do { response = try JSONDecoder().decode(DeviceList.self, from: data) }
        catch { throw InstallerError.invalidOutput(L("devicectl device list")) }
        guard response.info.commandType == "devicectl.list.devices", response.info.outcome == "success" else {
            throw InstallerError.invalidOutput(L("devicectl device list"))
        }
        return response.result.devices.compactMap { device in
            guard device.hardwareProperties.platform == "iOS",
                  device.hardwareProperties.deviceType == "iPad",
                  device.connectionProperties.pairingState == "paired",
                  device.deviceProperties.bootState == nil || device.deviceProperties.bootState == "booted",
                  !device.identifier.isEmpty, !device.hardwareProperties.udid.isEmpty,
                  !device.deviceProperties.name.isEmpty else { return nil }
            return Device(id: device.identifier, name: device.deviceProperties.name,
                          xcodeDestinationID: device.hardwareProperties.udid)
        }
    }

    static func install(repository: URL, deviceID: String, teamID: String) throws {
        guard teamID.count == 10,
              teamID.unicodeScalars.allSatisfy({ (65...90).contains(Int($0.value)) || (48...57).contains(Int($0.value)) })
        else { throw InstallerError.invalidTeam }
        let repository = repository.standardizedFileURL
        guard FileManager.default.fileExists(atPath: repository.appendingPathComponent("iPad/ShenglinPad.xcodeproj").path),
              FileManager.default.isExecutableFile(atPath: repository.appendingPathComponent("scripts/build-rust-core.sh").path)
        else { throw InstallerError.invalidRepository }
        guard let device = try devices().first(where: { $0.id == deviceID }) else {
            throw InstallerError.unavailableDevice
        }

        let artifactRoot = repository.appendingPathComponent("local/IPadInstall.noindex", isDirectory: true)
        let runDirectory = artifactRoot.appendingPathComponent(UUID().uuidString + ".noindex", isDirectory: true)
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDirectory) }

        var environment = ProcessInfo.processInfo.environment
        let path = environment["PATH"] ?? "/usr/bin:/bin"
        let additions = ["/opt/homebrew/bin", "/usr/local/bin", FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cargo/bin").path]
        environment["PATH"] = ([path] + additions).joined(separator: ":")

        _ = try run(L("Build Rust core for iOS"), executable: "/bin/bash",
                arguments: [repository.appendingPathComponent("scripts/build-rust-core.sh").path, "ios"],
                directory: repository, environment: environment, redacting: deviceID)

        let derivedData = runDirectory.appendingPathComponent("DerivedData.noindex", isDirectory: true)
        _ = try run(L("Build and sign iPad app"), executable: "/usr/bin/xcodebuild", arguments: [
            "-project", repository.appendingPathComponent("iPad/ShenglinPad.xcodeproj").path,
            "-scheme", "ShenglinPad", "-configuration", "Debug", "-sdk", "iphoneos",
            "-destination", "id=\(device.xcodeDestinationID)", "-derivedDataPath", derivedData.path,
            "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
            "DEVELOPMENT_TEAM=\(teamID)", "CODE_SIGN_STYLE=Automatic", "build"
        ], directory: repository, environment: environment, redacting: device.xcodeDestinationID)

        let app = derivedData.appendingPathComponent("Build/Products/Debug-iphoneos/ShenglinPad.app", isDirectory: true)
        try verifySignedApp(app, teamID: teamID, deviceID: device.xcodeDestinationID, redacting: deviceID)

        guard try devices().contains(where: {
            $0.id == deviceID && $0.xcodeDestinationID == device.xcodeDestinationID
        }) else { throw InstallerError.unavailableDevice }
        let resultURL = runDirectory.appendingPathComponent("install.json")
        _ = try run(L("Install on iPad"), executable: "/usr/bin/xcrun", arguments: [
            "devicectl", "device", "install", "app", "--device", deviceID, app.path,
            "--json-output", resultURL.path, "--timeout", "300"
        ], directory: repository, environment: environment, redacting: deviceID)
        try validateInstallResult(Data(contentsOf: resultURL), deviceID: deviceID)
    }

    static func validateInstallResult(_ data: Data, deviceID: String) throws {
        let response: InstallResult
        do { response = try JSONDecoder().decode(InstallResult.self, from: data) }
        catch { throw InstallerError.invalidOutput(L("devicectl install")) }
        guard response.info.commandType == "devicectl.device.install.app",
              response.info.outcome == "success",
              response.result.deviceIdentifier == deviceID,
              response.result.installedApplications.contains(where: { $0.bundleID == "local.shenglin.pad" })
        else { throw InstallerError.invalidOutput(L("devicectl install")) }
    }

    private static func verifySignedApp(_ app: URL, teamID: String, deviceID: String, redacting: String) throws {
        let infoURL = app.appendingPathComponent("Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL),
              info["CFBundleIdentifier"] as? String == "local.shenglin.pad",
              FileManager.default.fileExists(atPath: app.appendingPathComponent("ShenglinPad").path)
        else { throw InstallerError.signingMismatch(L("Incorrect app identifier or build product")) }

        _ = try run(L("Verify app signature"), executable: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", app.path], redacting: redacting)
        let display = try run(L("Read signing team"), executable: "/usr/bin/codesign",
                              arguments: ["--display", "--verbose=4", app.path], redacting: redacting)
        let signingDetails = String(decoding: display.stderr, as: UTF8.self)
        guard signingDetails.split(separator: "\n").contains(where: { $0 == "TeamIdentifier=\(teamID)" }) else {
            throw InstallerError.signingMismatch(L("Signing team does not match the selected Team ID"))
        }

        let profileURL = app.appendingPathComponent("embedded.mobileprovision")
        let profileData = try run(L("Verify provisioning profile"), executable: "/usr/bin/security",
                                  arguments: ["cms", "-D", "-i", profileURL.path], redacting: redacting).stdout
        let profile = try decodeProfile(profileData)
        guard profile.teams.contains(teamID), profile.devices.contains(deviceID),
              profile.applicationIdentifier.hasSuffix(".local.shenglin.pad"), profile.expiration > Date()
        else { throw InstallerError.signingMismatch(L("The provisioning profile has expired or does not cover this team, iPad or app ID")) }
    }

    private static func decodeProfile(_ data: Data) throws -> ProvisioningProfile {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let teams = plist["TeamIdentifier"] as? [String],
              let devices = plist["ProvisionedDevices"] as? [String],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let appID = entitlements["application-identifier"] as? String,
              let expiration = plist["ExpirationDate"] as? Date
        else { throw InstallerError.invalidOutput(L("Provisioning profile")) }
        return ProvisioningProfile(teams: teams, devices: devices,
                                   applicationIdentifier: appID, expiration: expiration)
    }

    private static func run(_ step: String, executable: String, arguments: [String],
                            directory: URL? = nil, environment: [String: String]? = nil,
                            redacting value: String? = nil) throws -> (stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment ?? ProcessInfo.processInfo.environment
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do { try process.run() }
        catch { throw InstallerError.commandFailed(step, -1, error.localizedDescription) }

        let output = CapturedOutput(), errors = CapturedOutput()
        let readers = DispatchGroup()
        for (pipe, capture) in [(stdout, output), (stderr, errors)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                capture.append(pipe.fileHandleForReading.readDataToEndOfFile())
                readers.leave()
            }
        }
        process.waitUntilExit()
        readers.wait()
        if process.terminationStatus != 0 {
            var detail = [output.text, errors.text].filter { !$0.isEmpty }.joined(separator: "\n")
            if let value, !value.isEmpty { detail = detail.replacingOccurrences(of: value, with: L("<device>")) }
            if detail.count > 6000 { detail = String(detail.suffix(6000)) }
            throw InstallerError.commandFailed(step, process.terminationStatus, detail)
        }
        return (Data(output.text.utf8), Data(errors.text.utf8))
    }
}

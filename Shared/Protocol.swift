#if canImport(ShenglinRust)
import ShenglinRust
#endif
import Foundation

// These UUIDs are the BLE wire contract shared by the Mac and iPad targets.
public enum BLEIdentifiers {
    public static let service = "8A27D37F-A94F-4A53-AD7C-0D48CC8108CF"
    public static let stateWrite = "E1FA496A-299F-4C84-9621-63396F75A3F2"
    public static let stateAck = "0F20B426-BBC9-48A4-A518-82827239AA9E"
    public static let peerState = "1AD254E9-97D9-443F-AB4B-C815B92CD364"
    public static let peerAckWrite = "51BCDB25-1849-480E-9512-2E41A2E52622"
    public static let pairingService = "C985D59E-9D34-4F37-8F14-03C942690C78"
    public static let pairingWrite = "01FA287F-9E5C-4A8A-8B58-23A9808981F4"
    public static let pairingResponse = "D56446C2-AB92-43C6-B80F-BE5E964015B4"
    public static let pairingInfo = "BF903515-CC03-4056-A7D0-16E3267ABEB4"
}

public enum BLEAttributeWrite {
    /// One ATT write transaction must contain a contiguous value no larger than the protocol frame limit.
    public static func assemble(_ fragments: [(offset: Int, value: Data)]) -> Data? {
        guard !fragments.isEmpty else { return nil }
        var data = Data()
        for fragment in fragments {
            guard fragment.offset == data.count, data.count + fragment.value.count <= 512 else { return nil }
            data.append(fragment.value)
        }
        return data
    }
}

func sourceID(for key: Data) -> String {
    authenticationSign(message: "paired-peer-id", key: key)
}

public struct QuietSnapshot: Codable {
    public let original: Float
    public let applied: Float
    public let route: String

    public init(original: Float, applied: Float, route: String) {
        self.original = original
        self.applied = applied
        self.route = route
    }
}

private let rustQuietTarget = quietTarget

public enum VolumePolicy {
    public static func outputGain(identities: Set<String>, protected: Set<String>,
                                  browser: Bool, requested: Float?) -> Float {
        guard !browser, !identities.isEmpty, identities.isDisjoint(with: protected),
              let requested, requested.isFinite, (0...1).contains(requested) else { return 1 }
        return requested
    }

    public static func quietTarget(local: Float?, remote: Float?) -> Float? {
        rustQuietTarget(local, remote)
    }

    public static func restore(current: Float, route: String, snapshot: QuietSnapshot) -> Float? {
        volumeRestore(current: current, route: route, original: snapshot.original,
                      applied: snapshot.applied, originalRoute: snapshot.route)
    }
}

public enum InputExclusionPolicy {
    public static func activePIDs(_ identitiesByPID: [Int32: Set<String>], excluded: Set<String>) -> Set<Int32> {
        Set(identitiesByPID.compactMap { pid, identities in
            identities.isDisjoint(with: excluded) ? pid : nil
        })
    }
}

public enum InputExclusionStore {
    private struct Configuration: Codable { let excluded: [String] }
    private struct LegacyConfiguration: Decodable { let selected: [String] }

    public static func load(at url: URL, legacyURL: URL) throws -> Set<String> {
        if FileManager.default.fileExists(atPath: url.path) {
            return Set(try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url)).excluded)
        }
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            // Old selections were permissions, not exclusions; never invert their meaning.
            _ = try JSONDecoder().decode(LegacyConfiguration.self, from: Data(contentsOf: legacyURL))
            try save([], at: url)
        }
        return []
    }

    public static func change(_ selector: String, add: Bool, at url: URL, legacyURL: URL) throws {
        var excluded = try load(at: url, legacyURL: legacyURL)
        if add { excluded.insert(selector) } else { excluded.remove(selector) }
        try save(excluded, at: url)
    }

    private static func save(_ excluded: Set<String>, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Configuration(excluded: excluded.sorted())).write(to: url, options: .atomic)
    }
}

/// 配对设备与其授权输入共同标识远端麦克风。
public struct RemoteMicrophoneSource: Codable, Hashable, Sendable {
    public let peerID: String
    public let sourceID: String
    public init(peerID: String, sourceID: String) { self.peerID = peerID; self.sourceID = sourceID }
    public var valid: Bool {
        peerID.hasPrefix("Shenglin-") && peerID.count == 25 &&
        peerID.dropFirst(9).allSatisfy { $0.isHexDigit } &&
        !sourceID.isEmpty && sourceID.utf8.count <= 512 && !sourceID.contains("\0")
    }
}

/// nil follows hotplug. An empty explicit selection never grants access to a fallback.
public struct SharedInputs: Equatable, Sendable {
    public let ids: Set<String>?

    public init(_ ids: Set<String>?) { self.ids = ids }

    public init(defaults: UserDefaults) {
        if let stored = defaults.stringArray(forKey: "sharedInputUIDs") { ids = Set(stored) }
        else if let legacy = defaults.string(forKey: "sharedInputUID") { ids = [legacy] }
        else { ids = nil }
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(ids?.sorted(), forKey: "sharedInputUIDs")
        defaults.removeObject(forKey: "sharedInputUID")
    }

    public func allows(_ id: String) -> Bool { ids?.contains(id) ?? true }

    public func toggling(_ id: String, available: [String]) -> SharedInputs {
        var selected = ids ?? Set(available)
        if allows(id) { selected.remove(id) } else { selected.insert(id) }
        return SharedInputs(selected)
    }
}

public struct PeerMicrophone: Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let sampleRate: Int
    public let channels: Int
}

public struct DedicatedMicrophone: Codable, Equatable, Sendable {
    public let bundle: String
    public let name: String
    public let sourceUID: String?
    public let sampleRate: Int?
    public let channels: Int?
    public let remoteSource: RemoteMicrophoneSource?
    public var gain: Float?
    public var inputGain: Float { gain ?? 1 }
    public var selector: String { "bundle:\(bundle)" }
    public var uid: String { "local.shenglin.virtual-microphone.\(bundle)" }
    public var deviceName: String { L("Shenglin · %@", name) }
    public var outputSampleRate: Int { sampleRate ?? 48000 }
    public var outputChannels: Int { channels ?? 2 }

    fileprivate var validInput: Bool {
        if let remoteSource {
            return sourceUID == nil && remoteSource.valid && sampleRate == 48000 && channels == 1 &&
                MicrophoneGain.values.contains(inputGain)
        }
        guard inputGain == 1, sourceUID.map({ (1...255).contains($0.utf8.count) }) ?? true else { return false }
        switch (sampleRate, channels) {
        case (nil, nil): return true
        case let (rate?, count?): return (8000...192000).contains(rate) && (1...2).contains(count)
        default: return false
        }
    }

    public init(bundle: String, name: String, sourceUID: String? = nil,
                sampleRate: Int? = nil, channels: Int? = nil, remoteSource: RemoteMicrophoneSource? = nil,
                gain: Float? = nil) {
        self.bundle = bundle
        self.name = name
        self.sourceUID = sourceUID
        self.sampleRate = sampleRate
        self.channels = channels
        self.remoteSource = remoteSource
        self.gain = gain
    }
}

public struct MicrophoneStore: Codable, Equatable {
    public static let maxDevices = 32
    public var devices: [DedicatedMicrophone] = []
    public var muted: Set<String> = []
    // Missing in settings written before automatic mounting.
    public var removedRemoteInputs: Set<RemoteMicrophoneSource>?

    public mutating func setMuted(_ selector: String, _ value: Bool) {
        if value { muted.insert(selector) } else { muted.remove(selector) }
    }

    public static func validate(_ devices: [DedicatedMicrophone]) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard devices.count <= maxDevices, Set(devices.map(\.bundle)).count == devices.count,
              devices.allSatisfy({ !$0.bundle.isEmpty && $0.bundle.utf8.count <= 255 &&
                  $0.bundle.unicodeScalars.allSatisfy(allowed.contains) &&
                  !$0.name.isEmpty && $0.name.utf8.count <= 160 && !$0.name.contains("\0") &&
                  $0.validInput }) else {
            throw NSError(domain: "Shenglin", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: L("Invalid microphone configuration. Use up to 32 unique app IDs.")])
        }
    }

    public static func load(at url: URL) throws -> Self {
        struct LegacyMute: Decodable { let muted: Set<String> }
        let decoder = JSONDecoder()
        var settings = Self()
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            if let current = try? decoder.decode(Self.self, from: data) {
                try validate(current.devices)
                return current
            }
            settings.devices = try decoder.decode([DedicatedMicrophone].self, from: data)
            try validate(settings.devices)
        }
        // Import both legacy files together on the first edit. Polling never rewrites settings.
        let legacy = url.deletingLastPathComponent().appendingPathComponent("muted.json")
        if FileManager.default.fileExists(atPath: legacy.path) {
            settings.muted = try decoder.decode(LegacyMute.self, from: Data(contentsOf: legacy)).muted
        }
        return settings
    }

    public func save(at url: URL) throws {
        try Self.validate(devices)
        var ordered = self
        ordered.devices.sort { $0.bundle < $1.bundle }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ordered).write(to: url, options: .atomic)
    }
}

public enum MicrophoneGain {
    public static let values: [Float] = [1, 2, 4, 8]

    /// 只接收已验证的有限 Float32 样本。原始音频可以同时投递到其他目标。
    public static func apply(_ pcm: Data, gain: Float) -> Data {
        precondition(values.contains(gain) && pcm.count.isMultiple(of: MemoryLayout<Float>.size))
        if gain == 1 { return pcm }
        var output = pcm
        output.withUnsafeMutableBytes { bytes in
            for offset in stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.size) {
                let sample = bytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
                bytes.storeBytes(of: min(1, max(-1, sample * gain)), toByteOffset: offset, as: Float.self)
            }
        }
        return output
    }
}

public enum DedicatedInputPolicy {
    /// 只有进程的全部活动输入都已静音时，才从协同来源中移除该进程。
    public static func mutedPIDs(_ inputs: [Int32: Set<UInt32>], mutedDevices: Set<UInt32>) -> Set<Int32> {
        Set(inputs.compactMap { pid, devices in
            !devices.isEmpty && devices.isSubset(of: mutedDevices) ? pid : nil
        })
    }
}

func wireText(_ bytes: Data) throws -> String {
    guard let text = String(data: bytes, encoding: .utf8) else { throw CoreError.InvalidMessage }
    return text
}

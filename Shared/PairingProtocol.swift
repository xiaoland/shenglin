import Foundation
#if canImport(ShenglinRust)
import ShenglinRust
#endif

public typealias PairingFrame = RustPairingFrame

public extension RustPairingFrame {
    typealias Kind = PairingKind

    init(kind: Kind, session: Data, message: Data? = nil, name: String? = nil,
         proof: Data? = nil, pairingMode: Bool? = nil, platform: PeerPlatform? = nil, version: Int32 = 3) {
        self.init(version: version, kind: kind, session: session, message: message, name: name,
                  proof: proof, pairingMode: pairingMode, platform: platform?.rawValue)
    }

    init(wire: Data) throws { self = try pairingCall { try decodePairing(json: wireText(wire)) } }
    var wire: Data { Data(encodePairing(value: self).utf8) }
}

public enum PeerName {
    public static func display(_ claimed: String?, fallback: String) -> String {
        let name = claimed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? fallback : name
    }
}

public enum PeerPlatform: String, Codable, Sendable {
    case mac, ipad, android, windows
    public var providesAudio: Bool { self != .mac }
    public var displayName: String { switch self { case .mac: "Mac"; case .ipad: "iPad"; case .android: "Android"; case .windows: "Windows" } }
}

public enum PeerTransport: String, Codable, Sendable { case wifiDirect }

public enum PeerRole: String, Codable, Sendable {
    case initiator, responder
    public var remote: PeerRole { self == .initiator ? .responder : .initiator }
}

/// An authenticated relationship. The key identifies the relationship; a platform is a transport capability.
public struct PairedPeer: Codable, Sendable {
    public let key: Data
    public var name: String
    public let platform: PeerPlatform
    public let localRole: PeerRole
    public var peripheralID: UUID?
    public let transport: PeerTransport?
    public var sharedInputUID: String?
    public var microphoneShared: Bool?
    public var speakerShared: Bool?
    /// On the sharing device, a stable port pair for this Mac. Each listener follows its own feature grant.
    public var directAudioPort: UInt16?
    /// A stable listening port assigned to each confirmed Mac on the iPad.
    public var directControlPort: UInt16?
    public var remoteDucking: Bool?
    /// On the Mac, the address to use for this specific pairing.
    public var audioAddress: DirectAudioAddress?
    /// Learned only after a paired iPad answered the encrypted control channel.
    public var discoveredRoute: DeviceRoute?
    // Decode legacy optional grants only at the relationship boundary.
    var sharedAudio: Set<AudioKind> {
        var granted = Set<AudioKind>()
        if microphoneShared == true { granted.insert(.microphone) }
        if platform == .mac && speakerShared == true { granted.insert(.speaker) }
        return granted
    }

    public var effectiveAudioAddress: DirectAudioAddress? {
        audioAddress ?? discoveredRoute?.audioAddress
    }

    // Keep existing mappings stable across upgrades, reordering and unpairing.
    static func assignDevicePorts(_ peers: inout [PairedPeer]) throws {
        var used = Set(peers.compactMap(\.directControlPort))
        for i in peers.indices where peers[i].platform == .mac && peers[i].directControlPort == nil {
            guard let port = (42000...DirectAudioAddress.firstControlPort).reversed().first(where: { !used.contains($0) })
            else { throw PairingError.invalidMessage }
            peers[i].directControlPort = port
            used.insert(port)
        }
        var audio = Set(peers.compactMap(\.directAudioPort))
        for i in peers.indices where peers[i].platform == .mac && peers[i].directAudioPort == nil {
            guard let port = stride(from: DirectAudioAddress.firstPort, through: 49150, by: 2)
                .first(where: { !audio.contains($0) }) else { throw PairingError.invalidMessage }
            peers[i].directAudioPort = port
            audio.insert(port)
        }
    }

    public init(key: Data, name: String, platform: PeerPlatform, localRole: PeerRole,
                peripheralID: UUID? = nil, transport: PeerTransport? = nil) throws {
        guard key.count == 32 else { throw PairingError.invalidMessage }
        self.key = key
        self.name = PeerName.display(name, fallback: platform.displayName)
        self.platform = platform
        self.localRole = localRole
        self.peripheralID = peripheralID
        self.transport = transport
    }
}

public struct DeviceRoute: Codable, Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let audioPort: UInt16?

    init?(host: String, port: UInt16, audioPort: UInt16?) {
        guard DirectAudioAddress.valid(host), port != 0 else { return nil }
        self.host = host
        self.port = port
        self.audioPort = audioPort
    }

    var audioAddress: DirectAudioAddress? {
        guard let audioPort, (DirectAudioAddress.firstPort...49150).contains(audioPort),
              audioPort.isMultiple(of: 2) else { return nil }
        return try? DirectAudioAddress(host: host, microphonePort: audioPort,
                                       speakerPort: audioPort + 1, controlPort: port)
    }
}

public struct DirectAudioAddress: Codable, Equatable, Sendable {
    public static let firstPort: UInt16 = 42470
    public static let firstControlPort: UInt16 = 42469
    public let host: String
    public let controlPort: UInt16?
    var devicePort: UInt16 { controlPort ?? Self.firstControlPort }
    public let microphonePort: UInt16
    public let speakerPort: UInt16

    public init(host: String, microphonePort: UInt16 = firstPort, speakerPort: UInt16 = firstPort + 1, controlPort: UInt16? = nil) throws {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.first == "[", name.last == "]", name.contains(":") { name = String(name.dropFirst().dropLast()) }
        guard Self.valid(name), microphonePort != 0, speakerPort != 0, microphonePort != speakerPort else {
            throw NSError(domain: "ShenglinAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: L("Enter an IP address or hostname and two different ports (1–65535)")])
        }
        if let port = controlPort, port == 0 || port == microphonePort || port == speakerPort {
            throw NSError(domain: "ShenglinAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: L("Choose a device port from 1 to 65535 that differs from the audio ports.")])
        }
        self.controlPort = controlPort
        self.host = name
        self.microphonePort = microphonePort
        self.speakerPort = speakerPort
    }

    static func valid(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 254 else { return false }
        if name.contains(":") {
            var ip = in6_addr()
            return inet_pton(AF_INET6, name, &ip) == 1
        }
        if name.allSatisfy({ $0.isNumber || $0 == "." }) {
            var ip = in_addr()
            return inet_pton(AF_INET, name, &ip) == 1
        }
        let dns = name.hasSuffix(".") ? name.dropLast() : name[...]
        return dns.utf8.count <= 253 && dns.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-" &&
            part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}

public typealias PeerNameClaim = RustNameClaim

public extension RustNameClaim {
    init(name: String, key: Data) { self = signName(name: name, key: key) }
    func valid(key: Data) -> Bool { validName(claim: self, key: key) }
}

// The same core errors can also describe audio failures. Only pairing operations
// should present them as a pairing problem.
public struct PairingError: Equatable, LocalizedError {
    fileprivate let cause: CoreError

    public static let invalidMessage = Self(cause: .InvalidMessage)
    public static let wrongSession = Self(cause: .WrongSession)
    public static let wrongCode = Self(cause: .WrongCode)
    public static let expired = Self(cause: .Expired)
    public static let wrongStep = Self(cause: .WrongStep)
    public static let cryptoFailed = Self(cause: .CryptoFailed)

    public var errorDescription: String? {
        switch cause {
        case .InvalidMessage: L("Invalid pairing message")
        case .WrongSession: L("Pairing sessions do not match")
        case .WrongCode: L("Incorrect code or modified pairing message")
        case .Expired: L("Pairing expired")
        case .WrongStep: L("Unexpected pairing step")
        case .CryptoFailed: L("Secure pairing failed")
        }
    }
}

private func pairingCall<T>(_ operation: () throws -> T) throws -> T {
    do { return try operation() }
    catch let error as CoreError { throw PairingError(cause: error) }
}

public enum PairingCode {
    public static func generate() throws -> String { try pairingCall { try pairingCode() } }
}

public final class PairingInitiator {
    private let core: RustPairingInitiator
    public var peerPlatform: PeerPlatform? { core.peerPlatform().flatMap(PeerPlatform.init(rawValue:)) }
    public var peerName: String? { core.peerName() }
    public var session: Data { core.session() }

    public init(code: String, initiatorName: String, platform: PeerPlatform? = nil, now: Date = Date()) throws {
        core = try pairingCall { try RustPairingInitiator(code: code, name: initiatorName,
                                                        platform: platform?.rawValue, now: now.timeIntervalSince1970) }
    }

    public var startFrame: PairingFrame { core.startFrame() }

    public func receiveOffer(_ frame: PairingFrame, now: Date = Date()) throws -> PairingFrame {
        try pairingCall { try core.receiveOffer(frame: frame, now: now.timeIntervalSince1970) }
    }

    public func receiveFinish(_ frame: PairingFrame, now: Date = Date()) throws -> Data {
        try pairingCall { try core.receiveFinish(frame: frame, now: now.timeIntervalSince1970) }
    }
}

public final class PairingResponder {
    private let core: RustPairingResponder
    public var peerPlatform: PeerPlatform? { core.peerPlatform().flatMap(PeerPlatform.init(rawValue:)) }
    public var session: Data { core.session() }
    public var offerFrame: PairingFrame { core.offerFrame() }
    public var confirmedKey: Data? { core.confirmedKey() }

    public init(start: PairingFrame, code: String, responderName: String,
                fallbackName: String = "iPad", platform: PeerPlatform? = nil, now: Date = Date()) throws {
        core = try pairingCall { try RustPairingResponder(start: start, code: code, name: responderName,
            fallbackName: fallbackName, platform: platform?.rawValue, now: now.timeIntervalSince1970) }
    }

    public func receiveConfirm(_ frame: PairingFrame, now: Date = Date()) throws -> PairingFrame {
        try pairingCall { try core.receiveConfirm(frame: frame, now: now.timeIntervalSince1970) }
    }
}

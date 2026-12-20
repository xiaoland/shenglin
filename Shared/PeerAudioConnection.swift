import Foundation
import Network
#if canImport(ShenglinRust)
import ShenglinRust
#endif

public enum MicrophoneProtocol {
    public static let service = "_shenglin-mic._tcp"
    public static func peerID(_ peer: PairedPeer) -> String { serviceName(key: peer.key) }
    public static func failure(_ message: String) -> NSError {
        NSError(domain: "ShenglinMicrophone", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    public static func sources(peer: PairedPeer) throws -> [PeerMicrophone] {
        let connection = PeerAudioConnection(); defer { connection.cancel() }
        try connection.connect(peer: peer); try connection.request(["operation": "list"])
        struct List: Decodable { let sources: [PeerMicrophone] }
        let sources = try JSONDecoder().decode(List.self, from: connection.response()).sources
        guard sources.count <= 64, sources.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 512 &&
            !$0.name.isEmpty && $0.name.utf8.count <= 256 && $0.sampleRate == 48000 && $0.channels == 1 }) else {
            throw failure(L("Invalid remote microphone list"))
        }
        return sources
    }
}

public func audioFailure(_ message: String) -> NSError {
    NSError(domain: "ShenglinAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

public enum PeerAudioKind: String, Sendable {
    case microphone, speaker

    public var service: String { self == .microphone ? MicrophoneProtocol.service : "_shenglin-spk._tcp" }
    public var label: String { self == .microphone ? L("Shared microphone") : L("Remote Speaker") }
    public func instanceName(for peer: PairedPeer, role: PeerRole) -> String { "\(serviceName(key: peer.key))-\(role.rawValue)" }
}

/// Only the authenticated speaker connection negotiates a return address.
/// The download carries a playback invitation, never permission to play.
public struct SpeakerInvitation: Equatable, Sendable {
    public let port: UInt16
    public let id: UUID

    public init(port: UInt16, id: UUID = UUID()) {
        self.port = port
        self.id = id
    }

    // Keep a second request ready while iPadOS schedules a replacement
    // for a just-consumed invitation. Never create unbounded downloads.
    public static let slots = ["inviteID", "nextInviteID"]

    public static func fields(_ invitations: [Self]) -> [String: String] {
        guard let first = invitations.first else { return [:] }
        var result = ["invitePort": String(first.port)]
        for (key, value) in zip(slots, invitations) { result[key] = value.id.uuidString }
        return result
    }

    public init?(request: [String: String], slot: String = "inviteID") {
        guard let port = request["invitePort"].flatMap(UInt16.init), port >= 1024,
              let id = request[slot].flatMap(UUID.init(uuidString:)) else { return nil }
        self.init(port: port, id: id)
    }

    public var path: String { "/speaker/\(id.uuidString)" }
    public var body: Data { Data(#"{"operation":"play","id":"\#(id.uuidString)"}"#.utf8) }

    public func url(from endpoint: NWEndpoint) -> URL? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        let address: String
        switch host {
        case .ipv4(let ip): address = "\(ip)"
        case .ipv6(let ip): address = "[\(ip)]"
        default: return nil
        }
        return URL(string: "http://\(address):\(port)\(path)")
    }
}

/// Media volume in ten-thousandths, transmitted big-endian only after both peers opt in.
public struct SpeakerLevel: Equatable {
    public let value: Int
    public var scalar: Float { Float(value) / 10_000 }

    public init?(_ scalar: Float) {
        guard (0...1).contains(scalar) else { return nil }
        value = Int((scalar * 10_000).rounded())
    }

    public init?(value: Int) {
        guard (0...10_000).contains(value) else { return nil }
        self.value = value
    }

    fileprivate init(frame: Data) throws {
        guard frame.count == 3,
              let level = Self(value: frame.dropFirst().reduce(0) { $0 * 256 + Int($1) }) else {
            throw audioFailure(L("Invalid audio control message"))
        }
        self = level
    }

    fileprivate func frame(_ type: UInt8) -> Data {
        Data([type, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
    }
}

/// Owned by the sender's network worker, never the real-time capture callback.
public final class SpeakerVolumeSync {
    public struct Controls: Equatable {
        public let level: SpeakerLevel
        public let muted: Bool
        public init(level: SpeakerLevel, muted: Bool) {
            self.level = level
            self.muted = muted
        }
    }

    private let read: () -> Controls?
    private let write: (Controls) -> Controls?
    private var baseline: Controls?
    private var lastEdit = 0
    private var inheritedMute: Bool
    var muted: Bool { baseline?.muted == true }

    private var target: SpeakerLevel? {
        guard let baseline else { return nil }
        return baseline.muted && !inheritedMute ? SpeakerLevel(value: 0) : baseline.level
    }

    public init(initial: SpeakerLevel, read: @escaping () -> Controls?, write: @escaping (Controls) -> Controls?) {
        self.read = read
        self.write = write
        // Screen Sharing may mute the device as soon as it becomes the default.
        // Respect that local mute without turning it into a volume edit on the iPad.
        inheritedMute = read()?.muted == true
        baseline = write(Controls(level: initial, muted: inheritedMute))
    }

    func change(for batch: Int) -> SpeakerLevel? {
        guard let baseline, let current = read(), current != baseline else { return nil }
        let previous = target
        self.baseline = current
        if !current.muted { inheritedMute = false }
        guard target != previous else { return nil }
        lastEdit = batch
        return target
    }

    func receive(_ level: SpeakerLevel, for batch: Int) {
        // A delayed receipt cannot undo a slider edit or a key press during the read.
        guard batch >= lastEdit else { return }
        if let baseline {
            guard target != level, read() == baseline else { return }
        }
        baseline = write(Controls(level: level, muted: inheritedMute))
    }
}

public enum SpeakerProtocol {
    public static let sampleRate = 48000
    public static let channels = 2
    public static let packetFrames = 960
    public static let packetBytes = packetFrames * channels * MemoryLayout<Float>.size
    public static let acknowledgementInterval = 4
    public static let acknowledgement = Data([3])

    // On a direct route the return path can stall for several hundred milliseconds.
    // Keep enough audio in flight to ride out a delayed receipt without starving the player.
    public enum Timing {
        case standard, directOpus
        var window: Int { self == .directOpus ? 8 : 3 }
        var prebuffer: Int { self == .directOpus ? window * acknowledgementInterval : 3 }
        var timeout: Double { self == .directOpus ? 3 : 1 }
    }

    public static func receipt(level: SpeakerLevel?) -> Data {
        level?.frame(3) ?? acknowledgement
    }

    public static func volumeCommand(from frame: Data) throws -> SpeakerLevel? {
        guard frame.first == 4 else { return nil }
        return try SpeakerLevel(frame: frame)
    }

    public static func play(over wire: PeerAudioConnection, packets: AudioPacketBuffer,
                            volume: SpeakerVolumeSync? = nil, encoder: SpeakerOpusEncoder? = nil,
                            timing: Timing = .standard,
                            acknowledged: () -> Void) throws {
        let silence = Data(count: packetBytes)
        let period = Double(packetFrames) / Double(sampleRate)
        var capturing = false
        var window = timing == .directOpus ? 1 : timing.window
        var batches = 0
        var receipts = 0
        while true {
            if let edit = volume?.change(for: batches + 1) { try wire.send(edit.frame(4)) }
            for _ in 0..<acknowledgementInterval {
                // Tap callbacks need not align with packet boundaries. Allow one
                // extra period for a partial packet, but keep idle silence paced.
                let deadline = Date().addingTimeInterval(capturing ? 2 * period : period)
                let packet = try packets.read(until: deadline)
                capturing = packet != nil
                // An idle tap can take seconds to fill the direct window. Confirm
                // the first idle group immediately, then pipeline from the first sample.
                if capturing { window = timing.window }
                let pcm = volume?.muted == true ? silence : packet ?? silence
                let frame = try encoder?.encode(pcm) ?? Data([2]) + pcm
                try wire.send(frame)
            }
            batches += 1
            if batches - receipts < window { continue }
            let receipt = try wire.next(timeout: timing.timeout)
            receipts += 1
            if let volume, receipt.first == 3, receipt.count == 3 {
                volume.receive(try SpeakerLevel(frame: receipt), for: receipts)
            } else if receipt != acknowledgement {
                throw audioFailure(L("Invalid playback acknowledgment"))
            }
            if receipts == 1 { acknowledged() }
        }
    }

    public static func pcm(from frame: Data) throws -> Data {
        guard frame.first == 2, frame.count == packetBytes + 1 else { throw audioFailure(L("Invalid speaker audio packet format")) }
        let pcm = frame.dropFirst()
        let finite = pcm.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).allSatisfy { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self).isFinite }
        }
        guard finite else { throw audioFailure(L("Invalid sample in speaker audio")) }
        return Data(pcm)
    }
}

/// One worker owns handshake, keys and sequence counters. Cancel may be called from
/// another thread. Network callbacks publish their results on the private serial queue.
public final class PeerAudioConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Shenglin.PeerAudio.Network")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var browser: NWBrowser?
    private var cancelled = false
    private var tx = Data(), rx = Data()
    private var sent: UInt64 = 0, received: UInt64 = 0

    private let kind: PeerAudioKind

    public init(kind: PeerAudioKind = .microphone) { self.kind = kind }
    deinit { cancel() }
    public func cancel() {
        lock.lock(); cancelled = true; let connection = connection; let browser = browser; lock.unlock()
        connection?.cancel()
        browser?.cancel()
    }
    private func checkCancelled() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw audioFailure(L("Audio connection closed")) }
    }
    public static func lanEndpoint(for result: NWBrowser.Result) -> NWEndpoint? {
        guard case .service(let name, let type, let domain, _) = result.endpoint,
              let interface = result.interfaces.first(where: { $0.type == .wifi || $0.type == .wiredEthernet }) else {
            return nil
        }
        return .service(name: name, type: type, domain: domain, interface: interface)
    }

    public func connect(peer: PairedPeer, discoveredEndpoint: NWEndpoint? = nil, waitingForWake: Bool = false) throws {
        if discoveredEndpoint == nil, let address = peer.effectiveAudioAddress {
            do { try startDirect(address) }
            catch {
                // The speaker agent already tracks LAN availability. For a mounted microphone
                // the selected address may be unreachable after returning to the LAN.
                guard kind == .microphone else { throw error }
                try startLAN(peer, endpoint: nil)
            }
        } else {
            try startLAN(peer, endpoint: discoveredEndpoint)
        }
        try authenticate(peer, waitingForWake: waitingForWake)
    }

    private var tcp: NWParameters {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        return parameters
    }

    private func startDirect(_ address: DirectAudioAddress) throws {
        let number = kind == .microphone ? address.microphonePort : address.speakerPort
        guard number > 0, let port = NWEndpoint.Port(rawValue: number) else { throw audioFailure(L("Invalid audio port")) }
        try start(NWConnection(host: .init(address.host), port: port, using: tcp))
    }

    private func startLAN(_ peer: PairedPeer, endpoint: NWEndpoint?) throws {
        try checkCancelled()
        let parameters = tcp
        parameters.prohibitedInterfaceTypes = [.cellular, .other, .loopback]
        parameters.includePeerToPeer = false
        let selected = try endpoint ?? discover(peer: peer, parameters: parameters)
        guard case .service(let name, let type, _, let interface?) = selected,
              name == kind.instanceName(for: peer, role: peer.localRole.remote),
              type.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == kind.service,
              interface.type == .wifi || interface.type == .wiredEthernet else {
            throw audioFailure(L("Audio service does not match the paired device"))
        }
        parameters.requiredInterface = interface
        try start(NWConnection(to: selected, using: parameters))
    }

    func connectControl(_ peer: PairedPeer) throws {
        guard peer.platform == .ipad, let address = peer.audioAddress,
              let number = address.controlPort, number > 0, let port = NWEndpoint.Port(rawValue: number)
        else { throw audioFailure(L("Device port not set")) }
        _ = try connectControl(peer, to: .hostPort(host: .init(address.host), port: port))
    }

    func connectControl(_ peer: PairedPeer, to endpoint: NWEndpoint) throws -> NWEndpoint? {
        guard peer.platform == .ipad else { throw PairingError.invalidMessage }
        let candidate = NWConnection(to: endpoint, using: tcp)
        try start(candidate)
        try authenticate(peer, service: "coordination")
        // A Bonjour service resolves to a socket address only after connecting.
        if case .hostPort = endpoint { return endpoint }
        return candidate.currentPath?.remoteEndpoint
    }

    private func authenticate(_ peer: PairedPeer, service: String? = nil, waitingForWake: Bool = false) throws {
        let domain = service ?? kind.rawValue
        let hello = try readJSONLine(timeout: waitingForWake ? 8 : 3)
        guard hello["version"] as? Int == 1, let raw = hello["nonce"] as? String,
              let server = Data(base64Encoded: raw), server.count == 32 else { throw audioFailure(L("Invalid audio protocol version or challenge")) }
        let client = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        tx = try audioSessionKey(key: peer.key, serverNonce: server, clientNonce: client, role: peer.localRole.rawValue)
        rx = try audioSessionKey(key: peer.key, serverNonce: server, clientNonce: client, role: peer.localRole.remote.rawValue)
        try write(JSONSerialization.data(withJSONObject: ["nonce": client.base64EncodedString(),
            "proof": authenticationSign(message: "\(domain)-open|1", key: tx)]) + Data([10]))
        let proof = try readJSONLine()
        guard let signature = proof["proof"] as? String,
              authenticationMatches(supplied: signature, expected: authenticationSign(message: "\(domain)-ready|1", key: rx)) else {
            throw audioFailure(L("%@ authentication failed", service == nil ? kind.label : L("Device")))
        }
    }

    /// Probe the authorized listener without starting media. Older peers omit volume.
    public struct Capabilities {
        public let volume: Bool
    }

    @discardableResult
    public func probe(peer: PairedPeer, invitations: [SpeakerInvitation] = [],
                      discoveredEndpoint: NWEndpoint? = nil) throws -> Capabilities {
        defer { cancel() }
        if let discoveredEndpoint { try startLAN(peer, endpoint: discoveredEndpoint) }
        else if let address = peer.effectiveAudioAddress { try startDirect(address) }
        else { throw audioFailure(L("No audio address configured")) }
        try authenticate(peer)
        var fields = kind == .speaker && peer.platform == .ipad ? SpeakerInvitation.fields(invitations) : [:]
        fields["operation"] = "probe"
        try request(fields)
        let reply = try JSONSerialization.jsonObject(with: response()) as? [String: Bool]
        guard reply?["available"] == true else { throw audioFailure(L("The other device did not confirm access")) }
        return Capabilities(volume: reply?["volume"] == true)
    }

    private func discover(peer: PairedPeer, parameters: NWParameters) throws -> NWEndpoint {
        let browser = NWBrowser(for: .bonjour(type: kind.service, domain: nil), using: parameters)
        let found = DispatchSemaphore(value: 0)
        var endpoint: NWEndpoint?
        var browseFailure: Error?
        let expected = kind.instanceName(for: peer, role: peer.localRole.remote)
        browser.browseResultsChangedHandler = { results, _ in
            guard endpoint == nil else { return }
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint, name == expected,
                   let candidate = Self.lanEndpoint(for: result) {
                    endpoint = candidate
                    found.signal(); break
                }
            }
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let error): browseFailure = error; found.signal()
            case .cancelled: found.signal()
            default: break
            }
        }
        lock.lock()
        if cancelled { lock.unlock(); throw audioFailure(L("Audio connection closed")) }
        self.browser = browser
        browser.start(queue: queue)
        lock.unlock()
        let discovered = found.wait(timeout: .now() + 5) == .success
        browser.cancel()
        lock.lock(); self.browser = nil; lock.unlock()
        try checkCancelled()
        let selected = try queue.sync { if let browseFailure { throw browseFailure }; return endpoint }
        guard discovered, let selected else { throw audioFailure(L("Could not find %@. Make sure the device is online, the feature is on and this Mac has access.", kind.label)) }
        return selected
    }

    private func start(_ candidate: NWConnection) throws {
        lock.lock(); connection = candidate; let stopped = cancelled; lock.unlock()
        if stopped { candidate.cancel(); throw audioFailure(L("Audio connection closed")) }
        let ready = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>?
        candidate.stateUpdateHandler = { state in
            guard result == nil else { return }
            switch state {
            case .ready: result = .success(()); ready.signal()
            case .failed(let error): result = .failure(error); ready.signal()
            case .cancelled: result = .failure(audioFailure(L("Audio connection closed"))); ready.signal()
            default: break
            }
        }
        candidate.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { candidate.cancel(); throw audioFailure(L("Audio connection timed out")) }
        try queue.sync { try result!.get() }
    }

    /// Accept only an already-authorized peer; the caller owns revocation and connection limits.
    public func accept(_ candidate: NWConnection, peer: PairedPeer, direct: Bool = false) throws {
        try start(candidate)
        if direct {
            guard peer.directAudioPort != nil && peer.platform == .mac else { throw audioFailure(L("Invalid cross-network audio port")) }
        } else {
            guard let path = candidate.currentPath,
                  path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) else {
                throw audioFailure(L("Audio is restricted to LAN connections"))
            }
        }
        try proveIdentity(peer, domain: kind.rawValue)
    }

    func acceptControl(_ candidate: NWConnection, peer: PairedPeer) throws {
        guard peer.platform == .mac else { throw PairingError.invalidMessage }
        try start(candidate)
        try proveIdentity(peer, domain: "coordination")
    }

    private func proveIdentity(_ peer: PairedPeer, domain: String) throws {
        let server = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        try write(JSONSerialization.data(withJSONObject: ["version": 1, "nonce": server.base64EncodedString()]) + Data([10]))
        let hello = try readJSONLine()
        guard let raw = hello["nonce"] as? String, let client = Data(base64Encoded: raw), client.count == 32,
              let proof = hello["proof"] as? String else { throw audioFailure(L("Invalid audio authentication message")) }
        tx = try audioSessionKey(key: peer.key, serverNonce: server, clientNonce: client, role: peer.localRole.rawValue)
        rx = try audioSessionKey(key: peer.key, serverNonce: server, clientNonce: client, role: peer.localRole.remote.rawValue)
        guard authenticationMatches(supplied: proof, expected: authenticationSign(message: "\(domain)-open|1", key: rx)) else {
            throw audioFailure(L("%@ authentication failed", domain == "coordination" ? L("Device") : kind.label))
        }
        try write(JSONSerialization.data(withJSONObject: ["proof": authenticationSign(message: "\(domain)-ready|1", key: tx)]) + Data([10]))
    }

    public func send(_ frame: Data) throws {
        guard (1...16384).contains(frame.count) else { throw audioFailure(L("Invalid audio frame length")) }
        let record = try audioSeal(key: tx, sequence: sent, plaintext: frame); sent += 1
        var size = UInt32(record.count).bigEndian
        try write(withUnsafeBytes(of: &size) { Data($0) } + record, timeout: frame.first == 2 || frame.first == 5 ? 0.3 : 2)
    }
    public func respond(_ value: [String: Any]) throws {
        try send(Data([1]) + JSONSerialization.data(withJSONObject: value))
    }

    private func write(_ data: Data, timeout: Double = 2) throws {
        try checkCancelled()
        guard let connection else { throw audioFailure(L("Audio disconnected")) }
        let done = DispatchSemaphore(value: 0)
        var failure: NWError?
        connection.send(content: data, completion: .contentProcessed { error in failure = error; done.signal() })
        guard done.wait(timeout: .now() + timeout) == .success else { cancel(); throw audioFailure(L("Audio send timed out")) }
        if let failure = queue.sync(execute: { failure }) { throw failure }
    }
    private func read(_ length: Int, timeout: Double = 3) throws -> Data {
        try checkCancelled()
        guard let connection else { throw audioFailure(L("Audio disconnected")) }
        let done = DispatchSemaphore(value: 0)
        var output = Data(), failure: Error?
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
            output = data ?? Data(); failure = error; done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { cancel(); throw audioFailure(L("Audio receive timed out")) }
        return try queue.sync {
            if let failure { throw failure }
            guard output.count == length else { throw audioFailure(L("Audio connection interrupted")) }
            return output
        }
    }
    private func readJSONLine(timeout: Double = 3) throws -> [String: Any] {
        var data = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while data.count <= 1024 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw audioFailure(L("Audio authentication timed out")) }
            let byte = try read(1, timeout: remaining)
            if byte[0] == 10 {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
                return object
            }
            data.append(byte)
        }
        throw audioFailure(L("Invalid audio control message"))
    }
    public func request(_ value: [String: String]) throws {
        try respond(value)
    }
    public func next(timeout: Double = 3) throws -> Data {
        let header = try read(4, timeout: timeout)
        let count = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard (17...16400).contains(count) else { throw audioFailure(L("Invalid audio frame length")) }
        let result = try audioOpen(key: rx, sequence: received, ciphertext: read(Int(count), timeout: timeout))
        received += 1
        try Self.checkRemoteError(result)
        return result
    }
    static func checkRemoteError(_ frame: Data) throws {
        if frame.first == 1,
           let object = try? JSONSerialization.jsonObject(with: frame.dropFirst()) as? [String: Any],
           let message = object["error"] as? String, !message.isEmpty, message.utf8.count <= 512 {
            throw audioFailure(L("Remote device: %@", message))
        }
    }

    public func response() throws -> Data {
        let frame = try next()
        guard frame.first == 1 else { throw audioFailure(L("Invalid audio response")) }
        return frame.dropFirst()
    }

}

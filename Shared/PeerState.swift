import Foundation
#if canImport(ShenglinRust)
import ShenglinRust
#endif

public enum PeerResult {
    public static func message(_ result: String, device: String) -> String {
        switch result {
        case "applied": L("%@ volume lowered", device)
        case "restored", "restoring": L("Restoring %@ volume", device)
        case "alreadyRestored": L("%@ volume unchanged", device)
        case "alreadyQuiet", "alreadyBelowTarget": L("%@ volume already within limit", device)
        case "preservedManualOrRoute", "preservedManual": L("Kept your volume or output selection")
        case "paused": L("%@ paused coordination", device)
        case "outsideSpace": L("%@ does not meet proximity requirements", device)
        case "unknown": L("%@ recording status unavailable", device)
        case "protectedLocal": L("%@ is using local input. Local output unchanged.", device)
        case "partialOutput": L("%@ adjusted supported outputs only", device)
        case "outputRouted": L("%@ is streaming system audio. Local app volume adjustments paused.", device)
        case "selectiveApplied": L("%@ lowered other apps and kept audio from input apps", device)
        case "readFailed", "readFailedAfterSet", "setFailed", "restoreFailed", "unsupported", "outputUnsupported":
            L("Could not adjust volume on %@", device)
        case "stalePairing": L("Verify pairing with %@ again", device)
        default: L("Unexpected response from %@", device)
        }
    }
}

public enum PeerTiming {
    // Renew well before expiry; the receiver's own clock bounds a lost connection.
    public static let leaseSeconds: Int64 = 20
    public static let renewalSeconds: TimeInterval = 5
    // Paired devices can cross an integer-second boundary at different times.
    // The receiver still caps accepted quiet demand at its own 20-second lease.
    public static let clockSkewToleranceSeconds: Int64 = 5
}

public enum NetworkScope: String, Codable, CaseIterable, Sendable {
    case wifi
    case lan

    public func allows(lanVerified: Bool, wifiVerified: Bool) -> Bool {
        networkScopeAllows(wifiOnly: self == .wifi, lanVerified: lanVerified, wifiVerified: wifiVerified)
    }
}

public enum SpaceMode: String, Codable, CaseIterable, Hashable {
    case nearbyOrWiFi
    case nearbyAndWiFi
    case bluetoothOnly
    case networkOnly

    public var title: String {
        switch self {
        case .nearbyOrWiFi: L("Bluetooth or network")
        case .nearbyAndWiFi: L("Bluetooth and network")
        case .bluetoothOnly: L("Bluetooth only")
        case .networkOnly: L("Network only")
        }
    }

    public var requiresBluetooth: Bool { self == .nearbyAndWiFi || self == .bluetoothOnly }

    fileprivate func evidence(_ ble: Bool, _ network: Bool) -> (Bool, Bool) {
        (self != .networkOnly && ble, self != .bluetoothOnly && network)
    }

    public func allows(ble: Bool, wifi: Bool) -> Bool {
        let (bluetooth, network) = evidence(ble, wifi)
        return spacePredicate(requireBoth: self == .nearbyAndWiFi, ble: bluetooth, network: network)
    }
}

public struct SpaceGate {
    private var lastAllowedAt: Int64?
    public var allowed: Bool { lastAllowedAt != nil }

    public init() {}

    public mutating func reset() { lastAllowedAt = nil }

    public mutating func allows(_ mode: SpaceMode, ble: Bool, wifi: Bool, at now: Int64) -> Bool {
        lastAllowedAt = spaceLease(last: lastAllowedAt, observed: mode.allows(ble: ble, wifi: wifi), now: now)
        return allowed
    }
}

// BLE carries a bare signed record. LAN carries the same record in a tagged frame.
public typealias PeerQuietUpdate = PeerUpdate
public typealias PeerStateAck = PeerAck

// BLE and LAN deliver the same state. Each transport still verifies its own connection.
public struct PeerExchange {
    public let key: Data
    public let role: PeerRole
    public let local: () -> PeerQuietUpdate
    let receive: (PeerQuietUpdate) -> (String, Int64?)
    public var receiveAck: (PeerStateAck) -> Void = { _ in }

    public func reply(to update: PeerQuietUpdate) -> PeerStateAck {
        let (result, target) = receive(update)
        return PeerStateAck(origin: role.rawValue, revision: update.revision, quiet: update.quiet,
                            result: result, targetMilli: target, key: key)
    }
}

public extension PeerUpdate {
    init(origin: String, revision: UInt64, quiet: Bool, known: Bool = true, validUntil: Int64,
         targetMilli: Int64? = nil, key: Data) {
        self = signUpdate(origin: origin, revision: revision, quiet: quiet, known: known,
                          validUntil: validUntil, targetMilli: targetMilli, key: key)
    }

    init(wire: Data) throws { self = try decodeUpdate(json: wireText(wire)) }
    var wire: Data { Data(encodeUpdate(value: self).utf8) }

    func valid(key: Data, expectedOrigin: String, now: Int64) -> Bool {
        validUpdate(update: self, key: key, expectedOrigin: expectedOrigin, now: now)
    }
}

public extension PeerAck {
    init(origin: String, revision: UInt64, quiet: Bool, result: String,
         targetMilli: Int64? = nil, key: Data) {
        self = signAck(origin: origin, revision: revision, quiet: quiet, result: result,
                       targetMilli: targetMilli, key: key)
    }

    init(wire: Data) throws { self = try decodeAck(json: wireText(wire)) }
    var wire: Data { Data(encodeAck(value: self).utf8) }

    func valid(key: Data, expectedOrigin: String) -> Bool {
        validAck(ack: self, key: key, expectedOrigin: expectedOrigin)
    }
}

// One live ledger per device. Snapshots are values used only for storage and inspection.
final class PeerDemandLedger {
    private static let key = "peerDemandLedgerV3"
    private let defaults: UserDefaults?
    private let core = DemandLedger()
    var snapshot: LedgerSnapshot { core.snapshot() }
    var manualTakeover: Bool { snapshot.manualTakeover }

    init(_ defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.key), let saved = try? JSONDecoder().decode(LedgerSnapshot.self, from: data) {
            core.loadSnapshot(snapshot: saved)
        }
    }

    func activeCount(at now: Int64) -> UInt32 { core.activeCount(now: now) }
    func demand(at now: Int64) -> QuietDemand { core.demand(now: now) }

    private func save() {
        if let defaults, let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: Self.key) }
    }

    func takeOver(at now: Int64) {
        guard demand(at: now) == .automatic else { return }
        core.takeOver(now: now)
        save()
    }

    private func commit(_ change: RustQuietChange) -> RustQuietChange {
        if change.transition != .unchanged { save() }
        return change
    }

    func expire(at now: Int64) -> QuietTransition { commit(core.expire(now: now)).transition }

    func accept(_ update: PeerQuietUpdate, from source: String, expectedOrigin: String,
                key: Data, at now: Int64, responding: Bool = true) -> RustQuietChange {
        commit(core.accept(update: update, source: source, expectedOrigin: expectedOrigin,
                           key: key, now: now, responding: responding))
    }

    func stopResponding(to source: String? = nil, at now: Int64) -> QuietTransition {
        commit(core.stopResponding(source: source, now: now)).transition
    }
}

/// Native transports retain connection ownership; Rust verifies signed evidence and its lease.
public typealias PeerLinkProof = LinkProof

public extension LinkProof {
    convenience init() { self.init(firstDeadlineMs: nil) }
    private var elapsed: Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }
    var verified: Bool {
        if case .verified = phase(elapsedMillis: elapsed) { return true }
        return false
    }
    func accept(_ ack: PeerStateAck, key: Data, remoteOrigin: String) -> Bool {
        accept(ack: ack, key: key, remoteOrigin: remoteOrigin,
               wallSeconds: Int64(Date().timeIntervalSince1970), elapsedMillis: elapsed)
    }
    func accept(_ update: PeerQuietUpdate, key: Data, remoteOrigin: String, now: Int64) -> Bool {
        acceptUpdate(update: update, key: key, remoteOrigin: remoteOrigin, wallSeconds: now, elapsedMillis: elapsed)
    }
}

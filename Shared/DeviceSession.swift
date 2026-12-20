import Foundation
#if canImport(ShenglinRust)
import ShenglinRust
#endif

// One authenticated relationship may have several independent transport proofs.
@MainActor class DeviceSession {
    enum Activation: Equatable {
        case active, waitingForLink, waitingForAck(until: Date)
    }

    let id: String
    private(set) var peer: PairedPeer
    private(set) var activation: Activation
    var lan: WiFiPeer?
    var lanIssue: String?
    var control: DirectCoordination?
    private var gate = SpaceGate()
    var allowed: Bool { gate.allowed }
    var pending: Bool { activation != .active }

    init(_ peer: PairedPeer, activation: Activation = .active) {
        self.id = sourceID(for: peer.key)
        self.peer = peer
        self.activation = activation
    }

    func activate(_ saved: PairedPeer) {
        precondition(saved.key == peer.key)
        peer = saved
        activation = .active
    }

    func change(_ setting: PairingStore.Setting) throws {
        switch (activation, setting) {
        case (.active, _):
            peer = try PairingStore.change(setting, for: peer.key)
            if case .remoteDucking(false) = setting { control?.revoke() }
        #if os(macOS)
        // BLE learns these before its first ACK commits the pairing.
        case (.waitingForAck, .name(let name)): peer.name = name
        case (.waitingForAck, .peripheral(let id)): peer.peripheralID = id
        #endif
        default: throw PairingError.invalidMessage
        }
    }

    func refreshSpace(_ mode: SpaceMode?, ble: Bool, reset: Bool, at now: Int64) -> Bool {
        let previous = allowed
        if let mode, !pending {
            if reset { gate.reset() }
            _ = gate.allows(mode, ble: ble, wifi: lan?.inScope == true, at: now)
        } else { gate.reset() }
        return previous != allowed
    }

    func state(_ activity: @autoclosure () -> LocalActivity, revision: UInt64, targetMilli: Int64? = nil) -> PeerQuietUpdate {
        signed(allowed ? activity() : .released, revision: revision, targetMilli: targetMilli)
    }

    enum Path { case nearby, direct }
    enum Refusal: String { case paused, outsideSpace, stalePairing }

    func receive(_ update: PeerQuietUpdate, via path: Path, enabled: Bool, at now: Int64,
                 ledger: PeerDemandLedger) -> (refusal: Refusal?, change: RustQuietChange) {
        let refusal: Refusal? = if pending { .stalePairing }
            else if !enabled { .paused }
            else if path == .nearby && !allowed { .outsideSpace }
            else { nil }
        let source = path == .nearby ? id : DirectCoordination.source(id)
        return (refusal, ledger.accept(update, from: source, expectedOrigin: peer.localRole.remote.rawValue,
                                       key: peer.key, at: now, responding: refusal == nil))
    }

    func directRequest(recording: Bool?, revision: @autoclosure () -> UInt64) -> PeerQuietUpdate? {
        guard recording != false else { return nil }
        return signed(.monitoring(recording: recording), revision: revision(), targetMilli: nil)
    }

    private func signed(_ activity: LocalActivity, revision: UInt64, targetMilli: Int64?) -> PeerQuietUpdate {
        localUpdate(origin: peer.localRole.rawValue, revision: revision, activity: activity,
                    now: Int64(Date().timeIntervalSince1970), targetMilli: targetMilli, key: peer.key)
    }

    func stop() {
        lan?.stop()
        control?.stop()
    }
}

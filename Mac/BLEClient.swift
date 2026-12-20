import CoreBluetooth
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

enum BLEConnectionState {
    case message(String)
    case connected(PeerLinkProof)

    var text: String {
        switch self {
        case .message(let text): text
        case .connected(let proof): proof.verified ? L("Connected") : L("Connected. Confirming control.")
        }
    }

    var isReady: Bool {
        guard case .connected(let proof) = self else { return false }
        return proof.verified
    }
}

final class BLEClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let serviceID = CBUUID(string: BLEIdentifiers.service)
    private let pairServiceID = CBUUID(string: BLEIdentifiers.pairingService)
    private let pairInfoID = CBUUID(string: BLEIdentifiers.pairingInfo)
    private let stateWriteID = CBUUID(string: BLEIdentifiers.stateWrite)
    private let stateAckID = CBUUID(string: BLEIdentifiers.stateAck)
    private let peerStateID = CBUUID(string: BLEIdentifiers.peerState)
    private let peerAckWriteID = CBUUID(string: BLEIdentifiers.peerAckWrite)
    private let key: Data
    private let localRole: PeerRole
    private let localUpdate: () -> PeerQuietUpdate
    private let targetPeripheralID: UUID?
    private let rediscoverPeripheral: Bool
    private let otherAuthenticatedPeripherals: () -> Set<UUID>
    private var attempt = 0
    var authenticatedPeripheralID: UUID? { linkProof.verified ? peripheral?.identifier : nil }
    private var loggedDiscoveries = Set<UUID>()
    private let onStatus: (BLEConnectionState) -> Void
    private let onPeerAck: (PeerStateAck) -> Void
    private let onPeerState: (PeerQuietUpdate) -> String
    private let onAuthenticated: (UUID) -> Void
    private let onPeerName: (String) -> Void
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private struct Channels {
        let write, ack, state, reply: CBCharacteristic
    }
    private var channels: Channels?
    private var pairInfoCharacteristic: CBCharacteristic?
    private var reportedName: String?
    private let linkProof = PeerLinkProof()
    private var pendingPeer: PeerQuietUpdate?
    private var peerTimer: Timer?
    private var peerReadAt: Date?
    private var pollTick = 0
    private var stopped = false
    private var skippedPeripherals = [UUID: Date]()
    init(key: Data, targetPeripheralID: UUID? = nil, rediscoverPeripheral: Bool = false,
         otherAuthenticatedPeripherals: @escaping () -> Set<UUID> = { [] }, localRole: PeerRole = .initiator,
         localUpdate: @escaping () -> PeerQuietUpdate,
         onStatus: @escaping (BLEConnectionState) -> Void = { _ in },
         onPeerAck: @escaping (PeerStateAck) -> Void = { _ in },
         onPeerState: @escaping (PeerQuietUpdate) -> String = { _ in "unsupported" },
         onAuthenticated: @escaping (UUID) -> Void = { _ in },
         onPeerName: @escaping (String) -> Void = { _ in }) {
        self.key = key
        self.localRole = localRole
        self.localUpdate = localUpdate
        self.targetPeripheralID = targetPeripheralID
        self.rediscoverPeripheral = rediscoverPeripheral
        self.otherAuthenticatedPeripherals = otherAuthenticatedPeripherals
        self.onStatus = onStatus
        self.onPeerAck = onPeerAck
        self.onPeerState = onPeerState
        self.onAuthenticated = onAuthenticated
        self.onPeerName = onPeerName
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    private func report(_ message: String) {
        NSLog("BLE %@", message)
        print("\(Date().timeIntervalSince1970) \(message)")
        fflush(stdout)
    }

    private func resetLink() {
        channels = nil
        pendingPeer = nil
        linkProof.clear()
        peerTimer?.invalidate()
        peerTimer = nil
        peerReadAt = nil
        pairInfoCharacteristic = nil
        reportedName = nil
    }

    func stop() {
        stopped = true
        resetLink()
        central.stopScan()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard !stopped else { return }
        if manager.state == .poweredOn {
            report("BLUETOOTH ready; scanning target=\(targetPeripheralID?.uuidString ?? "any")")
            onStatus(.message(L("Looking for paired devices")))
            scanForPeer()
        } else {
            resetLink()
            peripheral = nil
            report("BLUETOOTH unavailable state=\(manager.state.rawValue)")
            onStatus(.message(manager.state == .unauthorized ? L("Bluetooth permission denied on Mac") : L("Bluetooth unavailable on Mac")))
        }
    }

    private func scanForPeer() {
        let connected = central.retrieveConnectedPeripherals(withServices: [serviceID]).sorted {
            $0.identifier == targetPeripheralID && $1.identifier != targetPeripheralID
        }
        report("SCAN target=\(targetPeripheralID?.uuidString ?? "any") systemConnected=\(connected.map { $0.identifier.uuidString }.joined(separator: ","))")
        central.scanForPeripherals(withServices: [serviceID])
        // A system-connected peripheral may no longer advertise. It must still complete
        // this central's connection and the same signed-key proof as a scanned candidate.
        for found in connected {
            centralManager(central, didDiscover: found, advertisementData: [:], rssi: 0)
        }
    }

    func centralManager(_ manager: CBCentralManager, didDiscover found: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if loggedDiscoveries.insert(found.identifier).inserted {
            report("DISCOVERED id=\(found.identifier) target=\(targetPeripheralID?.uuidString ?? "any")")
        }
        guard !stopped, peripheral == nil,
              (skippedPeripherals[found.identifier] ?? .distantPast) < Date(),
              !otherAuthenticatedPeripherals().contains(found.identifier),
              targetPeripheralID == nil || found.identifier == targetPeripheralID || rediscoverPeripheral else { return }
        peripheral = found
        attempt += 1
        let currentAttempt = attempt
        manager.stopScan()
        report("DISCOVERED; connecting")
        onStatus(.message(L("Connecting")))
        manager.connect(found)
        if rediscoverPeripheral {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak found] in
                guard let self, let found, !self.stopped, self.peripheral === found, self.attempt == currentAttempt, !self.linkProof.verified else { return }
                self.central.cancelPeripheralConnection(found)
            }
        }
    }

    func centralManager(_ manager: CBCentralManager, didConnect found: CBPeripheral) {
        guard peripheral === found else { return }
        guard !stopped else { manager.cancelPeripheralConnection(found); return }
        report("CONNECTED; discovering service")
        onStatus(.message(L("Connected. Verifying service.")))
        found.delegate = self
        found.discoverServices([serviceID, pairServiceID])
    }

    func centralManager(_ manager: CBCentralManager, didFailToConnect found: CBPeripheral, error: Error?) {
        reconnect(found, message: L("Connection failed. Retrying…"))
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral found: CBPeripheral, error: Error?) {
        reconnect(found, message: L("Connection lost. Reconnecting…"))
    }

    private func reconnect(_ found: CBPeripheral, message: String) {
        guard peripheral === found, !stopped else { return }
        let verified = linkProof.verified
        resetLink()
        report(message)
        onStatus(.message(message))
        if !rediscoverPeripheral && (targetPeripheralID != nil || verified) {
            central.connect(found)
            return
        }
        // Android identifiers can rotate. Avoid blocking discovery on a rejected candidate.
        if !verified { skippedPeripherals[found.identifier] = Date().addingTimeInterval(30) }
        peripheral = nil
        scanForPeer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 31) { [weak self] in
            guard let self, !self.stopped, self.peripheral == nil else { return }
            self.central.stopScan()
            self.scanForPeer()
        }
    }

    func peripheral(_ found: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === found, !stopped else { return }
        if let error { report("SERVICE ERROR \(error)"); onStatus(.message(L("Service discovery failed. Reconnecting…"))); central.cancelPeripheralConnection(found); return }
        for service in found.services ?? [] where service.uuid == serviceID {
            found.discoverCharacteristics([stateWriteID, stateAckID, peerStateID, peerAckWriteID], for: service)
        }
        for service in found.services ?? [] where service.uuid == pairServiceID {
            found.discoverCharacteristics([pairInfoID], for: service)
        }
    }

    func peripheral(_ found: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === found, !stopped else { return }
        if service.uuid == pairServiceID {
            pairInfoCharacteristic = service.characteristics?.first(where: { $0.uuid == pairInfoID })
            if let pairInfoCharacteristic { found.readValue(for: pairInfoCharacteristic) }
            return
        }
        func channel(_ id: CBUUID) -> CBCharacteristic? { service.characteristics?.first { $0.uuid == id } }
        guard error == nil, let write = channel(stateWriteID), let ack = channel(stateAckID),
              let state = channel(peerStateID), let reply = channel(peerAckWriteID) else {
            report("SERVICE INCOMPLETE")
            onStatus(.message(L("Incomplete service. Reconnecting…")))
            central.cancelPeripheralConnection(found)
            return
        }
        channels = Channels(write: write, ack: ack, state: state, reply: reply)
        found.setNotifyValue(true, for: ack)
        found.setNotifyValue(true, for: state)
    }

    func peripheral(_ found: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === found, !stopped, let channels else { return }
        if characteristic === channels.state {
            if error == nil, characteristic.isNotifying { readPeerState() }
            return
        }
        guard characteristic === channels.ack else { return }
        if let error { report("ACK SUBSCRIPTION FAILED \(error)"); onStatus(.message(L("Could not subscribe to acknowledgments. Reconnecting…"))); central.cancelPeripheralConnection(found); return }
        guard characteristic.isNotifying else { return }
        report("READY; reconciling current input state")
        onStatus(.connected(linkProof))
        sendCurrentState()
        peerTimer?.invalidate()
        pollTick = 0
        peerTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !self.stopped else { return }
            self.readPeerState()
            self.pollTick += 1
            guard self.pollTick >= Int(PeerTiming.renewalSeconds) else { return }
            self.pollTick = 0
            self.sendCurrentState()
            if let info = self.pairInfoCharacteristic { self.peripheral?.readValue(for: info) }
        }
    }

    private func readPeerState() {
        guard let found = peripheral, let peerState = channels?.state,
              peerReadAt.map({ Date().timeIntervalSince($0) >= 3 }) ?? true else { return }
        peerReadAt = Date()
        found.readValue(for: peerState)
    }

    func sendCurrentState() {
        guard !stopped, let found = peripheral, let write = channels?.write else { return }
        let update = localUpdate()
        pendingPeer = update
        linkProof.sent(update: update)
        found.writeValue(update.wire, for: write, type: .withResponse)
        report("PEER STATE rev=\(update.revision) quiet=\(update.quiet)")
        schedulePeerAckRead(revision: update.revision)
    }

    private func schedulePeerAckRead(revision: UInt64, retries: Int = 4) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, let pending = self.pendingPeer, pending.revision == revision,
                  !self.stopped, let found = self.peripheral, let ack = self.channels?.ack else { return }
            if retries == 0 || pending.validUntil <= Int64(Date().timeIntervalSince1970) {
                self.report("NO PEER ACK rev=\(revision)")
                self.onStatus(.message(L("Status unconfirmed. Reconnecting…")))
                self.pendingPeer = nil
                self.central.cancelPeripheralConnection(found)
                return
            }
            found.readValue(for: ack)
            self.schedulePeerAckRead(revision: revision, retries: retries - 1)
        }
    }

    func peripheral(_ found: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === found, !stopped else { return }
        if let error { report("GATT WRITE FAILED \(error)"); onStatus(.message(L("Send failed. Reconnecting…"))); central.cancelPeripheralConnection(found) }
        else { report("GATT write accepted; awaiting application ACK") }
    }

    func peripheral(_ found: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === found, !stopped else { return }
        if characteristic === pairInfoCharacteristic {
            if error == nil, let data = characteristic.value,
               let info = try? PairingFrame(wire: data),
               info.version == 3, info.kind == .info,
               let name = info.name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty, name.count <= 32 {
                reportedName = name
                if linkProof.verified { onPeerName(name) }
            }
            return
        }
        guard let channels else { return }
        if characteristic === channels.state {
            peerReadAt = nil
            guard error == nil, let data = characteristic.value,
                  let update = try? PeerQuietUpdate(wire: data),
                  update.valid(key: key, expectedOrigin: localRole.remote.rawValue,
                               now: Int64(Date().timeIntervalSince1970)) else { return }
            let result = onPeerState(update)
            let ack = PeerStateAck(origin: localRole.rawValue, revision: update.revision,
                                   quiet: update.quiet, result: result, key: key)
            found.writeValue(ack.wire, for: channels.reply, type: .withResponse)
            return
        }
        if characteristic === channels.ack, error == nil, let data = characteristic.value,
           let ack = try? PeerStateAck(wire: data),
           let pendingPeer, ack.revision == pendingPeer.revision,
           linkProof.accept(ack, key: key, remoteOrigin: localRole.remote.rawValue) {
            report("PEER ACK rev=\(ack.revision) result=\(ack.result)")
            self.pendingPeer = nil
            onStatus(.connected(linkProof))
            onAuthenticated(found.identifier)
            if let reportedName { onPeerName(reportedName) }
            onPeerAck(ack)
        }
    }
}

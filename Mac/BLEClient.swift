import CoreBluetooth
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

enum BLEConnectionState {
    case message(String)
    case awaitingAck
    case ready

    var text: String {
        switch self {
        case .message(let text): text
        case .awaitingAck: L("Connected. Confirming control.")
        case .ready: L("Connected")
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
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
    private let localUpdate: (() -> PeerQuietUpdate)?
    private let targetPeripheralID: UUID?
    private let rediscoverPeripheral: Bool
    private let otherAuthenticatedPeripherals: () -> Set<UUID>
    private var attempt = 0
    var authenticatedPeripheralID: UUID? { authenticated ? peripheral?.identifier : nil }
    private var loggedDiscoveries = Set<UUID>()
    private let onStatus: (BLEConnectionState) -> Void
    private let onPeerAck: (PeerStateAck) -> Void
    private let onPeerState: (PeerQuietUpdate, @escaping (String) -> Void) -> Void
    private let onAuthenticated: (UUID) -> Void
    private let onPeerName: (String) -> Void
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var stateWriteCharacteristic: CBCharacteristic?
    private var stateAckCharacteristic: CBCharacteristic?
    private var peerStateCharacteristic: CBCharacteristic?
    private var peerAckWriteCharacteristic: CBCharacteristic?
    private var pairInfoCharacteristic: CBCharacteristic?
    private var reportedName: String?
    private let linkProof = PeerLinkProof()
    private var pendingPeer: PeerQuietUpdate?
    private var peerTimer: Timer?
    private var peerReadAt: Date?
    private var pollTick = 0
    private var retryCount = 0
    private var stopped = false
    private var authenticated = false
    private var skippedPeripherals = [UUID: Date]()
    private(set) var desiredQuiet = false
    private var desiredKnown = true
    private var desiredTargetMilli: Int?

    init(key: Data, targetPeripheralID: UUID? = nil, rediscoverPeripheral: Bool = false,
         otherAuthenticatedPeripherals: @escaping () -> Set<UUID> = { [] }, localRole: PeerRole = .initiator,
         localUpdate: (() -> PeerQuietUpdate)? = nil,
         onStatus: @escaping (BLEConnectionState) -> Void = { _ in },
         onPeerAck: @escaping (PeerStateAck) -> Void = { _ in },
         onPeerState: @escaping (PeerQuietUpdate, @escaping (String) -> Void) -> Void = { _, done in done("unsupported") },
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

    func setDesired(_ quiet: Bool, known: Bool = true) {
        guard quiet != desiredQuiet || known != desiredKnown else { return }
        desiredQuiet = quiet
        desiredKnown = known
        report("DESIRED quiet=\(quiet)")
        if stateWriteCharacteristic != nil { sendCurrentState() }
    }

    func setTargetMilli(_ target: Int) {
        guard (0...500).contains(target), target != desiredTargetMilli else { return }
        desiredTargetMilli = target
        if stateWriteCharacteristic != nil { sendCurrentState() }
    }

    func confirmTargetMilli(_ target: Int?) {
        if desiredTargetMilli == target { desiredTargetMilli = nil }
    }

    func stop() {
        stopped = true
        pendingPeer = nil
        linkProof.clear()
        peerTimer?.invalidate()
        peerReadAt = nil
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
        authenticated = false
        attempt += 1
        let currentAttempt = attempt
        manager.stopScan()
        report("DISCOVERED; connecting")
        onStatus(.message(L("Connecting")))
        manager.connect(found)
        if rediscoverPeripheral {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak found] in
                guard let self, let found, !self.stopped, self.peripheral === found, self.attempt == currentAttempt, !self.authenticated else { return }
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
        guard peripheral === found else { return }
        guard !stopped else { return }
        report("CONNECT FAILED \(String(describing: error))")
        onStatus(.message(L("Connection failed. Retrying…")))
        if rediscoverPeripheral || (targetPeripheralID == nil && !authenticated) { scanAfterRejecting(found) }
        else { manager.connect(found) }
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral found: CBPeripheral, error: Error?) {
        guard peripheral === found else { return }
        guard !stopped else { return }
        report("DISCONNECTED; reconnecting")
        onStatus(.message(L("Connection lost. Reconnecting…")))
        stateWriteCharacteristic = nil
        stateAckCharacteristic = nil
        pendingPeer = nil
        linkProof.clear()
        peerTimer?.invalidate()
        peerTimer = nil
        peerReadAt = nil
        peerStateCharacteristic = nil
        peerAckWriteCharacteristic = nil
        pairInfoCharacteristic = nil
        reportedName = nil
        if rediscoverPeripheral || (targetPeripheralID == nil && !authenticated) { scanAfterRejecting(found) }
        else { manager.connect(found) }
    }

    private func scanAfterRejecting(_ found: CBPeripheral) {
        // CoreBluetooth identifiers can change when an Android peripheral restarts. A saved
        // identifier is a discovery hint; only the existing signed ACK authenticates its key.
        if !authenticated { skippedPeripherals[found.identifier] = Date().addingTimeInterval(30) }
        authenticated = false
        peripheral = nil
        scanForPeer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 31) { [weak self] in
            guard let self, !self.stopped, self.peripheral == nil else { return }
            self.central.stopScan()
            self.scanForPeer()
        }
    }

    func peripheral(_ found: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === found else { return }
        guard !stopped else { return }
        if let error { report("SERVICE ERROR \(error)"); onStatus(.message(L("Service discovery failed. Reconnecting…"))); central.cancelPeripheralConnection(found); return }
        for service in found.services ?? [] where service.uuid == serviceID {
            found.discoverCharacteristics([stateWriteID, stateAckID, peerStateID, peerAckWriteID], for: service)
        }
        for service in found.services ?? [] where service.uuid == pairServiceID {
            found.discoverCharacteristics([pairInfoID], for: service)
        }
    }

    func peripheral(_ found: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === found else { return }
        guard !stopped else { return }
        if service.uuid == pairServiceID {
            pairInfoCharacteristic = service.characteristics?.first(where: { $0.uuid == pairInfoID })
            if let pairInfoCharacteristic { found.readValue(for: pairInfoCharacteristic) }
            return
        }
        if let error { report("CHARACTERISTIC ERROR \(error)"); onStatus(.message(L("Incomplete service. Reconnecting…"))); central.cancelPeripheralConnection(found); return }
        stateWriteCharacteristic = service.characteristics?.first(where: { $0.uuid == stateWriteID })
        stateAckCharacteristic = service.characteristics?.first(where: { $0.uuid == stateAckID })
        peerStateCharacteristic = service.characteristics?.first(where: { $0.uuid == peerStateID })
        peerAckWriteCharacteristic = service.characteristics?.first(where: { $0.uuid == peerAckWriteID })
        guard let stateAckCharacteristic, stateWriteCharacteristic != nil,
              peerStateCharacteristic != nil, peerAckWriteCharacteristic != nil else { report("SERVICE INCOMPLETE"); onStatus(.message(L("Incomplete service. Reconnecting…"))); central.cancelPeripheralConnection(found); return }
        found.setNotifyValue(true, for: stateAckCharacteristic)
        if let peerStateCharacteristic, peerAckWriteCharacteristic != nil {
            found.setNotifyValue(true, for: peerStateCharacteristic)
        }
    }

    func peripheral(_ found: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === found else { return }
        guard !stopped else { return }
        if characteristic.uuid == peerStateID {
            if error == nil, characteristic.isNotifying { readPeerState() }
            return
        }
        guard characteristic.uuid == stateAckID else { return }
        if let error { report("ACK SUBSCRIPTION FAILED \(error)"); onStatus(.message(L("Could not subscribe to acknowledgments. Reconnecting…"))); central.cancelPeripheralConnection(found); return }
        guard characteristic.isNotifying else { return }
        report("READY; reconciling current input state")
        onStatus(.awaitingAck)
        sendCurrentState()
        if peerStateCharacteristic != nil && peerAckWriteCharacteristic != nil {
            peerTimer?.invalidate()
            pollTick = 0
            peerTimer = Timer.scheduledTimer(withTimeInterval: 1,
                                             repeats: true) { [weak self] _ in
                guard let self, !self.stopped else { return }
                self.readPeerState()
                self.pollTick += 1
                if self.pollTick >= Int(PeerTiming.renewalSeconds) {
                    self.pollTick = 0
                    // Even an idle signed update renews the iPad's BLE space proof.
                    self.sendCurrentState()
                    if let found = self.peripheral, let info = self.pairInfoCharacteristic {
                        found.readValue(for: info)
                    }
                }
            }
        }
    }

    private func readPeerState() {
        guard let found = peripheral, let peerState = peerStateCharacteristic,
              peerReadAt.map({ Date().timeIntervalSince($0) >= 3 }) ?? true else { return }
        peerReadAt = Date()
        found.readValue(for: peerState)
    }

    private func sendCurrentState() {
        guard !stopped, let found = peripheral, let stateWriteCharacteristic else { return }
        do {
            let update = localUpdate?() ?? PeerQuietUpdate(origin: localRole.rawValue, revision: MacCredentials.nextSequence(),
                                         quiet: desiredQuiet,
                                         known: desiredKnown,
                                         validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds,
                                         targetMilli: desiredTargetMilli, key: key)
            pendingPeer = update
            linkProof.sent(update)
            retryCount = 0
            found.writeValue(try JSONEncoder().encode(update), for: stateWriteCharacteristic, type: .withResponse)
            report("PEER STATE rev=\(update.revision) quiet=\(desiredQuiet)")
            schedulePeerAckRead(revision: update.revision)
        } catch {
            report("COMMAND ERROR \(error)")
        }
    }

    private func schedulePeerAckRead(revision: UInt64) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, let pending = self.pendingPeer, pending.revision == revision,
                  !self.stopped, let found = self.peripheral, let ack = self.stateAckCharacteristic else { return }
            if self.retryCount >= 4 || pending.validUntil <= Int64(Date().timeIntervalSince1970) {
                self.report("NO PEER ACK rev=\(revision)")
                self.onStatus(.message(L("Status unconfirmed. Reconnecting…")))
                self.pendingPeer = nil
                self.central.cancelPeripheralConnection(found)
                return
            }
            self.retryCount += 1
            found.readValue(for: ack)
            self.schedulePeerAckRead(revision: revision)
        }
    }

    func peripheral(_ found: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === found else { return }
        guard !stopped else { return }
        if let error { report("GATT WRITE FAILED \(error)"); onStatus(.message(L("Send failed. Reconnecting…"))); central.cancelPeripheralConnection(found) }
        else { report("GATT write accepted; awaiting application ACK") }
    }

    func peripheral(_ found: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === found else { return }
        if characteristic.uuid == pairInfoID {
            if error == nil, let data = characteristic.value,
               let info = try? JSONDecoder().decode(PairingFrame.self, from: data),
               info.version == 3, info.kind == .info,
               let name = info.name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty, name.count <= 32 {
                reportedName = name
                if authenticated { onPeerName(name) }
            }
            return
        }
        if characteristic.uuid == peerStateID {
            peerReadAt = nil
            guard !stopped, error == nil, let data = characteristic.value,
                  let update = try? JSONDecoder().decode(PeerQuietUpdate.self, from: data),
                  update.valid(key: key, expectedOrigin: localRole.remote.rawValue,
                               now: Int64(Date().timeIntervalSince1970)) else { return }
            onPeerState(update) { [weak self] result in
                guard let self, !self.stopped, let found = self.peripheral,
                      let ackWrite = self.peerAckWriteCharacteristic else { return }
                let ack = PeerStateAck(origin: self.localRole.rawValue, revision: update.revision,
                                       quiet: update.quiet, result: result, key: self.key)
                if let data = try? JSONEncoder().encode(ack) {
                    found.writeValue(data, for: ackWrite, type: .withResponse)
                }
            }
            return
        }
        if characteristic.uuid == stateAckID, error == nil, let data = characteristic.value,
           let ack = try? JSONDecoder().decode(PeerStateAck.self, from: data),
           let pendingPeer, ack.revision == pendingPeer.revision,
           linkProof.accept(ack, key: key, remoteOrigin: localRole.remote.rawValue) {
            report("PEER ACK rev=\(ack.revision) result=\(ack.result)")
            onStatus(.ready)
            authenticated = true
            onAuthenticated(found.identifier)
            if let reportedName { onPeerName(reportedName) }
            onPeerAck(ack)
            if pendingPeer.targetMilli == ack.targetMilli { desiredTargetMilli = nil }
            self.pendingPeer = nil
            return
        }

    }
}

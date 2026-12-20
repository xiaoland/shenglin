import CoreBluetooth
import Foundation
import UIKit

struct PairedPeerDisplay: Identifiable, Equatable {
    let id: String
    let name: String
    let link: String
    let space: String
    let ble: Bool
    let lan: Bool
    var connected: Bool { ble || lan || direct }
    let allowsCoordination: Bool
    let microphoneShared: Bool
    let speakerShared: Bool
    let canSendToSpeaker: Bool
    let directAudioPort: UInt16?
    var directControlPort: UInt16?
    var remoteDucking = false
    var direct = false

    var summary: String {
        if direct { return L("Connected · Direct · %@", space) }
        if allowsCoordination { return connected ? L("Connected · Ready") : L("Temporarily disconnected. Coordination still available.") }
        return connected ? L("Connected · Outside proximity rules") : L("Paired · Waiting to connect")
    }
}

@MainActor final class BLEServer: NSObject, ObservableObject, @preconcurrency CBPeripheralManagerDelegate {
    static let serviceID = CBUUID(string: BLEIdentifiers.service)
    static let pairServiceID = CBUUID(string: BLEIdentifiers.pairingService)
    static let stateWriteID = CBUUID(string: BLEIdentifiers.stateWrite)
    static let stateAckID = CBUUID(string: BLEIdentifiers.stateAck)
    static let peerStateID = CBUUID(string: BLEIdentifiers.peerState)
    static let peerAckWriteID = CBUUID(string: BLEIdentifiers.peerAckWrite)
    static let pairWriteID = CBUUID(string: BLEIdentifiers.pairingWrite)
    static let pairResponseID = CBUUID(string: BLEIdentifiers.pairingResponse)
    static let pairInfoID = CBUUID(string: BLEIdentifiers.pairingInfo)

    @Published private(set) var microphoneEnabled = false
    @Published private(set) var microphoneStatus = LocalizedStatus("Sharing off")
    private lazy var remoteAudio = RemoteAudioSession(prepareCapture: { [weak self] in
        guard let self else { throw audioFailure(L("Sharing stopped")) }
        try self.prepareForSharedInput(at: Int64(Date().timeIntervalSince1970))
    }, changed: { [weak self] kind in
        self?.volume?.inputSessionRouteChanged()
        if kind == .microphone { self?.publishLocalState(); self?.publishWiFiState() }
    })
    private lazy var microphone = AudioSharing(.microphone, session: remoteAudio)
    private lazy var speaker = AudioSharing(.speaker, session: remoteAudio,
        readVolume: { [weak self] in self?.volume?.current() },
        setVolume: { [weak self] value in
            self?.setSpeakerVolume(value, at: Int64(Date().timeIntervalSince1970))
        })
    @Published private(set) var speakerEnabled = false
    @Published private(set) var speakerStatus = LocalizedStatus("Reception off")

    @Published private(set) var status = LocalizedStatus("Starting")
    @Published private(set) var startupIssue: LocalizedStatus?
    @Published private(set) var bluetoothIssue: LocalizedStatus?
    private var sessions = [DeviceSession]()
    private var paired: [DeviceSession] { sessions.filter { !$0.pending } }
    var isPaired: Bool { !pairedPeerDisplays.isEmpty }
    var pairedCount: Int { pairedPeerDisplays.count }
    @Published private(set) var peerRemovalError: String?
    @Published private(set) var pairedPeerDisplays = [PairedPeerDisplay]()
    @Published private(set) var pairingPhase = PairingPhase.idle
    var pairingMode: Bool { pairingPhase.active }
    @Published private(set) var pairingStatus = L("Pairing mode off")
    @Published private(set) var deviceName = String(PeerName.display(
        UserDefaults.standard.string(forKey: "deviceName"),
        fallback: PeerName.display(UIDevice.current.name, fallback: "iPad")).prefix(32))
    @Published private(set) var lastAction = L("No commands yet")
    @Published private(set) var recordingStatus = LocalizedStatus("Waiting for recording status")
    @Published private(set) var enabled = UserDefaults.standard.object(forKey: "listeningEnabled") as? Bool ?? true
    @Published private(set) var networkScope = NetworkScope(rawValue: UserDefaults.standard.string(forKey: "networkScope") ?? "") ?? .wifi
    @Published private(set) var spaceMode = SpaceMode(rawValue: UserDefaults.standard.string(forKey: "spaceMode") ?? "") ?? .nearbyOrWiFi
    private struct BLESession {
        let device: DeviceSession
        let evidence: PeerLinkProof
        var ack: Data?
        var verified: DeviceSession? { evidence.verified ? device : nil }
    }
    private var bleSessions = [UUID: BLESession]()
    private var wifiVerified: Bool { pairedPeerDisplays.contains(where: \.lan) }
    @Published private(set) var wifiIssue: String?
    var spaceAllowed: Bool { sessions.contains(where: \.allowed) }
    var spaceStatus: String {
        let summary = L("Verified via Bluetooth: %@ · LAN: %@ · %@", pairedPeerDisplays.filter(\.ble).count, wifiVerified ? L("Authenticated") : L("Unverified"), !enabled ? L("Paused") : L("Devices in range: %@", sessions.filter(\.allowed).count))
        return wifiIssue.map { L("%@ · LAN error: %@", summary, $0) } ?? summary
    }
    private var manager: CBPeripheralManager?
    private var stateAckCharacteristic: CBMutableCharacteristic?
    private var peerStateCharacteristic: CBMutableCharacteristic?
    private var pairResponseCharacteristic: CBMutableCharacteristic?
    private var pairResponseData: Data?
    private enum ServiceRegistration { case absent, adding, ready }
    private var controlRegistration = ServiceRegistration.absent
    private var pairRegistration = ServiceRegistration.absent
    private var advertisingPending = false
    private var subscribed = Set<UUID>()
    private var readSnapshots = [UUID: [CBUUID: Data]]()
    private var pendingBLE: PairingStore.Pending?
    var pairingPendingActivation: Bool { pendingBLE != nil || sessions.contains(where: \.pending) }
    private var wifiPairing: WiFiPairing?
    private var pairing: (responder: PairingResponder, central: UUID, name: String)?
    private var pairingDeadline: Date?
    private var pairAttempts = 0
    private var pairingTimer: Timer?
    private var volume: VolumeCoordinator?
    private let peerLedger = PeerDemandLedger(.standard)
    private var localRevision = UserDefaults.standard.string(forKey: "localPeerRevisionV3").flatMap(UInt64.init) ?? 0
    private var peerTimer: Timer?

    private func note(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    private func advertise() {
        guard enabled, let manager, manager.state == .poweredOn,
              controlRegistration == .ready, pairRegistration == .ready, !advertisingPending else { return }
        advertisingPending = true
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceID],
                                  CBAdvertisementDataLocalNameKey: L("Shenglin · %@", deviceName)])
    }

    override init() {
        super.init()
        microphone.changed = { [weak self] in
            guard let self else { return }
            self.microphoneEnabled = self.microphone.enabled
            if self.microphoneStatus != self.microphone.status { self.note("MICROPHONE_STATUS \(self.microphone.status) capturing=\(self.microphone.running)") }
            self.microphoneStatus = self.microphone.status
        }
        speaker.changed = { [weak self] in
            guard let self else { return }
            speakerEnabled = speaker.enabled
            speakerStatus = speaker.status
        }
        UserDefaults.standard.set(deviceName, forKey: "deviceName")
        do {
            let saved = try PairingStore.Restored()
            pendingBLE = saved.ble
            for peer in saved.peers { startPeer(peer) }
            for peer in saved.wifi { startPeer(peer, activation: .waitingForLink) }
            if let issue = saved.issue { pairingStatus = L("Pending pairing unavailable: %@", issue) }
            refreshDisplays()
            microphone.update(peers: saved.peers)
            speaker.update(peers: saved.peers)
            volume = VolumeCoordinator()
            status = volume == nil ? LocalizedStatus("Media volume control is incompatible with this system") : LocalizedStatus("Waiting for Bluetooth")
            if volume == nil { startupIssue = status }
            note("BLUETOOTH_AUTHORIZATION \(CBPeripheralManager.authorization.rawValue)")
            manager = CBPeripheralManager(delegate: self, queue: .main,
                                          options: [CBPeripheralManagerOptionRestoreIdentifierKey: "ShenglinPeripheral"])
            note("BLUETOOTH_MANAGER_CREATED")
            peerTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshSpace()
                    self?.expirePeerRequests()
                    self?.expirePendingPairs()
                }
            }
        } catch {
            status = LocalizedStatus("Could not read pairing key: %@", error.localizedDescription)
            startupIssue = status
        }
    }

    func setSpeakerEnabled(_ value: Bool) { speaker.setEnabled(value) }

    func setMicrophoneEnabled(_ value: Bool) { microphone.setEnabled(value) }

    func change(_ setting: PairingStore.Setting, for id: String) {
        guard let session = paired.first(where: { $0.id == id }) else { return }
        do {
            try session.change(setting)
            if case .share(let kind, _) = setting {
                (kind == .microphone ? microphone : speaker).update(peers: paired.map(\.peer))
            }
            refreshDisplays()
            peerRemovalError = nil
        } catch {
            let message = error.localizedDescription
            peerRemovalError = switch setting {
            case .name, .remoteDucking: L("Could not save device settings. %@", message)
            case .share(.microphone, _): L("Could not save microphone access: %@", message)
            case .share(.speaker, _): L("Could not save speaker access. %@", message)
            }
        }
    }

    func setDeviceName(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 32, !pairingMode else { return }
        deviceName = name
        UserDefaults.standard.set(name, forKey: "deviceName")
        publishWiFiState()
        if manager?.isAdvertising == true {
            manager?.stopAdvertising()
            advertise()
        }
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        UserDefaults.standard.set(value, forKey: "listeningEnabled")
        refreshSpace(reset: true)
        if value {
            guard manager?.state == .poweredOn else { return }
            publishService()
        } else {
            rejectPairing()
            pairingStatus = L("Pairing stopped")
            manager?.stopAdvertising()
            manager?.removeAllServices()
            stateAckCharacteristic = nil
            peerStateCharacteristic = nil
            pairResponseCharacteristic = nil
            controlRegistration = .absent
            pairRegistration = .absent
            advertisingPending = false
            subscribed.removeAll()
            bleSessions.removeAll()
            readSnapshots.removeAll()
            refreshDisplays()
            let change = peerLedger.stopResponding(at: Int64(Date().timeIntervalSince1970))
            _ = volume?.release(manual: change == .ended(manual: true))
            status = LocalizedStatus("Listening stopped")
        }
    }

    func setNetworkScope(_ scope: NetworkScope) {
        guard networkScope != scope else { return }
        networkScope = scope
        UserDefaults.standard.set(scope.rawValue, forKey: "networkScope")
        for session in sessions { session.lan?.setNetworkScope(scope) }
        refreshSpace(reset: true)
    }

    func setSpaceMode(_ mode: SpaceMode) {
        guard spaceMode != mode else { return }
        spaceMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "spaceMode")
        refreshSpace(reset: true)
    }

    private func refreshSpace(reset: Bool = false) {
        let now = Int64(Date().timeIntervalSince1970)
        // Keep the revision until the central leaves so a retransmission cannot reopen an expired lease.
        for (id, session) in bleSessions where !session.evidence.verified {
            readSnapshots[id] = nil
            bleSessions[id]?.ack = nil
            if !subscribed.contains(id) { bleSessions[id] = nil }
        }
        var changed = false
        for device in paired {
            let ble = bleSessions.values.contains { $0.verified === device }
            guard device.refreshSpace(enabled ? spaceMode : nil, ble: ble, reset: reset, at: now) else { continue }
            changed = true
            if enabled && !device.allowed { releaseDemand(device.id) }
        }
        refreshDisplays()
        if changed || reset {
            publishLocalState()
            publishWiFiState()
        }
    }

    private func refreshDisplays() {
        let issue = sessions.compactMap(\.lanIssue).min()
        if wifiIssue != issue { wifiIssue = issue }
        let displays = paired.map { device in
            let peer = device.peer
            let ble = bleSessions.values.contains { $0.verified === device }
            let wifi = device.lan?.verified == true
            let control = device.control?.status ?? .unconfigured
            let direct = control.connected
            let nearby = device.allowed
            let receives = peer.remoteDucking == true
            let connected = ble || wifi || direct
            let route = ble ? L("Bluetooth") : wifi ? L("LAN") : direct ? L("Direct") : L("Waiting to connect")
            let activity: String
            if !enabled { activity = L("Paused") }
            else if nearby { activity = connected ? L("Ready") : L("Reconnecting") }
            else if direct {
                activity = control.activity(receiving: receives)
            } else if spaceMode.requiresBluetooth && !ble { activity = L("Waiting for Bluetooth") }
            else { activity = L("Waiting for proximity") }
            return PairedPeerDisplay(id: device.id, name: peer.name,
                link: "\(peer.platform.displayName) · \(route)", space: activity,
                ble: ble, lan: wifi, allowsCoordination: nearby || (enabled && direct && (receives || control.peerAccepts)),
                microphoneShared: peer.microphoneShared == true, speakerShared: peer.speakerShared == true,
                canSendToSpeaker: peer.platform == .mac, directAudioPort: peer.directAudioPort,
                directControlPort: peer.directControlPort, remoteDucking: peer.remoteDucking == true, direct: direct && !ble && !wifi)
        }
        if displays != pairedPeerDisplays { pairedPeerDisplays = displays }
    }

    func removePeer(_ id: String) {
        guard let session = paired.first(where: { $0.id == id }) else { return }
        do {
            // Persist first: a Keychain error must leave the live relationship intact.
            let remaining = try PairingStore.removePeer(session.peer.key)
            sessions.removeAll { $0 === session }
            microphone.update(peers: remaining)
            speaker.update(peers: remaining)
            session.stop()
            releaseDemand(id)
            for (central, proof) in bleSessions where proof.device === session {
                bleSessions.removeValue(forKey: central)
                readSnapshots.removeValue(forKey: central)
            }
            refreshSpace()
            peerRemovalError = nil
        } catch { peerRemovalError = L("Unpairing failed: %@", error.localizedDescription) }
    }

    func restoreNow() {
        guard let volume else { return }
        peerLedger.takeOver(at: Int64(Date().timeIntervalSince1970))
        let result = volume.restoreNow()
        lastAction = PeerResult.message(result.rawValue, device: deviceName)
    }

    private func startWiFiPairing() -> WiFiPairing? {
        guard enabled else { pairingStatus = L("Turn on Auto Coordination first"); return nil }
        rejectPairing()
        let session = WiFiPairing(localName: deviceName, platform: .ipad,
            onPhase: { [weak self] in self?.pairingPhase = $0 },
            onStatus: { [weak self] in self?.pairingStatus = $0.text },
            onComplete: { [weak self] peer in try self?.stageWiFi(peer) })
        wifiPairing = session
        return session
    }

    func beginWiFiPairing() {
        guard let session = startWiFiPairing() else { return }
        do { try session.offer() }
        catch { pairingStatus = L("Could not start pairing: %@", error.localizedDescription) }
    }

    func browseWiFiPairing() { startWiFiPairing()?.browse() }

    func chooseWiFiPeer(_ id: String) { wifiPairing?.choose(id) }

    func submitWiFiCode(_ code: String) {
        do { try wifiPairing?.enterCode(code.trimmingCharacters(in: .whitespacesAndNewlines)) }
        catch { pairingStatus = L("Could not verify pairing: %@", error.localizedDescription) }
    }

    private func stageWiFi(_ peer: PairedPeer) throws {
        try PairingStore.stageWiFi(peer)
        startPeer(peer, activation: .waitingForLink)
        pairingPhase = .idle
        pairingStatus = L("Code verified. Waiting for the new device to connect.")
    }

    private func expirePendingPairs() {
        if let pendingBLE, pendingBLE.expiresAt <= Date() {
            self.pendingBLE = nil
            pairingStatus = L("Pairing verification timed out. Add the device again.")
        }
        guard sessions.contains(where: \.pending) else { return }
        do {
            let keys = Set(try PairingStore.pendingWiFi().map(\.key))
            for device in sessions where device.pending && !keys.contains(device.peer.key) {
                sessions.removeAll { $0 === device }
                device.stop()
                refreshDisplays()
                pairingStatus = L("Pairing verification timed out. Add the device again.")
            }
        } catch { pairingStatus = L("Could not check pending pairing: %@", error.localizedDescription) }
    }

    func beginPairing() {
        rejectPairing()
        guard enabled, manager?.state == .poweredOn else {
            pairingStatus = L("Turn on Auto Coordination and check Bluetooth first")
            return
        }
        do {
            try PairingStore.clearPending()
            pendingBLE = nil
            pairResponseData = nil
            pairAttempts = 0
            pairingPhase = .offering(try PairingCode.generate())
            pairingDeadline = Date().addingTimeInterval(120)
            pairingStatus = L("You can try the code up to three times")
            pairingTimer?.invalidate()
            pairingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let deadline = self.pairingDeadline, Date() >= deadline else { return }
                    self.endBluetoothPairing(reason: L("Pairing timed out. Start again."))
                }
            }
        } catch { pairingStatus = L("Could not prepare pairing: %@", error.localizedDescription) }
    }

    func rejectPairing() {
        wifiPairing?.stop(); wifiPairing = nil
        endBluetoothPairing(reason: L("Unpaired"))
    }

    private func endBluetoothPairing(reason: String) {
        rejectAttempt()
        pairingPhase = .idle
        pairingDeadline = nil
        pairingTimer?.invalidate()
        pairingTimer = nil
        pairingStatus = reason
    }

    private func finishPairing(_ frame: PairingFrame) {
        guard let attempt = pairing, let key = attempt.responder.confirmedKey else { return }
        do {
            pendingBLE = try PairingStore.stage(key, name: attempt.name)
            pairing = nil
            publishPair(frame, to: attempt.central)
            endBluetoothPairing(reason: L("Code verified. Waiting for the new device to connect."))
        } catch { endBluetoothPairing(reason: L("Could not save new pairing: %@", error.localizedDescription)) }
    }

    private func publishPair(_ frame: PairingFrame, to central: UUID) {
        let data = frame.wire
        guard let manager, let pairResponseCharacteristic else { return }
        pairResponseData = data
        if let subscribers = pairResponseCharacteristic.subscribedCentrals?.filter({ $0.identifier == central }),
           !subscribers.isEmpty {
            _ = manager.updateValue(data, for: pairResponseCharacteristic, onSubscribedCentrals: subscribers)
        }
    }

    private func publishService() {
        guard enabled, let manager, manager.state == .poweredOn else { return }
        if controlRegistration == .ready && pairRegistration == .ready {
            if !manager.isAdvertising { advertise() }
            return
        }
        if controlRegistration == .absent {
            let command = CBMutableCharacteristic(type: Self.stateWriteID, properties: [.write], value: nil, permissions: [.writeable])
            let ack = CBMutableCharacteristic(type: Self.stateAckID, properties: [.read, .notify], value: nil, permissions: [.readable])
            let peerState = CBMutableCharacteristic(type: Self.peerStateID, properties: [.read, .notify], value: nil, permissions: [.readable])
            let peerAckWrite = CBMutableCharacteristic(type: Self.peerAckWriteID, properties: [.write], value: nil, permissions: [.writeable])
            let service = CBMutableService(type: Self.serviceID, primary: true)
            service.characteristics = [command, ack, peerState, peerAckWrite]
            stateAckCharacteristic = ack
            peerStateCharacteristic = peerState
            controlRegistration = .adding
            manager.add(service)
        }
        if pairRegistration == .absent {
            let pairWrite = CBMutableCharacteristic(type: Self.pairWriteID, properties: [.write], value: nil, permissions: [.writeable])
            let pairResponse = CBMutableCharacteristic(type: Self.pairResponseID, properties: [.read, .notify], value: nil, permissions: [.readable])
            let pairInfo = CBMutableCharacteristic(type: Self.pairInfoID, properties: [.read], value: nil, permissions: [.readable])
            let service = CBMutableService(type: Self.pairServiceID, primary: true)
            service.characteristics = [pairWrite, pairResponse, pairInfo]
            pairResponseCharacteristic = pairResponse
            pairRegistration = .adding
            manager.add(service)
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn, .unknown, .resetting: bluetoothIssue = nil
        case .poweredOff: bluetoothIssue = LocalizedStatus("Bluetooth is off")
        case .unauthorized: bluetoothIssue = LocalizedStatus("Allow Shenglin to use Bluetooth in Settings")
        case .unsupported: bluetoothIssue = LocalizedStatus("This device does not support Bluetooth")
        @unknown default: bluetoothIssue = LocalizedStatus("Bluetooth temporarily unavailable")
        }
        status = peripheral.state == .poweredOn ? LocalizedStatus("Bluetooth is on") : LocalizedStatus("Bluetooth unavailable (%@)", peripheral.state.rawValue)
        note("BLUETOOTH_STATE \(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn { publishService() }
        else {
            advertisingPending = false
            // Core Bluetooth retains the service database while powered off.
            if peripheral.state.rawValue < CBManagerState.poweredOff.rawValue {
                controlRegistration = .absent
                pairRegistration = .absent
            }
            subscribed.removeAll()
            bleSessions.removeAll()
            readSnapshots.removeAll()
            refreshSpace()
            if pairingDeadline != nil { endBluetoothPairing(reason: L("Bluetooth off. Pairing stopped.")) }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState state: [String: Any]) {
        for service in state[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? [] {
            let characteristics = service.characteristics ?? []
            if service.uuid == Self.serviceID,
               let ack = characteristics.first(where: { $0.uuid == Self.stateAckID }) as? CBMutableCharacteristic,
               let peerState = characteristics.first(where: { $0.uuid == Self.peerStateID }) as? CBMutableCharacteristic,
               characteristics.contains(where: { $0.uuid == Self.stateWriteID }),
               characteristics.contains(where: { $0.uuid == Self.peerAckWriteID }) {
                controlRegistration = .ready
                stateAckCharacteristic = ack
                peerStateCharacteristic = peerState
            } else if service.uuid == Self.pairServiceID,
                      let response = characteristics.first(where: { $0.uuid == Self.pairResponseID }) as? CBMutableCharacteristic,
                      characteristics.contains(where: { $0.uuid == Self.pairWriteID }),
                      characteristics.contains(where: { $0.uuid == Self.pairInfoID }) {
                pairRegistration = .ready
                pairResponseCharacteristic = response
            } else {
                peripheral.remove(service)
            }
        }
        if peripheral.state == .poweredOn { publishService() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard enabled else { return }
        if service.uuid == Self.serviceID, controlRegistration == .adding {
            controlRegistration = error == nil ? .ready : .absent
        } else if service.uuid == Self.pairServiceID, pairRegistration == .adding {
            pairRegistration = error == nil ? .ready : .absent
        } else { return }
        note("SERVICE \(error.map(String.init(describing:)) ?? "ready")")
        if let error {
            status = LocalizedStatus("Could not publish service: %@", error.localizedDescription)
            bluetoothIssue = status
            return
        }
        if !peripheral.isAdvertising { advertise() }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard enabled, advertisingPending else { return }
        advertisingPending = false
        note("ADVERTISING \(error.map(String.init(describing:)) ?? "ready")")
        status = error.map { LocalizedStatus("Bluetooth advertising failed: %@", $0.localizedDescription) } ?? LocalizedStatus("Bluetooth ready")
        bluetoothIssue = error.map { LocalizedStatus("Bluetooth advertising failed: %@", $0.localizedDescription) }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        let central = request.central.identifier
        let data: Data
        if request.offset == 0 {
            let snapshot: Data
            switch request.characteristic.uuid {
            case Self.stateAckID:
                snapshot = bleSessions[central]?.ack ?? Data()
            case Self.peerStateID:
                expirePeerRequests()
                snapshot = bleSessions[central]?.verified.map { makeLocalState($0).wire } ?? Data()
            case Self.pairInfoID:
                snapshot = PairingFrame(kind: .info, session: Data(),
                    name: deviceName, pairingMode: pairingMode && (pairingDeadline.map { $0 > Date() } ?? false)).wire
            case Self.pairResponseID:
                snapshot = pairResponseData ?? Data()
            default:
                peripheral.respond(to: request, withResult: .readNotPermitted)
                return
            }
            readSnapshots[central, default: [:]][request.characteristic.uuid] = snapshot
            data = snapshot
        } else if let snapshot = readSnapshots[central]?[request.characteristic.uuid] {
            data = snapshot
        } else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        guard request.offset <= data.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = data.dropFirst(request.offset)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let request = requests.first else { return }
        guard requests.allSatisfy({ $0.central.identifier == request.central.identifier &&
            $0.characteristic.uuid == request.characteristic.uuid && $0.value != nil }),
              let value = BLEAttributeWrite.assemble(requests.map { ($0.offset, $0.value ?? Data()) }) else {
            peripheral.respond(to: request, withResult: .invalidAttributeValueLength)
            return
        }
        request.value = value
        if request.characteristic.uuid == Self.pairWriteID {
            receivePairWrite(request, peripheral: peripheral)
            return
        }
        if request.characteristic.uuid == Self.peerAckWriteID {
            receivePeerAck(request, peripheral: peripheral)
            return
        }
        if request.characteristic.uuid == Self.stateWriteID,
           let data = request.value, data.count <= 512,
           let update = try? PeerQuietUpdate(wire: data) {
            receivePeerUpdate(update, request: request, peripheral: peripheral)
            return
        }
        peripheral.respond(to: request, withResult: .unlikelyError)
    }

    private func expirePeerRequests() {
        let now = Int64(Date().timeIntervalSince1970)
        observeManualTakeover(at: now)
        let change = peerLedger.expire(at: now)
        let result = coordinateOutput(at: now, manualAtEnd: change == .ended(manual: true))
        if result != .alreadyQuiet && result != .alreadyRestored {
            lastAction = PeerResult.message(result.rawValue, device: deviceName)
        }
    }

    private func prepareForSharedInput(at now: Int64) throws {
        guard let volume else { throw audioFailure(L("Volume status unavailable. Cannot start sharing safely.")) }
        let demand = enabled && peerLedger.activeCount(at: now) > 0
        // An idle capture must not create a volume baseline for a future, unrelated round.
        guard demand || volume.hasSnapshot else { return }
        observeManualTakeover(at: now)
        let result = demand ? volume.pauseForLocalInput() : volume.restoreNow()
        guard !result.failedToRestore else {
            throw audioFailure(L("Could not restore local media volume. Try again later."))
        }
        if demand && result == .preservedManualOrRoute {
            peerLedger.takeOver(at: now)
        }
    }

    private func setSpeakerVolume(_ value: Float, at now: Int64) {
        if volume?.setSpeakerVolume(value) == true { peerLedger.takeOver(at: now) }
    }

    private func coordinateOutput(at now: Int64, manualAtEnd: Bool = false) -> VolumeResult {
        guard let volume else { return .unsupported }
        let demand = enabled && peerLedger.activeCount(at: now) > 0
        guard demand else { return volume.release(manual: manualAtEnd) }
        let manual = peerLedger.manualTakeover
        if manual { return volume.release(manual: true) }

        let recording = microphone.running ? true : sampleRecording()
        let result: VolumeResult
        if remoteDuckingAllowed(hasDemand: demand, localRecording: recording, manual: manual) {
            result = volume.lower(to: Float(UserDefaults.standard.double(forKey: "targetVolume")))
        } else {
            result = volume.pauseForLocalInput()
            if !result.failedToRestore && result != .preservedManualOrRoute {
                return recording == true ? .protectedLocal : .unknown
            }
        }
        if result == .preservedManualOrRoute {
            peerLedger.takeOver(at: now)
        }
        return result
    }

    private func observeManualTakeover(at now: Int64) {
        guard peerLedger.activeCount(at: now) > 0,
              volume?.manualOrRouteChanged() == true else { return }
        peerLedger.takeOver(at: now)
        _ = volume?.release(manual: true)
        lastAction = L("Kept your volume or output selection")
    }

    private func receivePeerUpdate(_ update: PeerQuietUpdate, request: CBATTRequest,
                                   peripheral: CBPeripheralManager) {
        guard enabled else { peripheral.respond(to: request, withResult: .unlikelyError); return }
        let now = Int64(Date().timeIntervalSince1970)
        let central = request.central.identifier
        let previous = bleSessions[central]
        func verify(_ key: Data, _ remote: PeerRole) -> PeerLinkProof? {
            let evidence = previous.flatMap { $0.device.peer.key == key ? $0.evidence : nil } ?? PeerLinkProof()
            return evidence.accept(update, key: key, remoteOrigin: remote.rawValue, now: now) ? evidence : nil
        }
        let proof: BLESession
        if let key = pendingBLE?.key, let evidence = verify(key, .initiator) {
            do {
                let device = startPeer(try PairingStore.promotePending(key))
                pendingBLE = nil
                pairingStatus = L("Paired. Device added.")
                proof = BLESession(device: device, evidence: evidence)
            } catch {
                peripheral.respond(to: request, withResult: .unlikelyError)
                pairingStatus = L("Could not activate new pairing: %@", error.localizedDescription)
                return
            }
        } else if let matched = paired.lazy.compactMap({ device in
            verify(device.peer.key, device.peer.localRole.remote).map { BLESession(device: device, evidence: $0) }
        }).first {
            proof = matched
        } else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        guard proof.evidence.verified else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        bleSessions[central] = proof
        refreshSpace()
        let peer = proof.device.peer
        let (result, target) = processPeerUpdate(update, from: proof.device, now: now)
        bleSessions[central]?.ack = PeerStateAck(origin: peer.localRole.rawValue, revision: update.revision,
            quiet: update.quiet, result: result, targetMilli: target, key: peer.key).wire
        peripheral.respond(to: request, withResult: .success)
        publishAck(to: central)
        publishLocalState()
    }

    private func processPeerUpdate(_ update: PeerQuietUpdate, from device: DeviceSession,
                                   now: Int64, via path: DeviceSession.Path = .nearby) -> (String, Int64?) {
        observeManualTakeover(at: now)
        let (refusal, change) = device.receive(update, via: path, enabled: enabled, at: now, ledger: peerLedger)
        let result: String
        if let refusal {
            if case let .ended(manual) = change.transition { _ = coordinateOutput(at: now, manualAtEnd: manual) }
            result = refusal.rawValue
        } else {
            if change.accepted, let target = update.targetMilli {
                UserDefaults.standard.set(Double(target) / 1000, forKey: "targetVolume")
            }
            result = coordinateOutput(at: now, manualAtEnd: change.transition == .ended(manual: true)).rawValue
        }
        lastAction = PeerResult.message(result, device: deviceName)
        let target = Float(UserDefaults.standard.double(forKey: "targetVolume"))
        return (result, Int64((target * 1000).rounded()))
    }

    // Our own capture cannot prove that other apps are idle.
    private var recording: Bool? { microphone.running ? nil : sampleRecording() }

    private func makeLocalState(_ device: DeviceSession) -> PeerQuietUpdate {
        device.state(.monitoring(recording: recording), revision: nextRevision())
    }

    private func nextRevision() -> UInt64 {
        let clock = UInt64(Date().timeIntervalSince1970 * 1000)
        localRevision = max(clock, localRevision &+ 1)
        UserDefaults.standard.set(String(localRevision), forKey: "localPeerRevisionV3")
        return localRevision
    }

    private func sampleRecording() -> Bool? {
        let recording = RecordingActivity.current?.sample()
        let next = recording.map { $0 ? LocalizedStatus("Recording on this device") : LocalizedStatus("Not recording on this device") } ?? LocalizedStatus("Recording status unavailable")
        if next != recordingStatus {
            recordingStatus = next
            note("RECORDING_STATUS \(next) appState=\(UIApplication.shared.applicationState.rawValue)")
        }
        return recording
    }

    @discardableResult private func startPeer(_ peer: PairedPeer, activation: DeviceSession.Activation = .active) -> DeviceSession {
        if let existing = sessions.first(where: { $0.peer.key == peer.key }) { return existing }
        let device = DeviceSession(peer, activation: activation)
        sessions.append(device)
        if !device.pending { configureDirect(device) }
        let exchange = PeerExchange(key: peer.key, role: peer.localRole,
            local: { [unowned self, unowned device] in makeLocalState(device) },
            receive: { [unowned self, unowned device] update in
                guard !device.pending else { return ("stalePairing", nil) }
                return processPeerUpdate(update, from: device, now: Int64(Date().timeIntervalSince1970))
            })
        device.lan = WiFiPeer(exchange, listens: peer.transport == .wifiDirect && peer.localRole == .initiator,
            localName: { [unowned self] in deviceName },
            receiveName: { [unowned self, unowned device] name in
                guard !device.pending, device.peer.name != name else { return }
                do {
                    try device.change(.name(name))
                    refreshDisplays()
                } catch { pairingStatus = L("Could not save device name: %@", error.localizedDescription) }
            }, verifiedChanged: { [weak self, weak device] verified in
                guard let self, let device, sessions.contains(where: { $0 === device }) else { return }
                if verified && device.pending {
                    do {
                        device.activate(try PairingStore.promoteWiFi(peer.key))
                        configureDirect(device)
                        pairingStatus = L("Paired. Device added.")
                    } catch { pairingStatus = L("Could not activate new pairing: %@", error.localizedDescription) }
                }
                refreshSpace()
            }, networkScope: networkScope, onIssue: { [weak self, weak device] issue in
                device?.lanIssue = issue
                self?.refreshDisplays()
            })
        device.lan?.start()
        return device
    }

    private func publishWiFiState() {
        for device in sessions { device.lan?.sendCurrentState() }
    }

    private func publishLocalState() {
        guard let manager, let characteristic = peerStateCharacteristic else { return }
        for central in characteristic.subscribedCentrals ?? [] {
            guard let device = bleSessions[central.identifier]?.verified else { continue }
            _ = manager.updateValue(makeLocalState(device).wire, for: characteristic, onSubscribedCentrals: [central])
        }
    }

    private func receivePeerAck(_ request: CBATTRequest, peripheral: CBPeripheralManager) {
        guard let peer = bleSessions[request.central.identifier]?.verified?.peer,
              let data = request.value, data.count <= 512,
              let ack = try? PeerStateAck(wire: data),
              ack.valid(key: peer.key, expectedOrigin: peer.localRole.remote.rawValue) else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        note("PEER ACK rev=\(ack.revision) result=\(ack.result)")
        peripheral.respond(to: request, withResult: .success)
    }

    private func receivePairWrite(_ request: CBATTRequest, peripheral: CBPeripheralManager) {
        guard enabled, let data = request.value, data.count <= 512,
              let frame = try? PairingFrame(wire: data), frame.version == 3 else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        if frame.kind == .start {
            guard case .offering(let shortCode) = pairingPhase, let pairingDeadline, pairingDeadline > Date(),
                  pairAttempts < 3, pairing == nil else {
                peripheral.respond(to: request, withResult: .unlikelyError)
                return
            }
            do {
                let session = try PairingResponder(start: frame, code: shortCode, responderName: deviceName)
                pairAttempts += 1
                let peerName = PeerName.display(frame.name, fallback: "Mac")
                pairing = (session, request.central.identifier, peerName)
                pairingStatus = L("Checking the code entered on %@", peerName)
                peripheral.respond(to: request, withResult: .success)
                publishPair(session.offerFrame, to: request.central.identifier)
            } catch { peripheral.respond(to: request, withResult: .unlikelyError) }
            return
        }
        guard let pairing, pairing.central == request.central.identifier,
              frame.session == pairing.responder.session else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        do {
            switch frame.kind {
            case .confirm:
                let finish = try pairing.responder.receiveConfirm(frame)
                peripheral.respond(to: request, withResult: .success)
                finishPairing(finish)
            case .reject:
                peripheral.respond(to: request, withResult: .success)
                endBluetoothPairing(reason: L("The other device canceled pairing"))
            default:
                peripheral.respond(to: request, withResult: .unlikelyError)
            }
        } catch {
            peripheral.respond(to: request, withResult: .success)
            failPairingAttempt(reason: error.localizedDescription)
        }
    }

    private func rejectAttempt() {
        if let pairing { publishPair(PairingFrame(kind: .reject, session: pairing.responder.session), to: pairing.central) }
        pairing = nil
    }

    private func failPairingAttempt(reason: String) {
        rejectAttempt()
        if pairAttempts >= 3 { endBluetoothPairing(reason: L("No attempts left. Start pairing again.")) }
        else { pairingStatus = L("%@. Attempts left: %@", reason, 3 - pairAttempts) }
    }

    private func publishAck(to id: UUID) {
        guard let manager, let stateAckCharacteristic, let data = bleSessions[id]?.ack,
              let central = stateAckCharacteristic.subscribedCentrals?.first(where: { $0.identifier == id }) else { return }
        _ = manager.updateValue(data, for: stateAckCharacteristic, onSubscribedCentrals: [central])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        if characteristic.uuid == Self.stateAckID { subscribed.insert(central.identifier) }
        if characteristic.uuid == Self.peerStateID { publishLocalState() }
        status = LocalizedStatus("Bluetooth device connected")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        if characteristic.uuid == Self.pairResponseID, pairing?.central == central.identifier,
           pairing?.responder.confirmedKey == nil {
            pairing = nil
            pairResponseData = nil
            pairingStatus = L("Connection lost. Retry with the same code before it expires.")
        }
        readSnapshots[central.identifier]?.removeValue(forKey: characteristic.uuid)
        guard characteristic.uuid == Self.stateAckID else { return }
        readSnapshots.removeValue(forKey: central.identifier)
        subscribed.remove(central.identifier)
        if bleSessions.removeValue(forKey: central.identifier) != nil {
            refreshSpace()
        }
        if subscribed.isEmpty {
            publishLocalState()
            publishWiFiState()
            expirePeerRequests()
            status = LocalizedStatus("Waiting for Bluetooth device to reconnect")
        }
    }
}

extension BLEServer {
    private func releaseDemand(_ source: String) {
        let now = Int64(Date().timeIntervalSince1970)
        let change = peerLedger.stopResponding(to: source, at: now)
        if case let .ended(manual) = change { _ = coordinateOutput(at: now, manualAtEnd: manual) }
    }

    private func configureDirect(_ device: DeviceSession) {
        guard device.peer.platform == .mac else { return }
        device.control = DirectCoordination(peer: { [unowned device] in device.peer },
            enabled: { [unowned self] in enabled },
            request: { [unowned self, unowned device] in
                device.directRequest(recording: recording, revision: nextRevision())
            }, incoming: { [unowned self, unowned device] request in
                guard let request else { releaseDemand(DirectCoordination.source(device.id)); return }
                _ = processPeerUpdate(request, from: device, now: Int64(Date().timeIntervalSince1970), via: .direct)
            }, changed: { [weak self] in self?.refreshDisplays() })
        device.control?.start()
    }
}

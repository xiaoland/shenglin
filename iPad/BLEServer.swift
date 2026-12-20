import CoreBluetooth
import Foundation
import UIKit

struct PairedPeerDisplay: Identifiable, Equatable {
    let id: String
    let name: String
    let link: String
    let space: String
    let connected: Bool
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
    private lazy var microphone = MicrophoneSharing(session: remoteAudio)
    private lazy var speaker = SpeakerSharing(session: remoteAudio,
        readVolume: { [weak self] in self?.volume?.current() },
        setVolume: { [weak self] value in
            self?.setSpeakerVolume(value, at: Int64(Date().timeIntervalSince1970))
        })
    @Published private(set) var speakerEnabled = false
    @Published private(set) var speakerStatus = LocalizedStatus("Reception off")

    @Published private(set) var status = LocalizedStatus("Starting")
    @Published private(set) var startupIssue: LocalizedStatus?
    @Published private(set) var bluetoothIssue: LocalizedStatus?
    @Published private(set) var isPaired = false
    @Published private(set) var pairedCount = 0
    @Published private(set) var peerRemovalError: String?
    @Published private(set) var pairedPeerDisplays = [PairedPeerDisplay]()
    @Published private(set) var pairingMode = false
    @Published private(set) var pairingStatus = L("Pairing mode off")
    @Published private(set) var deviceName = String(PeerName.display(
        UserDefaults.standard.string(forKey: "deviceName"),
        fallback: PeerName.display(UIDevice.current.name, fallback: "iPad")).prefix(32))
    @Published private(set) var shortCode: String?
    @Published private(set) var peerName = ""
    @Published private(set) var lastAction = L("No commands yet")
    @Published private(set) var recordingStatus = LocalizedStatus("Waiting for recording status")
    @Published private(set) var enabled = UserDefaults.standard.object(forKey: "listeningEnabled") as? Bool ?? true
    @Published private(set) var networkScope = NetworkScope(rawValue: UserDefaults.standard.string(forKey: "networkScope") ?? "") ?? .wifi
    @Published private(set) var spaceMode = SpaceMode(rawValue: UserDefaults.standard.string(forKey: "spaceMode") ?? "") ?? .nearbyOrWiFi
    private struct BLEProof { let key: Data; let evidence: PeerLinkProof }
    private var bleProofs = [UUID: BLEProof]()
    @Published private(set) var wifiVerified = false
    @Published private(set) var wifiIssue: String?
    @Published private(set) var spaceAllowed = false
    var spaceStatus: String {
        let summary = L("Verified via Bluetooth: %@ · LAN: %@ · %@", bleProofs.count, wifiVerified ? L("Authenticated") : L("Unverified"), !enabled ? L("Paused") : L("Devices in range: %@", allowedSources.count))
        return wifiIssue.map { L("%@ · LAN error: %@", summary, $0) } ?? summary
    }
    private var manager: CBPeripheralManager?
    private var controlLinks = [String: DirectCoordination]()
    private var directOnline = Set<String>()
    private var remoteReceivers = Set<String>()
    private var wifiPeers = [String: WiFiPeer]()
    private var wifiVerifiedSources = Set<String>()
    private var wifiEvidenceSources = Set<String>()
    private var wifiIssues = [String: String]()
    private var spaceGates = [String: SpaceGate]()
    private var allowedSources = Set<String>()
    private var stateAckCharacteristic: CBMutableCharacteristic?
    private var peerStateCharacteristic: CBMutableCharacteristic?
    private var pairResponseCharacteristic: CBMutableCharacteristic?
    private var pairResponseData: Data?
    private enum ServiceRegistration { case absent, adding, ready }
    private var controlRegistration = ServiceRegistration.absent
    private var pairRegistration = ServiceRegistration.absent
    private var advertisingPending = false
    private var subscribed = Set<UUID>()
    private var pairedKeys = [Data]()
    private var pairedPeers = [PairedPeer]()
    private var lastAckByCentral = [UUID: Data]()
    private var readSnapshots = [UUID: [CBUUID: Data]]()
    private var pendingBLE: PairingStore.Pending?
    var pairingPendingActivation: Bool { pendingBLE != nil || !pendingWiFiPeers.isEmpty }
    @Published private(set) var nearbyPairingPeers = [NearbyPairingPeer]()
    @Published private(set) var awaitingWiFiCode = false
    private var pendingWiFiPeers = [PairedPeer]()
    private var wifiPairServer: WiFiPairServer?
    private var wifiPairClient: WiFiPairClient?
    private var pairing: PairingResponder?
    private var pairingCentral: UUID?
    private var pairingDeadline: Date?
    private var pairAttempts = 0
    private var pairingTimer: Timer?
    private var volume: VolumeCoordinator?
    private var outputDemandActive = false
    private var outputPausedForInput = false
    private var peerLedger = (UserDefaults.standard.data(forKey: "peerDemandLedgerV3")
        .flatMap { try? JSONDecoder().decode(PeerDemandLedger.self, from: $0) }) ?? PeerDemandLedger()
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
            if self.microphoneStatus != self.microphone.status { self.note("MICROPHONE_STATUS \(self.microphone.status) capturing=\(self.microphone.capturing)") }
            self.microphoneStatus = self.microphone.status
        }
        speaker.changed = { [weak self] in
            guard let self else { return }
            speakerEnabled = speaker.enabled
            speakerStatus = speaker.status
        }
        UserDefaults.standard.set(deviceName, forKey: "deviceName")
        do {
            let peers = try PairingStore.all()
            pairedPeers = peers
            microphone.update(peers: peers)
            speaker.update(peers: peers)
            pairedKeys = peers.map(\.key)
            pairedCount = pairedKeys.count
            do { pendingBLE = try PairingStore.pending() }
            catch { pairingStatus = L("Pending pairing unavailable: %@", error.localizedDescription) }
            isPaired = !pairedKeys.isEmpty
            volume = VolumeCoordinator()
            outputDemandActive = volume?.hasSnapshot == true
            status = volume == nil ? LocalizedStatus("Media volume control is incompatible with this system") : LocalizedStatus("Waiting for Bluetooth")
            if volume == nil { startupIssue = status }
            note("BLUETOOTH_AUTHORIZATION \(CBPeripheralManager.authorization.rawValue)")
            manager = CBPeripheralManager(delegate: self, queue: .main,
                                          options: [CBPeripheralManagerOptionRestoreIdentifierKey: "ShenglinPeripheral"])
            pendingWiFiPeers = try PairingStore.pendingWiFi()
            startWiFi()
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

    func setSpeakerShared(_ id: String, shared: Bool) {
        guard let peer = pairedPeers.first(where: { sourceID(for: $0.key) == id }) else { return }
        do {
            pairedPeers = try PairingStore.setSpeakerShared(peer.key, shared: shared)
            speaker.update(peers: pairedPeers)
            refreshPeerDisplays()
            peerRemovalError = nil
        } catch { peerRemovalError = L("Could not save speaker access. %@", error.localizedDescription) }
    }

    func setMicrophoneEnabled(_ value: Bool) { microphone.setEnabled(value) }

    func setMicrophoneShared(_ id: String, shared: Bool) {
        guard let peer = pairedPeers.first(where: { sourceID(for: $0.key) == id }) else { return }
        do {
            pairedPeers = try PairingStore.setMicrophoneShared(peer.key, shared: shared)
            microphone.update(peers: pairedPeers)
            refreshPeerDisplays()
            peerRemovalError = nil
        } catch { peerRemovalError = L("Could not save microphone access: %@", error.localizedDescription) }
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
        enabled = value
        UserDefaults.standard.set(value, forKey: "listeningEnabled")
        publishWiFiState()
        if value {
            refreshSpace()
            guard manager?.state == .poweredOn else { return }
            publishService()
        } else {
            publishLocalState()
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
            bleProofs.removeAll()
            readSnapshots.removeAll()
            spaceGates.removeAll()
            refreshSpace()
            let change = peerLedger.stopResponding(at: Int64(Date().timeIntervalSince1970))
            persistPeerLedger()
            _ = volume?.release(manual: change.manualAtEnd)
            status = LocalizedStatus("Listening stopped")
        }
    }

    func setNetworkScope(_ scope: NetworkScope) {
        networkScope = scope
        UserDefaults.standard.set(scope.rawValue, forKey: "networkScope")
        spaceGates.removeAll()
        for peer in wifiPeers.values { peer.setNetworkScope(scope) }
        refreshSpace()
        publishLocalState()
        publishWiFiState()
    }

    func setSpaceMode(_ mode: SpaceMode) {
        spaceMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "spaceMode")
        spaceGates.removeAll()
        refreshSpace()
        publishLocalState()
        publishWiFiState()
    }

    private func refreshSpace() {
        let now = Int64(Date().timeIntervalSince1970)
        for central in Array(bleProofs.keys) where bleProofs[central]?.evidence.verified != true {
            bleProofs.removeValue(forKey: central)
        }
        var next = Set<String>()
        for peerKey in pairedKeys where enabled {
            let source = sourceID(for: peerKey)
            var gate = spaceGates[source] ?? SpaceGate()
            let ble = bleProofs.values.contains { $0.key == peerKey }
            let wifi = wifiVerifiedSources.contains(source)
            if gate.allows(spaceMode, ble: ble, wifi: networkScope.allows(lanVerified: wifi, wifiVerified: wifiEvidenceSources.contains(source)), at: now) { next.insert(source) }
            spaceGates[source] = gate
        }
        let removed = allowedSources.subtracting(next)
        let changed = next != allowedSources
        allowedSources = next
        spaceAllowed = !next.isEmpty
        for source in removed {
            let change = peerLedger.stopResponding(to: source, at: now)
            if change.ended {
                _ = volume?.release(manual: change.manualAtEnd)
            }
        }
        refreshPeerDisplays()
        if !removed.isEmpty { persistPeerLedger() }
        if changed {
            publishLocalState()
            publishWiFiState()
        }
    }

    private func refreshPeerDisplays() {
        let displays = pairedPeers.map { peer in
            let source = sourceID(for: peer.key)
            let ble = bleProofs.values.contains { $0.key == peer.key }
            let wifi = wifiVerifiedSources.contains(source)
            let direct = directOnline.contains(source)
            let nearby = allowedSources.contains(source)
            let receives = acceptsRemote(source)
            let sends = remoteReceivers.contains(source)
            let connected = ble || wifi || direct
            let route = ble ? L("Bluetooth") : wifi ? L("LAN") : direct ? L("Direct") : L("Waiting to connect")
            let activity: String
            if !enabled { activity = L("Paused") }
            else if nearby { activity = connected ? L("Ready") : L("Reconnecting") }
            else if direct {
                activity = receives && sends ? L("Both directions") : receives ? L("Respond here") : sends ? L("Peer responds") : L("Nearby only")
            } else if spaceMode.requiresBluetooth && !ble { activity = L("Waiting for Bluetooth") }
            else { activity = L("Waiting for proximity") }
            return PairedPeerDisplay(id: source, name: peer.name,
                link: "\(peer.platform.displayName) · \(route)", space: activity,
                connected: connected, allowsCoordination: nearby || (enabled && direct && (receives || sends)),
                microphoneShared: peer.microphoneShared == true, speakerShared: peer.speakerShared == true,
                canSendToSpeaker: peer.platform == .mac, directAudioPort: peer.directAudioPort,
                directControlPort: peer.directControlPort, remoteDucking: peer.remoteDucking == true, direct: direct && !ble && !wifi)
        }
        if displays != pairedPeerDisplays { pairedPeerDisplays = displays }
    }

    private func sourceID(for key: Data) -> String { Authentication.sign("paired-peer-id", key: key) }

    private func recordBLEProof(from central: UUID, key: Data, update: PeerQuietUpdate) {
        let evidence = bleProofs[central]?.key == key ? bleProofs[central]!.evidence : PeerLinkProof()
        guard evidence.accept(update, key: key, remoteOrigin: localRole(for: key).remote.rawValue) else { return }
        bleProofs[central] = BLEProof(key: key, evidence: evidence)
        refreshSpace()
    }

    func removePeer(_ id: String) {
        guard let peer = pairedPeers.first(where: { sourceID(for: $0.key) == id }) else { return }
        do {
            // Persist first: a Keychain error must leave the live relationship intact.
            let remaining = try PairingStore.removePeer(peer.key)
            pairedPeers = remaining
            microphone.update(peers: remaining)
            speaker.update(peers: remaining)
            pairedKeys = remaining.map(\.key)
            pairedCount = remaining.count
            isPaired = !remaining.isEmpty
            controlLinks.removeValue(forKey: id)?.stop()
            clearRemoteDemand(id)
            wifiPeers.removeValue(forKey: id)?.stop()
            wifiVerifiedSources.remove(id)
            wifiEvidenceSources.remove(id)
            wifiIssues.removeValue(forKey: id)
            wifiVerified = !wifiVerifiedSources.isEmpty
            for central in Array(bleProofs.keys) where bleProofs[central]?.key == peer.key {
                bleProofs.removeValue(forKey: central)
                readSnapshots.removeValue(forKey: central)
                lastAckByCentral.removeValue(forKey: central)
            }
            spaceGates.removeValue(forKey: id)
            refreshSpace()
            persistPeerLedger()
            peerRemovalError = nil
        } catch { peerRemovalError = L("Unpairing failed: %@", error.localizedDescription) }
    }

    func restoreNow() {
        guard let volume else { return }
        peerLedger.takeOver(at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        let result = volume.apply(quiet: false, target: 0)
        lastAction = PeerResult.message(result.0, device: deviceName)
    }

    func beginWiFiPairing() {
        guard enabled else { pairingStatus = L("Turn on Auto Coordination first"); return }
        rejectPairing()
        do {
            let server = try WiFiPairServer(localName: deviceName, platform: .ipad,
                onStatus: { [weak self] status in
                    self?.pairingStatus = status.text
                    if status == .expired { self?.shortCode = nil; self?.pairingMode = false }
                }, onComplete: { [weak self] peer in try self?.stageWiFi(peer) })
            wifiPairServer = server
            shortCode = server.code
            pairingMode = true
            try server.start()
        } catch { pairingStatus = L("Could not start pairing: %@", error.localizedDescription); pairingMode = false; shortCode = nil }
    }

    func browseWiFiPairing() {
        guard enabled else { pairingStatus = L("Turn on Auto Coordination first"); return }
        rejectPairing()
        pairingMode = true
        let client = WiFiPairClient(localName: deviceName, platform: .ipad,
            onDevices: { [weak self] in self?.nearbyPairingPeers = $0 },
            onStatus: { [weak self] status in
                self?.pairingStatus = status.text
                if status == .disconnected { self?.awaitingWiFiCode = false }
                if status == .expired { self?.pairingMode = false; self?.awaitingWiFiCode = false }
            }, onReadyForCode: { [weak self] in self?.awaitingWiFiCode = true },
            onComplete: { [weak self] peer in try self?.stageWiFi(peer) })
        wifiPairClient = client
        client.start()
    }

    func chooseWiFiPeer(_ id: String) { wifiPairClient?.choose(id) }

    func submitWiFiCode(_ code: String) {
        do { try wifiPairClient?.enterCode(code.trimmingCharacters(in: .whitespacesAndNewlines)) }
        catch { pairingStatus = L("Could not verify pairing: %@", error.localizedDescription) }
    }

    private func stageWiFi(_ peer: PairedPeer) throws {
        try PairingStore.stageWiFi(peer)
        pendingWiFiPeers = try PairingStore.pendingWiFi()
        shortCode = nil
        pairingMode = false
        awaitingWiFiCode = false
        nearbyPairingPeers = []
        pairingStatus = L("Code verified. Waiting for the new device to connect.")
        startWiFi()
    }

    private func expirePendingPairs() {
        if let pendingBLE, pendingBLE.expiresAt <= Date() {
            self.pendingBLE = nil
            pairingStatus = L("Pairing verification timed out. Add the device again.")
        }
        guard !pendingWiFiPeers.isEmpty else { return }
        do {
            let active = try PairingStore.pendingWiFi()
            let keys = Set(active.map(\.key))
            for peer in pendingWiFiPeers where !keys.contains(peer.key) && !pairedKeys.contains(peer.key) {
                let source = sourceID(for: peer.key)
                wifiPeers.removeValue(forKey: source)?.stop()
                wifiVerifiedSources.remove(source)
                wifiEvidenceSources.remove(source)
                wifiIssues.removeValue(forKey: source)
            }
            if active.count != pendingWiFiPeers.count {
                pendingWiFiPeers = active
                pairingStatus = L("Pairing verification timed out. Add the device again.")
            }
        } catch { pairingStatus = L("Could not check pending pairing: %@", error.localizedDescription) }
    }

    private func localRole(for key: Data) -> PeerRole {
        (pairedPeers + pendingWiFiPeers).first(where: { $0.key == key })?.localRole ?? .responder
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
            pairing = nil
            pairingCentral = nil
            pairResponseData = nil
            pairAttempts = 0
            shortCode = try PairingCode.generate()
            peerName = ""
            pairingMode = true
            pairingDeadline = Date().addingTimeInterval(120)
            pairingStatus = L("You can try the code up to three times")
            pairingTimer?.invalidate()
            pairingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let deadline = self.pairingDeadline, Date() >= deadline else { return }
                    self.cancelPairing(reason: L("Pairing timed out. Start again."))
                }
            }
        } catch { pairingStatus = L("Could not prepare pairing: %@", error.localizedDescription) }
    }

    func rejectPairing() {
        wifiPairServer?.stop(); wifiPairServer = nil
        wifiPairClient?.stop(); wifiPairClient = nil
        nearbyPairingPeers = []
        awaitingWiFiCode = false
        cancelPairing(reason: L("Unpaired"))
    }

    private func cancelPairing(reason: String) {
        if let pairing, let central = pairingCentral {
            publishPair(PairingFrame(kind: .reject, session: pairing.session), to: central)
        }
        pairing = nil
        pairingCentral = nil
        shortCode = nil
        peerName = ""
        pairingMode = false
        pairingDeadline = nil
        pairingTimer?.invalidate()
        pairingTimer = nil
        pairingStatus = reason
    }

    private func finishPairing(_ frame: PairingFrame) {
        guard let key = pairing?.confirmedKey, let central = pairingCentral else { return }
        do {
            pendingBLE = try PairingStore.stage(key, name: peerName)
            pairingStatus = L("Code verified. Waiting for the new device to connect.")
            pairingMode = false
            pairingDeadline = nil
            pairingTimer?.invalidate()
            pairingTimer = nil
            publishPair(frame, to: central)
            pairing = nil
            pairingCentral = nil
            shortCode = nil
            peerName = ""
        } catch { cancelPairing(reason: L("Could not save new pairing: %@", error.localizedDescription)) }
    }

    private func publishPair(_ frame: PairingFrame, to central: UUID) {
        guard let data = try? JSONEncoder().encode(frame), let manager, let pairResponseCharacteristic else { return }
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
            bleProofs.removeAll()
            readSnapshots.removeAll()
            refreshSpace()
            if pairingDeadline != nil { cancelPairing(reason: L("Bluetooth off. Pairing stopped.")) }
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
                snapshot = lastAckByCentral[central] ?? Data()
            case Self.peerStateID:
                expirePeerRequests()
                snapshot = bleProofs[central].flatMap { currentLocalState(key: $0.key) } ?? Data()
            case Self.pairInfoID:
                snapshot = (try? JSONEncoder().encode(PairingFrame(kind: .info, session: Data(),
                    name: deviceName, pairingMode: pairingMode && (pairingDeadline.map { $0 > Date() } ?? false)))) ?? Data()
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
           let update = try? JSONDecoder().decode(PeerQuietUpdate.self, from: data) {
            receivePeerUpdate(update, request: request, peripheral: peripheral)
            return
        }
        peripheral.respond(to: request, withResult: .unlikelyError)
    }

    private func persistPeerLedger() {
        UserDefaults.standard.set(try? JSONEncoder().encode(peerLedger), forKey: "peerDemandLedgerV3")
    }

    private func expirePeerRequests() {
        let now = Int64(Date().timeIntervalSince1970)
        observeManualTakeover(at: now)
        let change = peerLedger.expire(at: now)
        if change.ended { persistPeerLedger() }
        let result = coordinateOutput(at: now, manualAtEnd: change.manualAtEnd)
        if result.0 != "alreadyQuiet" && result.0 != "alreadyRestored" {
            lastAction = PeerResult.message(result.0, device: deviceName)
        }
    }

    private func prepareForSharedInput(at now: Int64) throws {
        guard let volume else { throw audioFailure(L("Volume status unavailable. Cannot start sharing safely.")) }
        let demand = enabled && peerLedger.activeCount(at: now) > 0
        // An idle capture must not create a volume baseline for a future, unrelated round.
        guard demand || volume.hasSnapshot else { return }
        observeManualTakeover(at: now)
        let result = demand ? volume.pauseForLocalInput() : volume.apply(quiet: false, target: 0)
        guard !["restoreFailed", "readFailed", "readFailedAfterSet"].contains(result.0) else {
            throw audioFailure(L("Could not restore local media volume. Try again later."))
        }
        if demand && result.0 == "preservedManualOrRoute" {
            peerLedger.takeOver(at: now)
            persistPeerLedger()
        }
        outputPausedForInput = demand
    }

    private func setSpeakerVolume(_ value: Float, at now: Int64) {
        guard volume?.setSpeakerVolume(value) == true,
              !peerLedger.manualTakeover, peerLedger.activeCount(at: now) > 0 else { return }
        peerLedger.takeOver(at: now)
        persistPeerLedger()
    }

    private func coordinateOutput(at now: Int64, manualAtEnd: Bool = false) -> (String, Int) {
        guard let volume else { return ("unsupported", -1) }
        let demand = enabled && peerLedger.activeCount(at: now) > 0
        guard demand else {
            guard outputDemandActive || (volume.hasSnapshot && !volume.isRestoring) else { return ("alreadyRestored", -1) }
            outputDemandActive = false
            outputPausedForInput = false
            return volume.release(manual: manualAtEnd)
        }
        let recording = microphone.capturing ? true : sampleRecording()
        let manual = peerLedger.manualTakeover
        if manual {
            outputDemandActive = true
            outputPausedForInput = false
            return volume.release(manual: true)
        }
        if !VolumePolicy.remoteDuckingAllowed(hasDemand: demand, localRecording: recording, manual: manual) {
            if !outputPausedForInput {
                let restored = volume.pauseForLocalInput()
                outputDemandActive = true
                if ["restoreFailed", "readFailed", "readFailedAfterSet"].contains(restored.0) {
                    return restored
                }
                if restored.0 == "preservedManualOrRoute" {
                    peerLedger.takeOver(at: now)
                    persistPeerLedger()
                    return restored
                }
            }
            outputDemandActive = true
            outputPausedForInput = true
            return (recording == true ? "protectedLocal" : "unknown", -1)
        }
        outputDemandActive = true
        outputPausedForInput = false
        let result = volume.apply(quiet: true, target: Float(UserDefaults.standard.double(forKey: "targetVolume")))
        if result.0 == "preservedManualOrRoute" {
            peerLedger.takeOver(at: now)
            persistPeerLedger()
        }
        return result
    }

    private func observeManualTakeover(at now: Int64) {
        guard peerLedger.activeCount(at: now) > 0,
              volume?.manualOrRouteChanged() == true else { return }
        peerLedger.takeOver(at: now)
        persistPeerLedger()
        _ = volume?.release(manual: true)
        lastAction = L("Kept your volume or output selection")
    }

    private func receivePeerUpdate(_ update: PeerQuietUpdate, request: CBATTRequest,
                                   peripheral: CBPeripheralManager) {
        guard enabled else { peripheral.respond(to: request, withResult: .unlikelyError); return }
        let now = Int64(Date().timeIntervalSince1970)
        let authenticatedKey: Data
        if let pendingKey = pendingBLE?.key, update.valid(key: pendingKey, expectedOrigin: PeerRole.initiator.rawValue, now: now) {
            do {
                pairedPeers = try PairingStore.promotePending()
                pendingBLE = nil
                pairedKeys = pairedPeers.map(\.key)
                pairedCount = pairedKeys.count
                startWiFi()
                isPaired = true
                pairingStatus = L("Paired. Device added.")
                authenticatedKey = pendingKey
            } catch {
                peripheral.respond(to: request, withResult: .unlikelyError)
                pairingStatus = L("Could not activate new pairing: %@", error.localizedDescription)
                return
            }
        } else if let matched = pairedPeers.first(where: { update.valid(key: $0.key, expectedOrigin: $0.localRole.remote.rawValue, now: now) })?.key {
            authenticatedKey = matched
        } else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        let central = request.central.identifier
        recordBLEProof(from: central, key: authenticatedKey, update: update)
        let ack = processPeerUpdate(update, key: authenticatedKey, now: now)
        lastAckByCentral[central] = try? JSONEncoder().encode(ack)
        lastAction = PeerResult.message(ack.result, device: deviceName)
        peripheral.respond(to: request, withResult: .success)
        publishAck(to: central)
        publishLocalState()
    }

    private func processPeerUpdate(_ update: PeerQuietUpdate, key: Data, now: Int64, direct: Bool = false) -> PeerStateAck {
        let currentTarget = Float(UserDefaults.standard.double(forKey: "targetVolume"))
        let id = sourceID(for: key)
        let source = direct ? DirectCoordination.source(id) : id
        guard enabled else {
            return PeerStateAck(origin: localRole(for: key).rawValue, revision: update.revision, quiet: update.quiet,
                                result: "paused", targetMilli: Int((currentTarget * 1000).rounded()), key: key)
        }
        guard direct ? acceptsRemote(id) : allowedSources.contains(source) else {
            return PeerStateAck(origin: localRole(for: key).rawValue, revision: update.revision, quiet: update.quiet,
                                result: "outsideSpace", targetMilli: Int((currentTarget * 1000).rounded()), key: key)
        }
        observeManualTakeover(at: now)
        let change = peerLedger.accept(update, from: source, expectedOrigin: localRole(for: key).remote.rawValue,
                                       key: key, at: now)
        persistPeerLedger()
        if change.accepted, let targetMilli = update.targetMilli {
            UserDefaults.standard.set(Double(targetMilli) / 1000, forKey: "targetVolume")
        }
        let target = Float(UserDefaults.standard.double(forKey: "targetVolume"))
        let result = coordinateOutput(at: now, manualAtEnd: change.manualAtEnd)
        return PeerStateAck(origin: localRole(for: key).rawValue, revision: update.revision, quiet: update.quiet,
                            result: result.0, targetMilli: Int((target * 1000).rounded()), key: key)
    }

    private func currentLocalState(key: Data) -> Data? {
        let update = makeLocalState(key: key)
        return try? JSONEncoder().encode(update)
    }

    private func makeLocalState(key: Data) -> PeerQuietUpdate {
        // The system exposes no recording owner, so our capture cannot prove another app is idle.
        let recording = microphone.capturing ? nil : sampleRecording()
        return signLocalState(key: key, recording: recording, allowed: allowedSources.contains(sourceID(for: key)))
    }

    private func signLocalState(key: Data, recording: Bool?, allowed: Bool) -> PeerQuietUpdate {
        let now = Int64(Date().timeIntervalSince1970)
        let clock = UInt64(Date().timeIntervalSince1970 * 1000)
        localRevision = max(clock, localRevision &+ 1)
        UserDefaults.standard.set(String(localRevision), forKey: "localPeerRevisionV3")
        return PeerQuietUpdate(origin: localRole(for: key).rawValue, revision: localRevision,
                               quiet: recording == true && enabled && allowed,
                               known: !enabled || recording != nil,
                               validUntil: now + PeerTiming.leaseSeconds, key: key)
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

    private func startWiFi() {
        startPairedLinks()
        for record in pairedPeers + pendingWiFiPeers {
            let peerKey = record.key
            let source = sourceID(for: peerKey)
            guard wifiPeers[source] == nil else { continue }
            let peer = WiFiPeer(localOrigin: record.localRole.rawValue, remoteOrigin: record.localRole.remote.rawValue,
                                listens: record.transport == .wifiDirect && record.localRole == .initiator,
                                key: peerKey, localUpdate: { [unowned self] in
                self.makeLocalState(key: peerKey)
            }, localName: { [unowned self] in self.deviceName },
            receiveName: { [unowned self] name in
                guard let index = self.pairedPeers.firstIndex(where: { $0.key == peerKey }),
                      self.pairedPeers[index].name != name else { return }
                do {
                    try PairingStore.updateName(peerKey, name: name)
                    self.pairedPeers[index].name = name
                    self.refreshPeerDisplays()
                } catch { self.pairingStatus = L("Could not save device name: %@", error.localizedDescription) }
            }, receiveUpdate: { [unowned self] update in
                guard self.pairedKeys.contains(peerKey) else { return ("stalePairing", nil) }
                let ack = self.processPeerUpdate(update, key: peerKey,
                                                 now: Int64(Date().timeIntervalSince1970))
                self.lastAction = PeerResult.message(ack.result, device: self.deviceName)
                return (ack.result, ack.targetMilli)
            }, verifiedChanged: { [unowned self] verified in
                if verified {
                    if self.pendingWiFiPeers.contains(where: { $0.key == peerKey }) {
                        do {
                            self.pairedPeers = try PairingStore.promoteWiFi(peerKey)
                            self.startPairedLinks()
                            self.pendingWiFiPeers.removeAll { $0.key == peerKey }
                            self.pairedKeys = self.pairedPeers.map(\.key)
                            self.pairedCount = self.pairedKeys.count
                            self.isPaired = !self.pairedKeys.isEmpty
                            self.pairingStatus = L("Paired. Device added.")
                        } catch { self.pairingStatus = L("Could not activate new pairing: %@", error.localizedDescription); return }
                    }
                    self.wifiVerifiedSources.insert(source)
                }
                else { self.wifiVerifiedSources.remove(source) }
                self.wifiVerified = !self.wifiVerifiedSources.isEmpty
                self.refreshSpace()
                if verified { self.wifiPeers[source]?.sendCurrentState() }
            }, networkScope: networkScope, wifiEvidenceChanged: { [unowned self] verified in
                if verified { self.wifiEvidenceSources.insert(source) }
                else { self.wifiEvidenceSources.remove(source) }
                self.refreshSpace()
            }, onIssue: { [unowned self] issue in
                self.wifiIssues[source] = issue
                self.wifiIssue = self.wifiIssues.values.sorted().first
            })
            wifiPeers[source] = peer
            peer.start()
        }
    }

    private func publishWiFiState() {
        for peer in wifiPeers.values { peer.sendCurrentState() }
    }

    private func publishLocalState() {
        guard let manager, let characteristic = peerStateCharacteristic else { return }
        for central in characteristic.subscribedCentrals ?? [] {
            guard let key = bleProofs[central.identifier]?.key,
                  let data = currentLocalState(key: key) else { continue }
            _ = manager.updateValue(data, for: characteristic, onSubscribedCentrals: [central])
        }
    }

    private func receivePeerAck(_ request: CBATTRequest, peripheral: CBPeripheralManager) {
        guard let key = bleProofs[request.central.identifier]?.key,
              let data = request.value, data.count <= 512,
              let ack = try? JSONDecoder().decode(PeerStateAck.self, from: data),
              ack.valid(key: key, expectedOrigin: localRole(for: key).remote.rawValue) else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        note("PEER ACK rev=\(ack.revision) result=\(ack.result)")
        peripheral.respond(to: request, withResult: .success)
    }

    private func receivePairWrite(_ request: CBATTRequest, peripheral: CBPeripheralManager) {
        guard enabled, let data = request.value, data.count <= 512,
              let frame = try? JSONDecoder().decode(PairingFrame.self, from: data), frame.version == 3 else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        if frame.kind == .start {
            guard pairingMode, shortCode != nil, pairingDeadline.map({ $0 > Date() }) == true,
                  pairAttempts < 3, pairing == nil else {
                peripheral.respond(to: request, withResult: .unlikelyError)
                return
            }
            do {
                let session = try PairingResponder(start: frame, code: shortCode!, responderName: deviceName)
                pairAttempts += 1
                pairing = session
                pairingCentral = request.central.identifier
                peerName = PeerName.display(frame.name, fallback: "Mac")
                pairingStatus = L("Checking the code entered on %@", peerName)
                peripheral.respond(to: request, withResult: .success)
                publishPair(session.offerFrame, to: request.central.identifier)
            } catch { peripheral.respond(to: request, withResult: .unlikelyError) }
            return
        }
        guard let pairing, pairingCentral == request.central.identifier,
              frame.session == pairing.session else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        do {
            switch frame.kind {
            case .confirm:
                let finish = try pairing.receiveConfirm(frame)
                peripheral.respond(to: request, withResult: .success)
                finishPairing(finish)
            case .reject:
                peripheral.respond(to: request, withResult: .success)
                cancelPairing(reason: L("The other device canceled pairing"))
            default:
                peripheral.respond(to: request, withResult: .unlikelyError)
            }
        } catch {
            peripheral.respond(to: request, withResult: .success)
            failPairingAttempt(reason: error.localizedDescription)
        }
    }

    private func failPairingAttempt(reason: String) {
        if let pairing, let central = pairingCentral {
            publishPair(PairingFrame(kind: .reject, session: pairing.session), to: central)
        }
        pairing = nil
        pairingCentral = nil
        peerName = ""
        if pairAttempts >= 3 { cancelPairing(reason: L("No attempts left. Start pairing again.")) }
        else { pairingStatus = L("%@. Attempts left: %@", reason, 3 - pairAttempts) }
    }

    private func publishAck(to id: UUID) {
        guard let manager, let stateAckCharacteristic, let data = lastAckByCentral[id],
              let central = stateAckCharacteristic.subscribedCentrals?.first(where: { $0.identifier == id }) else { return }
        _ = manager.updateValue(data, for: stateAckCharacteristic, onSubscribedCentrals: [central])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        if characteristic.uuid == Self.stateAckID { subscribed.insert(central.identifier) }
        if characteristic.uuid == Self.peerStateID { publishLocalState() }
        status = LocalizedStatus("Bluetooth device connected")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        if characteristic.uuid == Self.pairResponseID, pairingCentral == central.identifier,
           pairing?.confirmedKey == nil {
            pairing = nil
            pairingCentral = nil
            pairResponseData = nil
            peerName = ""
            pairingStatus = L("Connection lost. Retry with the same code before it expires.")
        }
        readSnapshots[central.identifier]?.removeValue(forKey: characteristic.uuid)
        guard characteristic.uuid == Self.stateAckID else { return }
        readSnapshots.removeValue(forKey: central.identifier)
        subscribed.remove(central.identifier)
        lastAckByCentral.removeValue(forKey: central.identifier)
        if bleProofs.removeValue(forKey: central.identifier) != nil {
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
    private func acceptsRemote(_ id: String) -> Bool {
        enabled && pairedPeers.contains { $0.remoteDucking == true && sourceID(for: $0.key) == id }
    }

    func setRemoteDucking(_ id: String, enabled: Bool) {
        guard let peer = pairedPeers.first(where: { sourceID(for: $0.key) == id }) else { return }
        do {
            pairedPeers = try PairingStore.setRemoteDucking(peer.key, enabled: enabled)
            if !enabled { clearRemoteDemand(id) }
            refreshPeerDisplays()
            peerRemovalError = nil
        } catch { peerRemovalError = L("Could not save device settings. %@", error.localizedDescription) }
    }

    private func clearRemoteDemand(_ id: String) {
        let source = DirectCoordination.source(id)
        guard peerLedger.records[source]?.validUntil != nil else { return }
        let now = Int64(Date().timeIntervalSince1970)
        let change = peerLedger.stopResponding(to: source, at: now)
        persistPeerLedger()
        if change.ended { _ = coordinateOutput(at: now, manualAtEnd: change.manualAtEnd) }
    }

    private func startPairedLinks() {
        for peer in pairedPeers where peer.platform == .mac {
            let id = sourceID(for: peer.key)
            if controlLinks[id] == nil { configureDirect(peer, id: id) }
        }
    }

    private func configureDirect(_ peer: PairedPeer, id: String) {
        let link = DirectCoordination(peer: peer, outgoing: { [unowned self] requested in
            var frame = CoordinationFrame(acceptsRequests: self.acceptsRemote(id), requestedByPeer: requested && self.enabled) {
                let recording = self.microphone.capturing ? nil : self.sampleRecording()
                guard recording != false else { return nil }
                return self.signLocalState(key: peer.key, recording: recording, allowed: true)
            }
            if let current = self.pairedPeers.first(where: { $0.key == peer.key }),
               current.microphoneShared == true || current.speakerShared == true {
                frame.audioPort = current.directAudioPort
            }
            return frame
        }, incoming: { [unowned self] request in
            guard let request else { self.clearRemoteDemand(id); return }
            let ack = self.processPeerUpdate(request, key: peer.key, now: Int64(Date().timeIntervalSince1970), direct: true)
            self.lastAction = PeerResult.message(ack.result, device: self.deviceName)
        }, state: { [unowned self] online, accepts in
            if online { self.directOnline.insert(id) }
            else { self.directOnline.remove(id); self.clearRemoteDemand(id) }
            if accepts { self.remoteReceivers.insert(id) }
            else { self.remoteReceivers.remove(id) }
            self.refreshPeerDisplays()
        })
        controlLinks[id] = link
        link.start()
    }
}

import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import os
import ServiceManagement
import UniformTypeIdentifiers

struct PeerDisplay: Identifiable, Equatable {
    enum Kind: Equatable {
        case pad(fallback: String, target: Double?)
        case direct(requiresBLE: Bool)
    }
    let id: String
    let name: String
    let platform: PeerPlatform
    let kind: Kind
    let bluetooth: Bool
    let lan: Bool
    let spaceAllowed: Bool
    let pending: Bool

    var isPad: Bool {
        if case .pad = kind { return true }
        return false
    }
    var connected: Bool { bluetooth || lan || direct }
    private var transport: String {
        if case .pad(let fallback, _) = kind {
            return bluetooth ? L("Bluetooth verified") : lan ? L("LAN verified") : fallback
        }
        if bluetooth && lan { return L("Bluetooth and LAN verified") }
        if bluetooth { return L("Bluetooth verified") }
        return lan ? L("LAN verified") : L("Disconnected")
    }
    var link: String {
        if case .pad = kind { return transport }
        return "\(platform.displayName) · \(transport)"
    }
    var status: String {
        if case .direct(let requiresBLE) = kind {
            if pending { return L("%@: verifying new pairing", name) }
            if requiresBLE { return L("%@: waiting for Bluetooth proximity verification", name) }
        }
        return "\(name) · \(transport) · \(spaceAllowed ? (connected ? L("Coordination allowed") : L("Reconnection grace period")) : L("Waiting for proximity requirements"))"
    }
    var supportsAudio: Bool { platform != .mac }
    var direct = false
    var directConfigured = false
    var acceptsRemote = false
    var remoteAccepts = false

    var route: String {
        if pending { return L("Verifying pairing") }
        if direct && !bluetooth && !lan { return L("Direct") }
        if !connected {
            if directConfigured { return platform == .ipad ? L("Open Shenglin on iPad") : L("Retrying direct connection") }
            return platform == .ipad ? L("Looking for paired devices") : L("Disconnected")
        }
        return bluetooth ? L("Bluetooth") : L("LAN")
    }

    func activity(enabled: Bool) -> String {
        if pending { return L("Awaiting confirmation") }
        if !enabled { return L("Paused") }
        if !connected { return spaceAllowed ? L("Reconnecting") : L("Paired") }
        if direct && !spaceAllowed {
            switch (acceptsRemote, remoteAccepts) {
            case (true, true): return L("Both directions")
            case (true, false): return L("Respond here")
            case (false, true): return L("Peer responds")
            default: return L("Nearby only")
            }
        }
        return spaceAllowed ? L("Ready") : L("Outside proximity rules")
    }
}

@MainActor private final class PeerSession {
    enum Activation: Equatable {
        case active, waitingForLink, waitingForAck(until: Date)
    }

    let id: String
    var peer: PairedPeer
    var activation: Activation
    var ble: BLEClient?
    var lan: WiFiPeer?
    var bluetooth = BLEConnectionState.message(L("Connecting"))
    var gate = SpaceGate()
    var allowed: Bool { gate.allowed }
    var target: Double?
    var editing = false
    var pendingTargetMilli: Int64?
    var lastAck: UInt64 = 0

    init(id: String, peer: PairedPeer, activation: Activation) {
        self.id = id
        self.peer = peer
        self.activation = activation
    }

    var legacyPad: Bool { peer.platform == .ipad && peer.transport == nil }
    var pending: Bool { activation != .active }

    func display(_ mode: SpaceMode) -> PeerDisplay {
        let kind: PeerDisplay.Kind = legacyPad
            ? .pad(fallback: bluetooth.text, target: target)
            : .direct(requiresBLE: mode.requiresBluetooth && !bluetooth.isReady && !allowed)
        return PeerDisplay(id: id, name: peer.name, platform: peer.platform, kind: kind,
                           bluetooth: bluetooth.isReady, lan: lan?.verified == true,
                           spaceAllowed: allowed, pending: pending)
    }

    func publish() {
        ble?.sendCurrentState()
        lan?.sendCurrentState()
    }

    func stop() {
        ble?.stop()
        lan?.stop()
    }
}

@MainActor final class AppModel: ObservableObject {
    let iPadInstallation = IPadInstallationModel()
    @Published private(set) var speakerStatus = ""
    @Published private(set) var speakerDriverReady = false
    @Published private(set) var lastAction = L("No volume changes yet")
    @Published private(set) var lastAckSequence: UInt64?
    @Published private(set) var sources = [SourceCandidate]()
    @Published private(set) var sourceActivityUnknown = false
    @Published private(set) var virtualMicrophoneAvailable = false
    @Published private var physicalInputNames = [String: String]()
    @Published private var peerNamesAvailable = false
    @Published private var microphoneAgentError: String?
    @Published private var forensicStatuses = [String: ForensicStatus]()
    @Published private(set) var microphoneShortcuts = [String: MicrophoneHotKey]()
    @Published private(set) var sharedShortcutEnabled: Bool
    @Published private(set) var sharedShortcutActive = false
    @Published private(set) var recordingShortcutFor: String?
    @Published private(set) var shortcutMessage = ""
    @Published private(set) var diagnosticMessage = ""
    @Published private(set) var inputState = InputObservation.active(0, false)
    @Published private(set) var peerDisplays = [PeerDisplay]()
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginItemBusy = false
    @Published private(set) var nearbyPads = [NearbyPad]()
    @Published private(set) var pairingStatus = ""
    @Published var pairingCodeInput = ""
    @Published private(set) var pairingAwaitingCode = false
    @Published private(set) var pairingPadName = ""
    @Published private(set) var pairingActive = false
    @Published var macTarget = 0.0
    @Published private(set) var localDuckingEnabled: Bool
    @Published var localDuckingTarget: Double
    @Published private(set) var outputStatus = L("App volume unchanged")
    @Published private(set) var outputNotice: String?
    @Published private(set) var protectedOutputStatus = L("No native input apps protected")
    @Published private(set) var browserStatus = L("No tabs connected. Use the extension for browser recording.")
    @Published private(set) var networkScope: NetworkScope
    @Published private(set) var spaceMode: SpaceMode
    @Published private(set) var nearbyMacs = [NearbyPairingPeer]()
    @Published private(set) var macPairCode: String?
    @Published private(set) var macPairStatus = ""
    @Published private(set) var macPairAwaitingCode = false
    @Published private(set) var macPairBrowsing = false
    @Published private(set) var driverInstalling = false
    @Published private(set) var driverInstallStatus = ""
    @Published var macPairCodeInput = ""
    @Published var showPairing = false
    @Published var errorMessage = ""
    private var microphoneUpdateError: String?
    @Published private(set) var enabled: Bool

    private let preferences = MacPreferences.defaults
    private let connectionLog = Logger(subsystem: "local.shenglin.mac", category: "connections")
    private let runLock: RunLock? = CommandLine.arguments.contains(where: { $0.hasPrefix("--microphone-agent") || $0 == "--browser-native-host" || $0 == "--output-validation" }) ? nil : RunLock()
    private var controlLinks = [String: DirectCoordination]()
    @Published private var directOnline = Set<String>()
    @Published private var remoteReceivers = Set<String>()
    @Published private var remoteAllowed = Set<String>()
    @Published private var directConfigured = Set<String>()
    private var sessions = [String: PeerSession]()
    private var macPairing: WiFiPairing?
    private var lastPendingMacCheck = Date.distantPast
    private var quitting = false
    private var pairClient: PairClient?
    private var controlServer: ControlServer?
    // smd 可能长期不回复。所有服务操作串行执行，主线程只消费结果。
    private let serviceQueue = DispatchQueue(label: "Shenglin.ServiceManagement", qos: .utility)
    private var microphoneServicePending = false
    private var microphoneServiceEnabled: Bool?
    private var lastAgentStatusRead = Date.distantPast
    private var pendingPad: PeerSession? {
        sessions.values.first { $0.legacyPad && $0.pending }
    }
    private var input: InputActivity?
    private var hotKeys: MicrophoneHotKeys?
    private let muteFeedback = NSSound(named: NSSound.Name("Ping"))
    private var shortcutMonitor: Any?
    private let localOutput = ApplicationOutput()
    private let browser = BrowserAdapter()
    private var outputRound = OutputRound()
    private var observedInputDemand: [Bool]?
    private var peerLedger = (MacPreferences.defaults.data(forKey: "peerDemandLedgerV3")
        .flatMap { try? JSONDecoder().decode(PeerDemandLedger.self, from: $0) }) ?? PeerDemandLedger()
    private var timer: Timer?
    private var started = false
    private var pairingGeneration = 0
    private var credentialLoadGeneration = 0

    var localMacName: String { PeerName.display(Host.current().localizedName, fallback: "Mac") }
    var paired: Bool { peerDisplays.contains { !$0.pending || $0.isPad } }
    var pairingPendingActivation: Bool { peerDisplays.contains(where: \.pending) }
    var connection: String {
        let statuses = peerDisplays.map { $0.direct ? "\($0.name) · \($0.route) · \($0.activity(enabled: enabled))" : $0.status }
        return statuses.isEmpty ? L("No devices paired") : statuses.joined(separator: "；")
    }
    var isConnected: Bool { peerDisplays.contains(where: \.connected) }

    private func nativePIDs(_ pids: Set<pid_t>) -> Set<pid_t> {
        Set(pids.filter { let identities = sourceIdentities(pid: $0); return !identities.isEmpty && !isBrowser(identities) })
    }
    var inputCount: Int { nativePIDs(input?.participatingPIDs ?? []).count + browser.pages.filter { $0.role == "conversation" && $0.input == "active" }.count }
    private var needsQuiet: Bool { inputCount > 0 }
    // PIDs and validity must come from the same poll; inputState is an asynchronously delivered UI projection.
    private var inputKnown: Bool { needsQuiet || (input?.lastObservation.error == nil && browser.known &&
        (input?.participatingPIDs.allSatisfy { !sourceIdentities(pid: $0).isEmpty } ?? true)) }
    var localInputActive: Bool { !nativePIDs(input?.localDemandPIDs ?? []).isEmpty || browser.needsQuiet }
    var coordinationStatus: String {
        if !enabled { return L("Auto Coordination paused") }
        let peers = peerDisplays.filter { !$0.pending }
        let ready = peers.filter { $0.connected && ($0.spaceAllowed || ($0.direct && ($0.acceptsRemote || $0.remoteAccepts))) }.count
        if ready > 0 { return L("Devices ready: %@", ready) }
        if pairingPendingActivation { return L("Verifying new pairing") }
        if peers.isEmpty { return localDuckingEnabled ? L("Local Coordination is on") : L("No devices added") }
        if peers.contains(where: \.direct) { return L("Nearby only") }
        if peers.contains(where: \.spaceAllowed) { return L("Waiting for devices to reconnect") }
        return peers.contains(where: \.connected) ? L("Waiting for proximity requirements") : L("Waiting for devices to connect")
    }
    var inputError: String? {
        inputState.error ?? microphoneAgentError
    }
    var spaceStatus: String {
        let total = peerDisplays.filter { !$0.pending || $0.isPad }.count
        return L("Devices meeting proximity requirements: %@ / %@", peerDisplays.filter(\.spaceAllowed).count, total)
    }

    var iconName: String {
        if runLock == nil { return "exclamationmark.triangle.fill" }
        if !enabled { return "waveform.slash" }
        if paired && !isConnected { return "exclamationmark.circle" }
        return inputState.localRecording ? "waveform.circle.fill" : "waveform"
    }

    private func recordConnection(_ event: String) {
        let pads = peerDisplays.filter(\.isPad)
        let direct = peerDisplays.filter { !$0.isPad }
        connectionLog.notice("event=\(event, privacy: .public) pid=\(getpid()) app=\(Bundle.main.bundleURL.path, privacy: .public) padPaired=\(pads.count) padAllowed=\(pads.filter(\.spaceAllowed).count) macPaired=\(direct.filter { !$0.pending }.count) macVerified=\(direct.filter(\.lan).count) macAllowed=\(direct.filter(\.spaceAllowed).count)")
    }

    init() {
        enabled = preferences.object(forKey: "coordinationEnabled") as? Bool ?? true
        sharedShortcutEnabled = preferences.bool(forKey: "shareMicrophoneHotKeys")
        networkScope = NetworkScope(rawValue: preferences.string(forKey: "networkScope") ?? "") ?? .wifi
        spaceMode = SpaceMode(rawValue: preferences.string(forKey: "spaceMode") ?? "") ?? .nearbyOrWiFi
        macTarget = preferences.object(forKey: "remoteApplicationGain") as? Double ?? 0.25
        localDuckingEnabled = preferences.object(forKey: "localDuckingEnabled") as? Bool ?? true
        localDuckingTarget = preferences.object(forKey: "localApplicationGain") as? Double ?? 0.25
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--microphone-agent") || $0 == "--browser-native-host" || $0 == "--output-validation" }) { return }
        guard runLock != nil else {
            Task { @MainActor in NSApp.terminate(nil) }
            return
        }
        Task { @MainActor [weak self] in self?.start() }
    }

    func start() {
        guard !started, runLock != nil else { return }
        started = true
        recordConnection("startup")
        updateLoginItem()
        checkMicrophoneService(registerIfNeeded: true)
        do {
            controlServer = try ControlServer { [weak self] request in
                await self?.handleControl(request) ?? ControlResponse(ok: false, message: L("App is quitting"), status: nil)
            }
        } catch { errorMessage = L("Local control unavailable: %@", error.localizedDescription) }
        refreshSources()
        refreshPhysicalInputNames()
        var devicesProperty = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesProperty, .main) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshPhysicalInputNames() }
        }
        restoreMicrophoneShortcuts()
        if let issue = LegacyOutputRecovery.recover() { errorMessage = issue }
        _ = peerLedger.expire(at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        input = InputActivity { [weak self] observation in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inputState = observation
                self.publishLocalDemand()
                self.updateOutputQuiet()
            }
        }
        input?.poll()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMicrophoneAgentStatus()
                self?.input?.poll()
                self?.browser.expire()
                self?.publishInputDemandIfChanged()
                self?.updateOutputQuiet()
                self?.expirePendingPairing()
                self?.expirePendingMacPeers()
                self?.refreshSpace()
                self?.expirePeerRequests()
            }
        }
        let generation = credentialLoadGeneration
        Task.detached { [weak self] in
            do {
                let peers = try PairingStore.peers()
                var pending: PairingStore.Pending?
                var pendingError: String?
                do { pending = try PairingStore.pending(excluding: peers) }
                catch { pendingError = L("Could not read pending pairing: %@", error.localizedDescription) }
                await self?.loadedKeys(peers, pending: pending, errorMessage: pendingError, generation: generation)
            } catch {
                await self?.startupFailed(error.localizedDescription, generation: generation)
            }
        }
    }

    private func loadedKeys(_ peers: [PairedPeer], pending: PairingStore.Pending?,
                            errorMessage: String?, generation: Int) {
        guard generation == credentialLoadGeneration else { return }
        startDirectPeers(peers)
        for peer in peers where peer.platform == .ipad && peer.transport == nil { startPeer(peer) }
        if let pending {
            do {
                pairingStatus = L("Verifying the last pairing")
                let peer = try PairedPeer(key: pending.key, name: pending.name ?? "iPad", platform: .ipad,
                                          localRole: .initiator, peripheralID: pending.peripheralID)
                startPeer(peer, activation: .waitingForAck(until: pending.expiresAt))
            } catch { self.errorMessage = L("Could not read pending pairing: %@", error.localizedDescription) }
        }
        if let errorMessage { self.errorMessage = errorMessage }
        peerNamesAvailable = true
        recordConnection("credentials-loaded")
    }

    private func startupFailed(_ message: String, generation: Int) {
        guard generation == credentialLoadGeneration else { return }
        startDirectPeers()
        errorMessage = message
        recordConnection("peer-keychain-read-failed")
    }

    private func startDirectPeers(_ saved: [PairedPeer]? = nil) {
        do {
            let peers = try saved ?? PairingStore.peers()
            for peer in peers where peer.platform == .mac || peer.transport == .wifiDirect { startPeer(peer) }
            for peer in try PairingStore.pendingWiFi() { startPeer(peer, activation: .waitingForLink) }
        } catch { errorMessage = L("Could not read pairing: %@", error.localizedDescription) }
    }

    private func refreshDisplays() {
        let displays = sessions.values.map { session in
            var row = session.display(spaceMode)
            row.direct = directOnline.contains(session.id)
            row.directConfigured = directConfigured.contains(session.id)
            row.acceptsRemote = remoteAllowed.contains(session.id)
            row.remoteAccepts = remoteReceivers.contains(session.id)
            return row
        }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if displays != peerDisplays { peerDisplays = displays }
    }

    private func startPeer(_ peer: PairedPeer, activation: PeerSession.Activation = .active) {
        let id = sourceID(for: peer.key)
        guard sessions[id] == nil else { return }
        let session = PeerSession(id: id, peer: peer, activation: activation)
        sessions[id] = session
        if peer.platform == .ipad && !session.pending { configureDirect(peer) }
        // Legacy Mac pairs used the opposite listening role. BLE-paired iPads always dial the Mac.
        let listens = session.legacyPad || peer.localRole == (peer.transport == .wifiDirect ? .initiator : .responder)
        session.lan = WiFiPeer(role: peer.localRole, listens: listens, key: peer.key,
            localUpdate: { [unowned self, unowned session] in self.makeLocalState(for: session) },
            localName: { [unowned self] in self.localMacName },
            receiveName: { [unowned self, unowned session] in self.rename(session, to: $0) },
            receiveUpdate: { [unowned self, unowned session] in (self.receivePeerState($0, from: session), nil) },
            receiveAck: { [unowned self, unowned session] in self.acceptPeerAck($0, session: session) },
            verifiedChanged: { [weak self, weak session] verified in
                guard let self, let session, self.sessions[id] === session else { return }
                if verified && session.activation == .waitingForLink {
                    do {
                        try PairingStore.promoteWiFi(peer.key)
                        session.activation = .active
                        self.startBluetooth(session)
                        if peer.platform == .ipad { self.configureDirect(peer) }
                    } catch { self.errorMessage = L("Could not save verified device: %@", error.localizedDescription) }
                }
                self.refreshSpace()
                if !session.legacyPad {
                    self.recordConnection(verified ? "mac-peer-verified" : "mac-peer-disconnected")
                }
            }, networkScope: networkScope, onIssue: { [weak self, weak session] issue in
                guard let self, let session, let issue else { return }
                if session.legacyPad { self.errorMessage = L("%@ LAN: %@", session.peer.name, issue) }
                else { self.macPairStatus = L("%@ connection: %@", session.peer.name, issue) }
            })
        if activation != .waitingForLink { startBluetooth(session) }
        session.lan?.start()
        refreshDisplays()
    }

    private func startBluetooth(_ session: PeerSession) {
        let peer = session.peer
        guard peer.platform == .ipad || peer.platform == .android else { return }
        session.ble = BLEClient(key: peer.key, targetPeripheralID: peer.peripheralID,
            rediscoverPeripheral: peer.platform == .android,
            otherAuthenticatedPeripherals: { [weak self, weak session] in
                guard let self, let session, !session.legacyPad else { return [] }
                return Set(self.sessions.values.compactMap { $0 === session ? nil : $0.ble?.authenticatedPeripheralID })
            }, localRole: peer.localRole,
            localUpdate: { [unowned self, unowned session] in self.makeLocalState(for: session) },
            onStatus: { [weak self, weak session] state in
                guard let self, let session else { return }
                session.bluetooth = state
                self.refreshSpace()
            }, onPeerAck: { [weak self, weak session] ack in
                if let session { self?.acceptPeerAck(ack, session: session) }
            }, onPeerState: { [weak self, weak session] update in
                guard let self, let session else { return "stalePairing" }
                return self.receivePeerState(update, from: session)
            }, onAuthenticated: { [weak self, weak session] peripheralID in
                guard let session, session.peer.peripheralID != peripheralID,
                      !session.legacyPad || session.peer.peripheralID == nil else { return }
                do {
                    try PairingStore.updatePadPeripheralID(peer.key, peripheralID: peripheralID)
                    session.peer.peripheralID = peripheralID
                } catch { self?.errorMessage = session.legacyPad ? L("Could not save device ID: %@", error.localizedDescription) : L("Could not save Bluetooth device ID: %@", error.localizedDescription) }
            }, onPeerName: { [weak self, weak session] name in
                if let session, session.legacyPad { self?.rename(session, to: name) }
            })
    }

    private func rename(_ session: PeerSession, to name: String) {
        guard session.peer.name != name else { return }
        do {
            if !session.legacyPad || !session.pending { try PairingStore.updateName(session.peer.key, name: name) }
            session.peer.name = name
            if session.legacyPad { lastAction = L("Updated device name for %@", name) }
            refreshDisplays()
        } catch { errorMessage = L("Could not save device name: %@", error.localizedDescription) }
    }

    func audioPeer(_ id: String) throws -> PairedPeer {
        guard let peer = try PairingStore.peers().first(where: { sourceID(for: $0.key) == id }) else {
            throw audioFailure(L("Device has been unpaired"))
        }
        return peer
    }

    func removePeer(_ id: String) {
        guard let session = sessions[id], !session.pending else { return }
        do { try PairingStore.removePeer(session.peer.key) }
        catch { errorMessage = L("Could not unpair: %@", error.localizedDescription); return }
        detach(session)
        lastAction = L("Unpaired")
    }

    private func detach(_ session: PeerSession) {
        sessions.removeValue(forKey: session.id)
        session.stop()
        controlLinks.removeValue(forKey: session.id)?.stop()
        remoteAllowed.remove(session.id)
        directConfigured.remove(session.id)
        clearRemoteDemand(session.id)
        releaseDemand(session.id)
        refreshDisplays()
    }

    private func releaseDemand(_ id: String) {
        let change = peerLedger.stopResponding(to: id, at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        if change.ended { updateOutputQuiet() }
    }

    private func acceptPeerAck(_ ack: PeerStateAck, session: PeerSession) {
        guard session.legacyPad else { return }
        if case .waitingForAck = session.activation {
            let peer = session.peer
            do {
                try PairingStore.promotePending(peer.key, name: peer.name, peripheralID: peer.peripheralID)
                session.activation = .active
                configureDirect(peer)
                preferences.set(session.id, forKey: "pairedPadIdentity")
                preferences.set(peer.name, forKey: "pairedPadName")
                pairingStatus = L("Paired. %@ accepted the new key.", peer.name)
                showPairing = false
            } catch {
                errorMessage = L("iPad accepted the pairing but this Mac could not save it: %@", error.localizedDescription)
                pairingStatus = errorMessage
            }
        }
        guard ack.revision >= session.lastAck else { return }
        session.lastAck = ack.revision
        lastAckSequence = max(lastAckSequence ?? 0, ack.revision)
        if session.pendingTargetMilli == ack.targetMilli { session.pendingTargetMilli = nil }
        if !session.editing, let milli = ack.targetMilli { session.target = Double(milli) / 1000 }
        refreshDisplays()
        lastAction = PeerResult.message(ack.result, device: session.peer.name)
    }

    private func persistPeerLedger() {
        preferences.set(try? JSONEncoder().encode(peerLedger), forKey: "peerDemandLedgerV3")
    }

    private func sourceID(for key: Data) -> String { Authentication.sign("paired-peer-id", key: key) }

    private func stagePeer(_ peer: PairedPeer) throws {
        try PairingStore.stageWiFi(peer)
        startPeer(peer, activation: .waitingForLink)
    }

    private func expirePendingMacPeers() {
        guard Date().timeIntervalSince(lastPendingMacCheck) >= 5 else { return }
        let waiting = sessions.values.filter { $0.activation == .waitingForLink }
        guard !waiting.isEmpty else { return }
        lastPendingMacCheck = Date()
        do {
            let current = Set(try PairingStore.pendingWiFi().map(\.key))
            let expired = waiting.filter { !current.contains($0.peer.key) }
            guard !expired.isEmpty else { return }
            let saved = Set(try PairingStore.peers().map(\.key))
            for session in expired {
                if saved.contains(session.peer.key) {
                    session.activation = .active
                    startBluetooth(session)
                } else { detach(session) }
            }
            refreshSpace()
        } catch { errorMessage = L("Could not check pending pairing: %@", error.localizedDescription) }
    }

    private func publishInputDemandIfChanged() {
        let current = [enabled, needsQuiet, inputKnown]
        guard current != observedInputDemand else { return }
        observedInputDemand = current
        publishLocalDemand()
    }

    private func makeLocalState(for session: PeerSession) -> PeerQuietUpdate {
        let active = enabled && !quitting && session.allowed
        let activity: LocalActivity = active ? .monitoring(enabled: true, recording: inputKnown ? needsQuiet : nil) : .released
        return localUpdate(origin: session.peer.localRole.rawValue, revision: MacPreferences.nextSequence(),
                           activity: activity, now: Int64(Date().timeIntervalSince1970),
                           targetMilli: session.pendingTargetMilli, key: session.peer.key)
    }

    private func publishLocalDemand() {
        for session in sessions.values { session.publish() }
    }

    private func refreshSpace(reset: Bool = false) {
        let now = Int64(Date().timeIntervalSince1970)
        for session in sessions.values {
            let previous = session.allowed
            if reset { session.gate.reset() }
            if enabled && session.activation != .waitingForLink {
                _ = session.gate.allows(spaceMode, ble: session.bluetooth.isReady, wifi: session.lan?.inScope == true, at: now)
            }
            if previous && !session.allowed && enabled { releaseDemand(session.id) }
            if reset || session.allowed != previous { session.publish() }
        }
        refreshDisplays()
    }

    private func receivePeerState(_ update: PeerQuietUpdate, from session: PeerSession, direct: Bool = false) -> String {
        guard enabled && !quitting else { return "paused" }
        guard direct ? remoteAllowed.contains(session.id) : session.allowed else { return "outsideSpace" }
        let source = direct ? DirectCoordination.source(session.id) : session.id
        let change = peerLedger.accept(update, from: source, expectedOrigin: session.peer.localRole.remote.rawValue,
                                       key: session.peer.key, at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        if change.started || change.ended {
            let result = updateOutputQuiet()
            lastAction = PeerResult.message(result, device: localMacName)
            return result
        }
        return update.known ? updateOutputQuiet() : "unknown"
    }

    private func expirePeerRequests() {
        let change = peerLedger.expire(at: Int64(Date().timeIntervalSince1970))
        guard change.ended else { return }
        persistPeerLedger()
        updateOutputQuiet()
        lastAction = change.manualAtEnd ? L("Kept your Mac volume setting") : L("Remote request timed out. Restoring Mac volume.")
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        preferences.set(value, forKey: "coordinationEnabled")
        for device in (try? MicrophoneStore.load()) ?? [] {
            AudioForensics.shared.event(device.selector, "coordination-changed", ["enabled": value])
        }
        if !value { stopResponding() }
        refreshSpace(reset: true)
    }

    private func stopResponding() {
        _ = peerLedger.stopResponding(at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        updateOutputQuiet()
    }

    func setNetworkScope(_ scope: NetworkScope) {
        networkScope = scope
        preferences.set(scope.rawValue, forKey: "networkScope")
        for session in sessions.values { session.lan?.setNetworkScope(scope) }
        refreshSpace(reset: true)
    }

    func setSpaceMode(_ mode: SpaceMode) {
        spaceMode = mode
        preferences.set(mode.rawValue, forKey: "spaceMode")
        refreshSpace(reset: true)
    }

    func macTargetEditChanged(_ editing: Bool) {
        if !editing {
            preferences.set(macTarget, forKey: "remoteApplicationGain")
            updateOutputQuiet()
        }
    }

    func setLocalDuckingEnabled(_ value: Bool) {
        localDuckingEnabled = value
        preferences.set(value, forKey: "localDuckingEnabled")
        updateOutputQuiet()
    }

    func localDuckingTargetEditChanged(_ editing: Bool) {
        if !editing {
            preferences.set(localDuckingTarget, forKey: "localApplicationGain")
            updateOutputQuiet()
        }
    }

    private var outputInputKnown: Bool {
        input?.lastObservation.error == nil && (input?.protectedPIDs.allSatisfy { !sourceIdentities(pid: $0).isEmpty } ?? true)
    }

    @discardableResult private func updateOutputQuiet() -> String {
        let now = Int64(Date().timeIntervalSince1970)
        let local: Float? = enabled && !quitting && localDuckingEnabled && localInputActive
            ? Float(localDuckingTarget) : nil
        let remote: Float? = enabled && !quitting && peerLedger.activeCount(at: now) > 0
            ? Float(macTarget) : nil
        let wasIdle = outputRound.target == nil
        let wasManual = outputRound.manual
        let action = outputRound.decide(local: local, remote: remote, manualOverride: peerLedger.manualTakeover)
        if outputRound.manual {
            if remote != nil && !peerLedger.manualTakeover {
                peerLedger.takeOver(at: now)
                persistPeerLedger()
            }
            if !wasManual { lastAction = L("Stopped lowering apps for this session. Keeping your volume setting.") }
        }
        let result = localOutput.update(action, protected: input?.protectedIdentities ?? [], inputKnown: outputInputKnown)
        let nextStatus = localOutput.status
        if outputStatus != nextStatus { outputStatus = nextStatus }
        let nextNotice: String?
        switch result {
        case "preservedManual": nextNotice = L("Kept your volume setting. No more adjustments this session.")
        case "outputUnsupported": nextNotice = L("Some apps cannot be turned down right now.")
        case "unknown": nextNotice = L("Input status unknown. Keeping volume unchanged.")
        default: nextNotice = nil
        }
        if outputNotice != nextNotice { outputNotice = nextNotice }
        let protectedNames = Set(nativePIDs(input?.protectedPIDs ?? []).compactMap { pid -> String? in
            let identities = sourceIdentities(pid: pid)
            return sources.first { identities.contains($0.selector) }?.name ?? NSRunningApplication(processIdentifier: pid)?.localizedName
        }).sorted()
        let nextProtected = protectedNames.isEmpty ? L("No native input apps protected") : L("Protected audio: %@", protectedNames.joined(separator: ", "))
        if protectedOutputStatus != nextProtected { protectedOutputStatus = nextProtected }
        let nextBrowser = browser.summary
        if browserStatus != nextBrowser { browserStatus = nextBrowser }
        if wasIdle && outputRound.target != nil { lastAction = PeerResult.message(result, device: localMacName) }
        return result
    }

    func installBrowserAdapter() {
        do {
            let folder = try BrowserNativeHost.install()
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            lastAction = L("Native host installed. Load the displayed extension folder on the Helium extensions page.")
        } catch { errorMessage = error.localizedDescription }
    }

    func refreshSources() {
        let available = VirtualMicrophone.pluginID != nil
        if virtualMicrophoneAvailable != available { virtualMicrophoneAvailable = available }
        let active = activeInputPIDs()
        if sourceActivityUnknown != (active == nil) { sourceActivityUnknown = active == nil }
        do {
            let next = try availableSources(active: active ?? [])
            if sources != next { sources = next }
        }
        catch { errorMessage = L("Could not list apps: %@", error.localizedDescription) }
        refreshMicrophoneAgentStatus()
    }

    private func refreshPhysicalInputNames() {
        let names = Dictionary(uniqueKeysWithValues: PhysicalInputSource.available().map { ($0.id, $0.name) })
        if physicalInputNames != names { physicalInputNames = names }
    }

    private func performServiceOperation<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            serviceQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func checkMicrophoneService(registerIfNeeded: Bool) {
        guard !microphoneServicePending else { return }
        microphoneServicePending = true
        Task {
            defer { microphoneServicePending = false }
            do {
                microphoneServiceEnabled = try await performServiceOperation {
                    let service = MicrophoneAgentStatus.service
                    if service.status == .enabled { return true }
                    guard registerIfNeeded else { return false }
                    try service.register()
                    return service.status == .enabled
                }
            } catch { errorMessage = L("Could not start the background microphone service: %@", error.localizedDescription) }
        }
    }

    private func refreshMicrophoneAgentStatus() {
        let now = Date()
        guard now.timeIntervalSince(lastAgentStatusRead) >= 1 else { return }
        lastAgentStatusRead = now
        let status = MicrophoneAgentStatus.current()
        if started && status == nil { checkMicrophoneService(registerIfNeeded: false) }
        let driverReady = RemoteSpeaker.supportsVolume
        if speakerDriverReady != driverReady { speakerDriverReady = driverReady }
        let speakerMessage = status?.speaker ?? (microphoneServiceEnabled == false
            ? L("Allow Shenglin to run in the background in System Settings") : L("Background service status unavailable"))
        if speakerMessage != speakerStatus { speakerStatus = speakerMessage }
        let forensics = status?.forensics ?? [:]
        if forensicStatuses != forensics { forensicStatuses = forensics }
        let error: String?
        if !sources.contains(where: { $0.microphone != nil }) { error = nil }
        else if let status { error = status.error }
        else {
            error = microphoneServiceEnabled == false
                ? L("Allow the Shenglin microphone service in System Settings") : L("Background microphone service status unavailable")
        }
        if microphoneAgentError != error { microphoneAgentError = error }
    }

    func toggleExclusion(_ source: SourceCandidate) {
        _ = setExcluded(source.selector, add: !source.isExcluded)
    }

    private func setExcluded(_ selector: String, add: Bool) -> Bool {
        do {
            try ExclusionStore.change(selector, add: add)
            refreshSources()
            input?.poll()
            return true
        } catch {
            errorMessage = L("Could not save exclusions: %@", error.localizedDescription)
            return false
        }
    }

    func toggleMute(_ source: SourceCandidate) {
        _ = setMuted(source.selector, add: !source.isMuted)
    }

    private func toggleMute(_ selector: String) {
        do {
            if setMuted(selector, add: !(try MuteStore.load()).contains(selector)), !sharedShortcutEnabled {
                muteFeedback?.stop()
                muteFeedback?.currentTime = 0
                muteFeedback?.play()
            }
        }
        catch { errorMessage = L("Could not read microphone mute settings: %@", error.localizedDescription) }
    }

    var sharedShortcutStatus: String? {
        if microphoneShortcuts.isEmpty { return L("Shared mode selected. Listening starts after you set a shortcut.") }
        if sharedShortcutActive {
            return L("Shared mode is on. macOS sends all key presses. Shenglin handles configured shortcuts only and does not record other keys.")
        }
        return shortcutMessage.isEmpty ? L("Shared shortcuts are off. Check access again.") : nil
    }

    func setSharedShortcutEnabled(_ value: Bool) {
        guard value != sharedShortcutEnabled else { return }
        cancelShortcutRecording()
        hotKeys = nil
        sharedShortcutActive = false
        sharedShortcutEnabled = value
        preferences.set(value, forKey: "shareMicrophoneHotKeys")
        if value { _ = CGRequestListenEventAccess() }
        activateMicrophoneShortcuts()
    }

    func retrySharedShortcutAuthorization() { activateMicrophoneShortcuts() }

    private func restoreMicrophoneShortcuts() {
        do {
            let devices = Set(try MicrophoneStore.load().map(\.selector))
            var saved = try HotKeyStore.load()
            saved = saved.filter { devices.contains($0.key) }
            try HotKeyStore.save(saved)
            microphoneShortcuts = saved
            activateMicrophoneShortcuts()
        } catch { shortcutMessage = L("Could not restore microphone shortcuts: %@", error.localizedDescription) }
    }

    private func activateMicrophoneShortcuts() {
        hotKeys = nil // Deinitialization unregisters Carbon before a passive tap can start.
        sharedShortcutActive = false
        shortcutMessage = ""
        if microphoneShortcuts.isEmpty { return }
        do {
            let manager = try MicrophoneHotKeys(usePassiveTap: sharedShortcutEnabled) { [weak self] selector in
                Task { @MainActor [weak self] in self?.toggleMute(selector) }
            }
            for (selector, shortcut) in microphoneShortcuts {
                do { try manager.register(shortcut, for: selector) }
                catch { shortcutMessage = L("Could not enable shortcut for %@: %@", selector, error.localizedDescription) }
            }
            hotKeys = manager
            sharedShortcutActive = manager.usesPassiveTap
        } catch { shortcutMessage = L("Shortcut disabled: %@", error.localizedDescription) }
    }

    func recordShortcut(for source: SourceCandidate) {
        cancelShortcutRecording()
        recordingShortcutFor = source.selector
        shortcutMessage = L("Press at least two modifiers (⌃, ⌥, ⌘) and a letter or digit. Press Esc to cancel.")
        NSApp.activate(ignoringOtherApps: true)
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.recordingShortcutFor == source.selector else { return event }
            if event.keyCode == 53 { self.cancelShortcutRecording(); return nil }
            guard !event.isARepeat else { return nil }
            guard let shortcut = MicrophoneHotKey(event: event) else {
                self.shortcutMessage = L("Use at least two modifiers and a letter or digit. Avoid system shortcuts.")
                return nil
            }
            self.setShortcut(shortcut, for: source.selector)
            return nil
        }
    }

    func cancelShortcutRecording() {
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil
        recordingShortcutFor = nil
        shortcutMessage = ""
    }

    private func setShortcut(_ shortcut: MicrophoneHotKey, for selector: String) {
        guard !microphoneShortcuts.contains(where: { $0.key != selector &&
            $0.value.keyCode == shortcut.keyCode && $0.value.modifiers == shortcut.modifiers }) else {
            shortcutMessage = L("Another dedicated microphone already uses this shortcut.")
            return
        }
        do {
            var updated = microphoneShortcuts
            updated[selector] = shortcut
            try HotKeyStore.save(updated)
            microphoneShortcuts = updated
            cancelShortcutRecording()
            activateMicrophoneShortcuts()
        } catch {
            shortcutMessage = L("Could not set shortcut: %@", error.localizedDescription)
        }
    }

    func clearShortcut(for selector: String) {
        var updated = microphoneShortcuts
        updated.removeValue(forKey: selector)
        do {
            try HotKeyStore.save(updated)
            microphoneShortcuts = updated
            if recordingShortcutFor == selector { cancelShortcutRecording() }
            activateMicrophoneShortcuts()
        } catch { shortcutMessage = L("Could not clear shortcut: %@", error.localizedDescription) }
    }

    private func setMuted(_ selector: String, add: Bool) -> Bool {
        do {
            guard try MicrophoneStore.load().contains(where: { $0.selector == selector }) else {
                throw NSError(domain: "Shenglin", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: L("Add a dedicated microphone for this app first")])
            }
            try MuteStore.change(selector, add: add)
            AudioForensics.shared.event(selector, "mute-changed", ["muted": add])
            refreshSources()
            input?.poll()
            return true
        } catch {
            errorMessage = L("Could not save microphone mute settings: %@", error.localizedDescription)
            return false
        }
    }

    func removeMicrophone(_ source: SourceCandidate) {
        _ = setMicrophone(source.selector, name: source.name, add: false)
    }

    func microphoneSourceDescription(_ device: DedicatedMicrophone) -> String {
        if let remote = device.remoteSource {
            let name = sessions.values.first {
                !$0.pending && MicrophoneProtocol.peerID($0.peer) == remote.peerID
            }?.peer.name ?? (peerNamesAvailable ? L("Unpaired device") : L("Device name unavailable"))
            return L("Remote: %@ · 48000 Hz / mono", name)
        }
        let name = device.sourceUID.flatMap { physicalInputNames[$0] }
            ?? (device.sourceUID == nil ? L("System default input (legacy)") : L("Source disconnected"))
        return L("Source: %@ · %@ Hz / channels: %@", name, device.outputSampleRate, device.outputChannels)
    }

    @discardableResult func setMicrophoneGain(_ selector: String, gain: Float) -> Bool {
        do {
            var devices = try MicrophoneStore.load()
            guard let index = devices.firstIndex(where: { $0.selector == selector && $0.remoteSource != nil }) else {
                throw MicrophoneProtocol.failure(L("Remote microphone not found"))
            }
            devices[index].gain = gain == 1 ? nil : gain
            try MicrophoneStore.save(devices)
            input?.poll()
            refreshSources()
            return true
        } catch {
            errorMessage = L("Could not save input gain: %@", error.localizedDescription)
            return false
        }
    }

    func changeMicrophoneSource(_ source: SourceCandidate) {
        guard !sourceActivityUnknown && !source.microphoneInUse else {
            errorMessage = sourceActivityUnknown ? L("Cannot switch sources while microphone use is unknown.")
                : L("Stop recording with %@ before switching sources.", source.microphoneName ?? source.name)
            return
        }
        guard let selected = choosePhysicalSource() else { return }
        _ = setMicrophone(source.selector, name: source.name, add: true, selectedSource: selected)
    }

    func forensicDescription(for selector: String) -> String {
        guard let status = forensicStatuses[selector] else { return L("Audio history status unavailable") }
        let minutes = status.coverageSeconds / 60
        let seconds = status.coverageSeconds % 60
        return L("History: %@ min %@ s · Dropped blocks: %@ at source, %@ at driver · Write errors: %@", minutes, seconds, status.droppedSourceBlocks, status.droppedDriverBlocks, status.writeErrors)
    }

    func forensicWarning(for selector: String) -> String? {
        forensicStatuses[selector]?.warning
    }
    var forensicLocation: String { AudioForensics.shared.location.path }
    var forensicLimitGB: Int { AudioForensics.shared.limitGB }

    func markForensics(_ source: SourceCandidate) {
        AudioForensics.shared.mark(source.selector)
        diagnosticMessage = L("Marked an event for %@. Recording continues automatically.", source.name)
    }

    func chooseForensicLocation() {
        guard !sourceActivityUnknown && !sources.contains(where: { $0.microphoneInUse }) else {
            diagnosticMessage = sourceActivityUnknown ? L("Cannot change the diagnostics folder while microphone use is unknown.")
                : L("Stop recording with dedicated microphones before changing the diagnostics folder.")
            return
        }
        let panel = NSOpenPanel()
        panel.message = L("Choose a folder for raw audio. You can use an external SSD.")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AudioForensics.shared.setLocation(url)
        diagnosticMessage = L("New recordings will go to %@. Existing files will stay in the previous folder.", url.path)
    }

    func setForensicLimitGB(_ value: Int) {
        AudioForensics.shared.setLimitGB(value)
        diagnosticMessage = L("Storage limit set to %@ GB.", value)
    }

    func exportForensics() {
        guard !sourceActivityUnknown && !sources.contains(where: { $0.microphoneInUse }) else {
            diagnosticMessage = sourceActivityUnknown ? L("Cannot export diagnostics while microphone use is unknown.")
                : L("Stop recording with dedicated microphones before exporting diagnostics. Audio history is saved automatically.")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Shenglin-Diagnostics.zip"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        diagnosticMessage = L("Exporting diagnostics…")
        AudioForensics.shared.export(to: url) { [weak self] error in
            Task { @MainActor [weak self] in
                self?.diagnosticMessage = error.map { L("Export failed: %@", $0.localizedDescription) } ?? L("Diagnostics saved to %@", url.path)
            }
        }
    }

    private func choosePhysicalSource() -> PhysicalInputSource? {
        let sources = PhysicalInputSource.available()
        guard !sources.isEmpty else {
            errorMessage = L("No mono or stereo hardware microphones available.")
            return nil
        }
        let alert = NSAlert()
        alert.messageText = L("Select a Physical Microphone")
        alert.informativeText = L("The virtual device uses the selected input’s sample rate and channel count. Switching to a different format recreates the virtual device.")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        for source in sources {
            picker.addItem(withTitle: L("%@ · %@ Hz / channels: %@%@", source.name, source.sampleRate, source.channels, source.isDefault ? L(" · Current default") : ""))
        }
        picker.selectItem(at: sources.firstIndex(where: \.isDefault) ?? 0)
        alert.accessoryView = picker
        alert.addButton(withTitle: L("Select"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? sources[picker.indexOfSelectedItem] : nil
    }

    private func setMicrophone(_ selector: String, name: String, add: Bool,
                               selectedSource: PhysicalInputSource? = nil) -> Bool {
        do {
            guard selector.hasPrefix("bundle:"), VirtualMicrophone.pluginID != nil else {
                throw NSError(domain: "Shenglin", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: L("A newer driver and a valid app bundle ID are required")])
            }
            var devices = try MicrophoneStore.load()
            if add {
                let previous = devices.firstIndex { $0.selector == selector }
                if let source = selectedSource ?? (previous == nil ? PhysicalInputSource.available().first(where: \.isDefault) : nil) {
                    let device = DedicatedMicrophone(bundle: String(selector.dropFirst(7)), name: name,
                        sourceUID: source.id, sampleRate: source.sampleRate, channels: source.channels)
                    if let previous {
                        if let id = VirtualMicrophone.deviceID(uid: devices[previous].uid), activeInputPIDs(on: id)?.isEmpty != true {
                            throw NSError(domain: "Shenglin", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: L("Stop using this dedicated microphone before changing sources")])
                        }
                        devices[previous] = device
                    } else { devices.append(device) }
                } else if previous == nil {
                    throw NSError(domain: "Shenglin", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: L("Connect and select a physical microphone first")])
                }
            } else {
                if let existing = devices.first(where: { $0.selector == selector }),
                   let id = VirtualMicrophone.deviceID(uid: existing.uid) {
                    guard let clients = activeInputPIDs(on: id), clients.isEmpty else {
                        throw NSError(domain: "Shenglin", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: L("Stop using this dedicated microphone before removing it")])
                    }
                }
                devices.removeAll { $0.selector == selector }
                try MuteStore.change(selector, add: false)
            }
            try MicrophoneStore.save(devices)
            if !add { clearShortcut(for: selector) }
            input?.poll()
            refreshSources()
            if errorMessage == microphoneUpdateError { errorMessage = "" }
            microphoneUpdateError = nil
            return true
        } catch {
            errorMessage = L("Could not update dedicated microphone: %@", error.localizedDescription)
            microphoneUpdateError = errorMessage
            return false
        }
    }

    func installDriver() {
        guard !driverInstalling else { return }
        do {
            let devices = try MicrophoneStore.load()
            for device in devices {
                if let id = VirtualMicrophone.deviceID(uid: device.uid) {
                    guard let users = activeInputPIDs(on: id), users.isEmpty else {
                        driverInstallStatus = L("Stop using dedicated microphones before installing the driver.")
                        return
                    }
                }
            }
        } catch {
            driverInstallStatus = L("Could not check dedicated microphone status: %@", error.localizedDescription)
            return
        }
        guard let helper = Bundle.main.url(forResource: "install-mac-driver", withExtension: "sh"),
              Bundle.main.url(forResource: "ShenglinDriver", withExtension: "driver") != nil else {
            driverInstallStatus = L("Signed driver missing. Rebuild Shenglin.")
            return
        }
        let path = helper.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script (\"/bin/sh \" & quoted form of \"\(path)\") with administrator privileges"
        driverInstalling = true
        driverInstallStatus = L("Waiting for macOS administrator authentication…")
        NSApp.activate(ignoringOtherApps: true)
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> String? in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]
                let errors = Pipe()
                process.standardError = errors
                do { try process.run() }
                catch { return error.localizedDescription }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    return String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                }
                return nil
            }.value
            guard let self else { return }
            self.driverInstalling = false
            self.driverInstallStatus = result == nil ? L("Driver installed. Audio services are restarting.") : L("Driver installation incomplete: %@", result!)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.refreshSources()
        }
    }

    func addApp(_ url: URL, microphone: Bool) {
        guard let bundle = Bundle(url: url)?.bundleIdentifier else {
            errorMessage = L("The selected app has no usable bundle ID")
            return
        }
        if microphone {
            guard let source = choosePhysicalSource() else { return }
            _ = setMicrophone("bundle:\(bundle)", name: url.deletingPathExtension().lastPathComponent,
                add: true, selectedSource: source)
        }
        else { _ = setExcluded("bundle:\(bundle)", add: true) }
    }

    func beginPairing() {
        if pendingPad != nil {
            do { try PairingStore.clearPending() }
            catch { errorMessage = L("Could not clear the previous pending pairing: %@", error.localizedDescription); return }
            restorePreviousPairing()
        }
        pairingGeneration += 1
        let generation = pairingGeneration
        pairClient?.stop()
        showPairing = true
        nearbyPads = []
        pairingCodeInput = ""
        pairingAwaitingCode = false
        pairingPadName = ""
        pairingActive = true
        pairingStatus = L("Searching for nearby iPads")
        errorMessage = ""
        pairClient = PairClient(onDevices: { [weak self] devices in
            guard let self, self.pairingGeneration == generation else { return }
            let pairedIDs = Set(self.sessions.values.compactMap(\.peer.peripheralID))
            self.nearbyPads = devices.filter { !pairedIDs.contains($0.id) }
        }, onStatus: { [weak self] status in
            guard let self, self.pairingGeneration == generation else { return }
            self.pairingStatus = status
        }, onNeedCode: { [weak self] name in
            guard let self, self.pairingGeneration == generation else { return }
            self.pairingPadName = name
            self.pairingAwaitingCode = true
        }, onComplete: { [weak self] key, name, peripheralID in
            guard let self, self.pairingGeneration == generation else { return }
            self.pairingPadName = name
            self.pairingGeneration += 1
            self.pairClient = nil
            self.pairingActive = false
            self.pairingCodeInput = ""
            self.pairingAwaitingCode = false
            do {
                let deadline = try PairingStore.stage(key, name: name, peripheralID: peripheralID).expiresAt
                self.pairingStatus = L("Code verified. Checking the new key.")
                let peer = try PairedPeer(key: key, name: name, platform: .ipad,
                                          localRole: .initiator, peripheralID: peripheralID)
                self.startPeer(peer, activation: .waitingForAck(until: deadline))
            } catch {
                self.restorePreviousPairing()
                self.errorMessage = L("Could not save new pairing: %@", error.localizedDescription)
            }
        }, onFailure: { [weak self] message in
            guard let self, self.pairingGeneration == generation else { return }
            self.pairingGeneration += 1
            self.pairClient = nil
            self.pairingActive = false
            self.pairingStatus = message
            self.pairingCodeInput = ""
            self.pairingAwaitingCode = false
            self.restorePreviousPairing()
            self.errorMessage = message
        })
    }

    func beginDeviceDiscovery() {
        beginPairing()
        browseMacPairing()
    }

    func endDevicePairingPresentation() {
        // 关闭弹窗撤销临时验证码会话；已验证的密钥仍等待链路确认，与另一端的关闭行为一致。
        pairingGeneration += 1
        pairClient?.reject()
        pairClient = nil
        pairingActive = false
        pairingCodeInput = ""
        pairingAwaitingCode = false
        showPairing = false
        cancelMacPairing()
    }

    func offerDevicePairingCode() {
        cancelPairing()
        offerMacPairing()
    }

    func choosePad(_ id: UUID) {
        cancelMacPairing()
        pairClient?.choose(id)
    }
    @discardableResult func submitPairingCode(_ code: String) -> Bool {
        guard pairingAwaitingCode, let pairClient else {
            pairingStatus = L("Select an iPad in pairing mode first")
            return false
        }
        do {
            try pairClient.enterCode(code.trimmingCharacters(in: .whitespacesAndNewlines))
            pairingCodeInput = ""
            pairingAwaitingCode = false
            return true
        } catch {
            pairingStatus = error.localizedDescription
            return false
        }
    }

    func cancelPairing() {
        pairingGeneration += 1
        pairClient?.reject()
        pairClient = nil
        pairingActive = false
        pairingCodeInput = ""
        pairingAwaitingCode = false
        if pendingPad != nil {
            do { try PairingStore.clearPending() }
            catch { errorMessage = L("Could not cancel pending pairing: %@", error.localizedDescription) }
        }
        restorePreviousPairing()
        showPairing = false
    }

    private func wiFiPairStatus(_ status: WiFiPairStatus) {
        macPairStatus = status.text
        if status == .disconnected { macPairAwaitingCode = false }
        if status == .expired { cancelMacPairing() }
    }

    private func startMacPairing() -> WiFiPairing {
        cancelMacPairing()
        let session = WiFiPairing(localName: localMacName, platform: .mac,
            onStatus: { [weak self] in self?.wiFiPairStatus($0) }, onComplete: { [weak self] peer in
                try self?.stagePeer(peer)
                self?.macPairCode = nil
                self?.macPairBrowsing = false
                self?.macPairAwaitingCode = false
            })
        macPairing = session
        return session
    }

    func offerMacPairing() {
        errorMessage = ""
        do {
            macPairCode = try startMacPairing().offer()
            macPairStatus = L("Enter this code on the other device within two minutes")
        } catch {
            cancelMacPairing()
            macPairStatus = L("Could not start device pairing: %@", error.localizedDescription)
        }
    }

    func browseMacPairing() {
        let session = startMacPairing()
        macPairBrowsing = true
        session.browse(onDevices: { [weak self] in self?.nearbyMacs = $0 }, onReadyForCode: { [weak self] in
            self?.macPairAwaitingCode = true
            self?.macPairStatus = L("Enter the code shown on the other device")
        })
    }

    func chooseMac(_ id: String) {
        cancelPairing()
        macPairing?.choose(id)
    }

    func submitMacPairCode() {
        guard let macPairing, macPairAwaitingCode else { return }
        do {
            try macPairing.enterCode(macPairCodeInput.trimmingCharacters(in: .whitespacesAndNewlines))
            macPairCodeInput = ""
            macPairAwaitingCode = false
        } catch { macPairStatus = error.localizedDescription }
    }

    func cancelMacPairing() {
        macPairing?.stop()
        macPairing = nil
        macPairCode = nil
        macPairCodeInput = ""
        macPairAwaitingCode = false
        macPairBrowsing = false
        nearbyMacs = []
    }

    private func restorePreviousPairing() {
        if let pendingPad { detach(pendingPad) }
    }

    private func expirePendingPairing() {
        guard let pendingPad, case .waitingForAck(let deadline) = pendingPad.activation, Date() >= deadline else { return }
        do { try PairingStore.clearPending() }
        catch { errorMessage = L("Could not clear expired pairing: %@", error.localizedDescription); return }
        detach(pendingPad)
        errorMessage = L("Could not connect to the iPad. The previous pairing was kept. Pair again.")
    }

    private func controlStatus() -> ControlStatus {
        let peerStatuses = peerDisplays.map { peer in
            ControlStatus.Peer(id: peer.id, name: peer.name, platform: peer.platform,
                               bluetoothVerified: peer.bluetooth, wifiVerified: peer.lan,
                               directVerified: peer.direct, spaceAllowed: peer.spaceAllowed, target: padTarget(peer.id))
        }
        return ControlStatus(connection: connection, paired: paired, enabled: enabled, inputCount: inputCount,
                      captureDiagnostics: MicrophoneAgentStatus.current()?.diagnostics,
                      peers: peerStatuses,
                      driverInstalling: driverInstalling, driverInstallStatus: driverInstallStatus,
                      inputError: inputError,
                      lastAction: lastAction, lastAckSequence: lastAckSequence,
                      loginEnabled: loginEnabled, pairingActive: pairingActive,
                      pairingStatus: pairingStatus, pairingAwaitingCode: pairingAwaitingCode,
                      pairingPadName: pairingPadName,
                      pairingPendingActivation: pairingPendingActivation,
                      nearbyPads: nearbyPads.map { .init(id: $0.id, name: $0.name) },
                      sources: sources.map { .init(selector: $0.selector, name: $0.name,
                                                   excluded: $0.isExcluded, muted: $0.isMuted,
                                                   active: $0.isActive, microphone: $0.microphoneName,
                                                   microphoneInUse: $0.microphoneInUse) },
                      error: errorMessage)
    }

    private func handleControl(_ request: ControlRequest) async -> ControlResponse {
        if request.command.hasPrefix("microphone.remote.") {
            do {
                switch request.command {
                case "microphone.remote.peers":
                    let peers = try PairingStore.peers().map { ControlMicrophonePeer(id: MicrophoneProtocol.peerID($0), name: $0.name, platform: $0.platform) }
                    return ControlResponse(ok: true, message: nil, status: nil, microphonePeers: peers)
                case "microphone.remote.mounts":
                    return ControlResponse(ok: true, message: nil, status: nil, mounts: try MicrophoneStore.load().filter { $0.remoteSource != nil })
                case "microphone.remote.gain":
                    guard let selector = request.value, let gain = request.gain else {
                        throw MicrophoneProtocol.failure(L("Missing mount ID or input gain"))
                    }
                    guard setMicrophoneGain(selector, gain: gain) else {
                        throw MicrophoneProtocol.failure(errorMessage)
                    }
                    return ControlResponse(ok: true, message: L("Input gain saved"), status: nil)
                case "microphone.remote.sources", "microphone.remote.mount":
                    guard let id = request.value else { throw MicrophoneProtocol.failure(L("Missing peer ID")) }
                    let peer = try RemoteMicrophoneMount.peer(id)
                    let sources = try await Task.detached { try MicrophoneProtocol.sources(peer: peer) }.value
                    if request.command == "microphone.remote.sources" {
                        return ControlResponse(ok: true, message: nil, status: nil, microphones: sources)
                    }
                    guard let source = sources.first(where: { $0.id == request.sourceID }) else { throw MicrophoneProtocol.failure(L("The other device has not granted access to this input")) }
                    let device = try RemoteMicrophoneMount.add(peerID: id, microphone: source)
                    refreshSources()
                    return ControlResponse(ok: true, message: nil, status: nil, mounts: [device])
                case "microphone.remote.unmount":
                    guard let selector = request.value else { throw MicrophoneProtocol.failure(L("Missing mount ID")) }
                    try RemoteMicrophoneMount.remove(selector)
                    clearShortcut(for: selector); input?.poll(); refreshSources()
                    return ControlResponse(ok: true, message: L("Remote microphone removed"), status: nil)
                default: throw MicrophoneProtocol.failure(L("Unknown microphone operation"))
                }
            } catch { return ControlResponse(ok: false, message: error.localizedDescription, status: nil) }
        }
        if request.command == "browser.state" {
            do {
                guard let snapshot = request.browser else { throw NSError(domain: "ShenglinBrowser", code: 1) }
                try browser.accept(snapshot)
                publishInputDemandIfChanged()
                updateOutputQuiet()
                return ControlResponse(ok: true, message: nil, status: nil,
                    browser: BrowserReply(gain: outputRound.browserGain, leaseSeconds: 5, message: browserStatus))
            } catch { return ControlResponse(ok: false, message: error.localizedDescription, status: nil) }
        }
        var problem: String?
        switch request.command {
        case "status": refreshSources()
        case "driver.install": installDriver()
        case "microphone.agent.stop":
            do { try await performServiceOperation { try MicrophoneAgentStatus.service.unregister() } }
            catch { problem = L("Could not stop the background microphone service: %@", error.localizedDescription) }
        case "pair.start":
            beginPairing()
            if !pairingActive { problem = errorMessage }
        case "pair.cancel": cancelPairing()
        case "pair.choose":
            if let value = request.value, let id = UUID(uuidString: value),
               nearbyPads.contains(where: { $0.id == id }), pairingActive { choosePad(id) }
            else { problem = L("Device not in scan results or pairing not started") }
        case "pair.code":
            if let value = request.value, !submitPairingCode(value) { problem = pairingStatus }
            else if request.value == nil { problem = L("Enter the 6-digit code") }
        case "enabled.on": setEnabled(true)
        case "enabled.off": setEnabled(false)
        case "exclude.add", "exclude.remove", "mute.add", "mute.remove":
            if let selector = request.value.flatMap(ExclusionStore.normalized) {
                let change = request.command.hasPrefix("exclude.") ? setExcluded : setMuted
                if !change(selector, request.command.hasSuffix(".add")) { problem = errorMessage }
            } else { problem = L("Invalid app ID") }
        case "microphone.add", "microphone.remove":
            if let value = request.value, let selector = ExclusionStore.normalized(value), selector.hasPrefix("bundle:") {
                let name = sources.first(where: { $0.selector == selector })?.name ?? String(selector.dropFirst(7))
                if !setMicrophone(selector, name: name, add: request.command == "microphone.add") { problem = errorMessage }
            } else { problem = L("Enter the app bundle ID") }
        case "target.set":
            if let value = request.value, let split = value.lastIndex(of: ":"),
               let number = Double(value[value.index(after: split)...]), (0...0.5).contains(number),
               let session = sessions[String(value[..<split])], session.legacyPad {
                setPadTarget(session.id, value: number)
                padTargetEditChanged(session.id, false)
            } else { problem = L("Specify a paired device ID and a target volume from 0 to 0.5") }
        default: problem = L("Unknown command")
        }
        return ControlResponse(ok: problem == nil, message: problem, status: controlStatus())
    }

    func padTarget(_ id: String) -> Double? { sessions[id]?.target }

    func setPadTarget(_ id: String, value: Double) {
        guard let session = sessions[id], session.legacyPad else { return }
        session.target = value
        refreshDisplays()
    }

    func padTargetEditChanged(_ id: String, _ editing: Bool) {
        guard let session = sessions[id], session.legacyPad else { return }
        session.editing = editing
        if !editing, let target = session.target {
            session.pendingTargetMilli = Int64((target * 1000).rounded())
            session.publish()
        }
    }

    func updateLoginItem(_ enabled: Bool? = nil) {
        guard !loginItemBusy else { return }
        loginItemBusy = true
        Task {
            defer { loginItemBusy = false }
            do {
                loginEnabled = try await performServiceOperation {
                    let service = SMAppService.mainApp
                    if let enabled {
                        if enabled { try service.register() }
                        else { try service.unregister() }
                    }
                    return service.status == .enabled
                }
                if enabled == true && !loginEnabled {
                    errorMessage = L("Approve Open at Login in System Settings → Login Items.")
                }
            } catch { errorMessage = L("Could not change login settings: %@", error.localizedDescription) }
        }
    }

    func quit() {
        quitting = true
        for link in controlLinks.values { link.stop() }
        cancelMacPairing()
        pairingGeneration += 1
        pairClient?.stop()
        publishLocalDemand()
        stopResponding()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.sessions.values.forEach { $0.stop() }
            NSApp.terminate(nil)
        }
    }
}

extension AppModel {
    func hasDirectConnection(to id: String, at address: DirectAudioAddress) -> Bool {
        controlLinks[id]?.isConnected(to: address) == true
    }

    func setDirectAddress(_ address: DirectAudioAddress?, for id: String) throws {
        var peer = try audioPeer(id)
        try PairingStore.setAudioAddress(address, for: peer.key)
        peer.audioAddress = address
        if peer.platform == .ipad { configureDirect(peer) }
        refreshDisplays()
    }

    func setRemoteDucking(_ allowed: Bool, for id: String) {
        do {
            let peer = try audioPeer(id)
            try PairingStore.setRemoteDucking(allowed, for: peer.key)
            if allowed { remoteAllowed.insert(id) }
            else {
                remoteAllowed.remove(id)
                clearRemoteDemand(id)
            }
            refreshDisplays()
        } catch { errorMessage = L("Could not save remote coordination. %@", error.localizedDescription) }
    }

    private func clearRemoteDemand(_ id: String) {
        let source = DirectCoordination.source(id)
        guard peerLedger.records[source]?.validUntil != nil else { return }
        let change = peerLedger.stopResponding(to: source, at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        if change.ended { updateOutputQuiet() }
    }

    private func configureDirect(_ peer: PairedPeer) {
        let id = sourceID(for: peer.key)
        controlLinks.removeValue(forKey: id)?.stop()
        if peer.remoteDucking == true { remoteAllowed.insert(id) }
        else { remoteAllowed.remove(id) }
        if peer.audioAddress != nil || peer.discoveredRoute != nil { directConfigured.insert(id) }
        else { directConfigured.remove(id) }
        let hosts = preferences.stringArray(forKey: "iPadDiscoveryHosts") ?? []
        let link = DirectCoordination(peer: peer, hosts: hosts, routeChanged: { [unowned self] route in
            do {
                try PairingStore.rememberRoute(route, for: peer.key)
                self.directConfigured.insert(id)
            } catch { self.errorMessage = error.localizedDescription }
        }, outgoing: { [unowned self] requested in
            let active = self.enabled && !self.quitting
            return CoordinationFrame(acceptsRequests: active && self.remoteAllowed.contains(id),
                                     requestedByPeer: requested && active) {
                let quiet = self.needsQuiet
                let known = self.inputKnown
                guard quiet || !known else { return nil }
                return PeerQuietUpdate(origin: peer.localRole.rawValue, revision: MacPreferences.nextSequence(),
                                quiet: quiet, known: known,
                                validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds, key: peer.key)
            }
        }, incoming: { [unowned self] update in
            guard let update else { self.clearRemoteDemand(id); return }
            guard let session = self.sessions[id] else { return }
            _ = self.receivePeerState(update, from: session, direct: true)
        }, state: { [unowned self] online, accepts in
            if online { self.directOnline.insert(id) }
            else { self.directOnline.remove(id); self.clearRemoteDemand(id) }
            if accepts { self.remoteReceivers.insert(id) }
            else { self.remoteReceivers.remove(id) }
            self.refreshDisplays()
        })
        controlLinks[id] = link
        link.start()
    }
}

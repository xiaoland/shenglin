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

    var legacyPad: Bool {
        if case .pad = kind { return true }
        return false
    }
    var paired: Bool { !pending || legacyPad }
    var connected: Bool { bluetooth || lan || direct }
    private var transport: String {
        if bluetooth && lan && !legacyPad { return L("Bluetooth and LAN verified") }
        if bluetooth { return L("Bluetooth verified") }
        if lan { return L("LAN verified") }
        if case .pad(let fallback, _) = kind { return fallback }
        return L("Disconnected")
    }
    var status: String {
        if case .direct(let requiresBLE) = kind {
            if pending { return L("%@: verifying new pairing", name) }
            if requiresBLE { return L("%@: waiting for Bluetooth proximity verification", name) }
        }
        return "\(name) · \(transport) · \(spaceAllowed ? (connected ? L("Coordination allowed") : L("Reconnection grace period")) : L("Waiting for proximity requirements"))"
    }
    var control: DirectStatus = .unconfigured
    var microphonePort: UInt16?
    var acceptsRemote = false
    var direct: Bool { control.connected }

    var route: String {
        if pending { return L("Verifying pairing") }
        if bluetooth { return L("Bluetooth") }
        if lan { return L("LAN") }
        if direct { return L("Direct") }
        if control == .offline { return platform == .ipad ? L("Open Shenglin on iPad") : L("Retrying direct connection") }
        return platform == .ipad ? L("Looking for paired devices") : L("Disconnected")
    }

    func activity(enabled: Bool) -> String {
        if pending { return L("Awaiting confirmation") }
        if !enabled { return L("Paused") }
        if !connected { return spaceAllowed ? L("Reconnecting") : L("Paired") }
        if direct && !spaceAllowed { return control.activity(receiving: acceptsRemote) }
        return spaceAllowed ? L("Ready") : L("Outside proximity rules")
    }
}

@MainActor private final class PeerSession: DeviceSession {
    var ble: BLEClient?
    var bluetooth = BLEConnectionState.message(L("Connecting"))
    var target: Double?
    var editing = false
    var pendingTargetMilli: Int64?
    var lastAck: UInt64 = 0

    var legacyPad: Bool { peer.platform == .ipad && peer.transport == nil }

    func display(_ mode: SpaceMode) -> PeerDisplay {
        let kind: PeerDisplay.Kind = legacyPad
            ? .pad(fallback: bluetooth.text, target: target)
            : .direct(requiresBLE: mode.requiresBluetooth && !bluetooth.isReady && !allowed)
        return PeerDisplay(id: id, name: peer.name, platform: peer.platform, kind: kind,
                           bluetooth: bluetooth.isReady, lan: lan?.verified == true,
                           spaceAllowed: allowed, pending: pending, control: control?.status ?? .unconfigured,
                           microphonePort: peer.directAudioPort, acceptsRemote: peer.remoteDucking == true)
    }

    func publish() {
        ble?.sendCurrentState()
        lan?.sendCurrentState()
    }

    override func stop() {
        ble?.stop()
        super.stop()
    }
}

@MainActor final class AppModel: ObservableObject {
    let iPadInstallation = IPadInstallationModel()
    @Published private(set) var speakerStatus = ""
    @Published private(set) var speakerDriverReady = false
    @Published private(set) var lastAction = L("No volume changes yet")
    @Published private(set) var lastAckSequence: UInt64?
    @Published private(set) var sources = [SourceCandidate]()
    @Published private(set) var virtualMicrophoneAvailable = false
    @Published private(set) var physicalInputNames = [String: String]()
    @Published private var peerNamesAvailable = false
    @Published private var microphoneAgentError: String?
    @Published private var forensicStatuses = [String: ForensicStatus]()
    @Published private(set) var microphoneShortcuts = [String: MicrophoneHotKey]()
    @Published private(set) var sharedShortcutEnabled: Bool
    @Published private(set) var sharedShortcutActive = false
    @Published private(set) var recordingShortcutFor: String?
    @Published private(set) var shortcutMessage = ""
    @Published private(set) var diagnosticMessage = ""
    @Published private var input: InputSnapshot?
    @Published private var settingsError: String?
    @Published private(set) var peerDisplays = [PeerDisplay]()
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginItemBusy = false
    @Published private(set) var nearbyPads = [NearbyPad]()
    @Published private(set) var pairingStatus = ""
    @Published private(set) var pairingPhase = PairingPhase.idle
    @Published var macTarget = 0.0
    @Published private(set) var localDuckingEnabled: Bool
    @Published var localDuckingTarget: Double
    @Published private(set) var outputStatus = L("App volume unchanged")
    @Published private(set) var outputNotice: String?
    @Published private(set) var protectedOutputStatus = L("No native input apps protected")
    @Published private(set) var browserStatus = L("No tabs connected. Use the extension for browser recording.")
    @Published private(set) var networkScope: NetworkScope
    @Published private(set) var spaceMode: SpaceMode
    @Published private(set) var driverInstalling = false
    @Published private(set) var driverInstallStatus = ""
    @Published private(set) var showPairing = false
    @Published var errorMessage = ""
    private var microphoneUpdateError: String?
    @Published private(set) var enabled: Bool

    private let preferences = MacPreferences.defaults
    private let connectionLog = Logger(subsystem: "local.shenglin.mac", category: "connections")
    private let runLock: RunLock? = CommandLine.arguments.contains(where: { $0.hasPrefix("--microphone-agent") || $0 == "--browser-native-host" || $0 == "--output-validation" }) ? nil : RunLock()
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
    private var hotKeys: MicrophoneHotKeys?
    private let muteFeedback = NSSound(named: NSSound.Name("Ping"))
    private var shortcutMonitor: Any?
    private let localOutput = ApplicationOutput()
    private let browser = BrowserAdapter()
    private var observedInputDemand: LocalActivity?
    private let peerLedger = PeerDemandLedger(MacPreferences.defaults)
    private var timer: Timer?
    private var started = false

    var localMacName: String { PeerName.display(Host.current().localizedName, fallback: "Mac") }
    var paired: Bool { peerDisplays.contains(where: \.paired) }
    var pairingPendingActivation: Bool { peerDisplays.contains(where: \.pending) }
    var connection: String {
        let statuses = peerDisplays.map { $0.direct ? "\($0.name) · \($0.route) · \($0.activity(enabled: enabled))" : $0.status }
        return statuses.isEmpty ? L("No devices paired") : statuses.joined(separator: "；")
    }
    var isConnected: Bool { peerDisplays.contains(where: \.connected) }

    var inputCount: Int { (input?.count ?? 0) + browser.activeCount }
    private var recording: Bool? {
        if inputCount > 0 { return true }
        return input?.count != nil && browser.known ? false : nil
    }
    var localInputActive: Bool { input?.localDemand == true || browser.needsQuiet }
    var coordinationStatus: String {
        if !enabled { return L("Auto Coordination paused") }
        let peers = peerDisplays.filter { !$0.pending }
        let ready = peers.filter { $0.connected && ($0.spaceAllowed || ($0.direct && ($0.acceptsRemote || $0.control.peerAccepts))) }.count
        if ready > 0 { return L("Devices ready: %@", ready) }
        if pairingPendingActivation { return L("Verifying new pairing") }
        if peers.isEmpty { return localDuckingEnabled ? L("Local Coordination is on") : L("No devices added") }
        if peers.contains(where: \.direct) { return L("Nearby only") }
        if peers.contains(where: \.spaceAllowed) { return L("Waiting for devices to reconnect") }
        return peers.contains(where: \.connected) ? L("Waiting for proximity requirements") : L("Waiting for devices to connect")
    }
    var inputError: String? {
        settingsError ?? (input?.activeMicrophones == nil ? L("Core Audio input query failed") : microphoneAgentError)
    }
    var spaceStatus: String {
        let total = peerDisplays.filter(\.paired).count
        return L("Devices meeting proximity requirements: %@ / %@", peerDisplays.filter(\.spaceAllowed).count, total)
    }

    var iconName: String {
        if runLock == nil { return "exclamationmark.triangle.fill" }
        if !enabled { return "waveform.slash" }
        if paired && !isConnected { return "exclamationmark.circle" }
        return input?.localRecording == true ? "waveform.circle.fill" : "waveform"
    }

    private func recordConnection(_ event: String) {
        let pads = peerDisplays.filter(\.legacyPad)
        let direct = peerDisplays.filter { !$0.legacyPad }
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

    private let sharing = MicrophoneSharing()

    @Published private(set) var sharedInputs = SharedInputs(defaults: MacPreferences.defaults)
    @Published private(set) var microphoneSharing = MacPreferences.defaults.bool(forKey: "shareAudioInput")

    func selectMicrophones(_ selection: SharedInputs) {
        sharedInputs = selection
        selection.save(to: preferences)
        refreshSharing()
    }

    func setMicrophoneSharing(_ enabled: Bool) {
        microphoneSharing = enabled
        preferences.set(enabled, forKey: "shareAudioInput")
        refreshSharing()
    }

    private func refreshSharing() {
        sharing.refresh(enabled: microphoneSharing, selection: sharedInputs)
    }

    func start() {
        guard !started, runLock != nil else { return }
        started = true
        refreshSharing()
        recordConnection("startup")
        updateLoginItem()
        checkMicrophoneService(registerIfNeeded: true)
        do {
            controlServer = try ControlServer { [weak self] request in
                await self?.handleControl(request) ?? ControlResponse(ok: false, message: L("App is quitting"), status: nil)
            }
        } catch { errorMessage = L("Local control unavailable: %@", error.localizedDescription) }
        refreshPhysicalInputNames()
        var devicesProperty = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesProperty, .main) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshPhysicalInputNames() }
        }
        if let issue = LegacyOutputRecovery.recover() { errorMessage = issue }
        _ = peerLedger.expire(at: Int64(Date().timeIntervalSince1970))
        refreshSources()
        restoreMicrophoneShortcuts()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.browser.expire()
                self?.refreshInput()
                self?.expirePendingPairing()
                self?.expirePendingMacPeers()
                self?.refreshSpace()
                self?.expirePeerRequests()
            }
        }
        Task { [weak self] in
            do {
                let saved = try await Task.detached {
                    // Retry a transient Keychain read off the UI thread.
                    do { return try PairingStore.Restored() }
                    catch { return try PairingStore.Restored() }
                }.value
                guard let self else { return }
                for peer in saved.peers where peer.platform == .mac || peer.platform == .ipad || peer.transport == .wifiDirect { startPeer(peer) }
                for peer in saved.wifi { startPeer(peer, activation: .waitingForLink) }
                if let pending = saved.ble {
                    pairingStatus = L("Verifying the last pairing")
                    let peer = try PairedPeer(key: pending.key, name: pending.name ?? "iPad", platform: .ipad,
                                              localRole: .initiator, peripheralID: pending.peripheralID)
                    startPeer(peer, activation: .waitingForAck(until: pending.expiresAt))
                }
                if let issue = saved.issue { errorMessage = L("Could not read pending pairing: %@", issue) }
                peerNamesAvailable = true
                recordConnection("credentials-loaded")
            } catch {
                self?.errorMessage = L("Could not read pairing: %@", error.localizedDescription)
                self?.recordConnection("peer-keychain-read-failed")
            }
        }
    }

    private func refreshDisplays() {
        let displays = sessions.values.map { $0.display(spaceMode) }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if displays != peerDisplays { peerDisplays = displays }
    }

    private func exchange(for session: PeerSession) -> PeerExchange {
        PeerExchange(key: session.peer.key, role: session.peer.localRole,
            local: { [unowned self, unowned session] in self.makeLocalState(for: session) },
            receive: { [weak self, weak session] update in
                guard let self, let session else { return ("stalePairing", nil) }
                return (self.receivePeerState(update, from: session), nil)
            }, receiveAck: { [weak self, weak session] ack in
                if let session { self?.acceptPeerAck(ack, session: session) }
            })
    }

    private func startPeer(_ peer: PairedPeer, activation: PeerSession.Activation = .active) {
        let session = PeerSession(peer, activation: activation)
        guard sessions[session.id] == nil else { return }
        sessions[session.id] = session
        if !session.pending { configureDirect(session) }
        // Legacy Mac pairs used the opposite listening role. BLE-paired iPads always dial the Mac.
        let listens = session.legacyPad || peer.localRole == (peer.transport == .wifiDirect ? .initiator : .responder)
        session.lan = WiFiPeer(exchange(for: session), listens: listens,
            localName: { [unowned self] in self.localMacName },
            receiveName: { [unowned self, unowned session] in self.rename(session, to: $0) },
            verifiedChanged: { [weak self, weak session] verified in
                guard let self, let session, self.sessions[session.id] === session else { return }
                if verified && session.activation == .waitingForLink {
                    do {
                        self.activate(session, try PairingStore.promoteWiFi(peer.key))
                    } catch { self.errorMessage = L("Could not save verified device: %@", error.localizedDescription) }
                }
                self.refreshSpace()
                if !session.legacyPad {
                    self.recordConnection(verified ? "mac-peer-verified" : "mac-peer-disconnected")
                }
            }, networkScope: networkScope, onIssue: { [weak self, weak session] issue in
                guard let self, let session, let issue else { return }
                if session.legacyPad { self.errorMessage = L("%@ LAN: %@", session.peer.name, issue) }
                else if !self.pairingPhase.active { self.pairingStatus = L("%@ connection: %@", session.peer.name, issue) }
            })
        if activation != .waitingForLink { startBluetooth(session) }
        session.lan?.start()
        refreshDisplays()
    }

    private func startBluetooth(_ session: PeerSession) {
        let peer = session.peer
        guard peer.platform == .ipad || peer.platform == .android else { return }
        session.ble = BLEClient(exchange(for: session), targetPeripheralID: peer.peripheralID,
            rediscoverPeripheral: peer.platform == .android,
            otherAuthenticatedPeripherals: { [weak self, weak session] in
                guard let self, let session, !session.legacyPad else { return [] }
                return Set(self.sessions.values.compactMap { $0 === session ? nil : $0.ble?.authenticatedPeripheralID })
            },
            onStatus: { [weak self, weak session] state in
                guard let self, let session else { return }
                session.bluetooth = state
                self.refreshSpace()
            }, onAuthenticated: { [weak self, weak session] peripheralID in
                guard let session, session.peer.peripheralID != peripheralID,
                      !session.legacyPad || session.peer.peripheralID == nil else { return }
                do {
                    try session.change(.peripheral(peripheralID))
                } catch { self?.errorMessage = session.legacyPad ? L("Could not save device ID: %@", error.localizedDescription) : L("Could not save Bluetooth device ID: %@", error.localizedDescription) }
            }, onPeerName: { [weak self, weak session] name in
                if let session, session.legacyPad { self?.rename(session, to: name) }
            })
    }

    private func rename(_ session: PeerSession, to name: String) {
        guard session.activation != .waitingForLink, session.peer.name != name else { return }
        do {
            try session.change(.name(name))
            if session.legacyPad { lastAction = L("Updated device name for %@", name) }
            refreshDisplays()
        } catch { errorMessage = L("Could not save device name: %@", error.localizedDescription) }
    }

    func audioPeer(_ id: String) throws -> PairedPeer {
        guard let session = sessions[id], !session.pending else {
            throw audioFailure(L("Device has been unpaired"))
        }
        return session.peer
    }

    func removePeer(_ id: String) {
        guard let session = sessions[id], !session.pending else { return }
        do { try PairingStore.removePeer(session.peer.key) }
        catch { errorMessage = L("Could not unpair: %@", error.localizedDescription); return }
        refreshSharing()
        detach(session)
        lastAction = L("Unpaired")
    }

    private func detach(_ session: PeerSession) {
        sessions.removeValue(forKey: session.id)
        session.stop()
        releaseDemand(session.id)
        refreshDisplays()
    }

    private func releaseDemand(_ id: String) {
        let change = peerLedger.stopResponding(to: id, at: Int64(Date().timeIntervalSince1970))
        if case .ended = change { updateOutputQuiet() }
    }

    private func acceptPeerAck(_ ack: PeerStateAck, session: PeerSession) {
        guard session.legacyPad else { return }
        if case .waitingForAck = session.activation {
            let peer = session.peer
            do {
                activate(session, try PairingStore.promotePending(peer.key, name: peer.name, peripheralID: peer.peripheralID))
                refreshSpace()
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

    private func stagePeer(_ peer: PairedPeer) throws {
        try PairingStore.stageWiFi(peer)
        startPeer(peer, activation: .waitingForLink)
    }

    private func activate(_ session: PeerSession, _ saved: PairedPeer) {
        session.activate(saved)
        refreshSharing()
        if session.ble == nil { startBluetooth(session) }
        configureDirect(session)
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
            let saved = try PairingStore.peers()
            for session in expired {
                if let peer = saved.first(where: { $0.key == session.peer.key }) { activate(session, peer) }
                else { detach(session) }
            }
            refreshSpace()
        } catch { errorMessage = L("Could not check pending pairing: %@", error.localizedDescription) }
    }

    private var localActivity: LocalActivity {
        enabled && !quitting ? .monitoring(recording: recording) : .released
    }

    private func publishInputDemandIfChanged() {
        let current = localActivity
        guard current != observedInputDemand else { return }
        observedInputDemand = current
        for session in sessions.values { session.publish() }
    }

    private func makeLocalState(for session: PeerSession) -> PeerQuietUpdate {
        session.state(localActivity, revision: MacPreferences.nextSequence(), targetMilli: session.pendingTargetMilli)
    }

    private func refreshSpace(reset: Bool = false) {
        let now = Int64(Date().timeIntervalSince1970)
        for session in sessions.values {
            let changed = session.refreshSpace(enabled ? spaceMode : nil, ble: session.bluetooth.isReady, reset: reset, at: now)
            if changed && !session.allowed && enabled { releaseDemand(session.id) }
            if changed || reset { session.publish() }
        }
        refreshDisplays()
    }

    private func receivePeerState(_ update: PeerQuietUpdate, from session: PeerSession,
                                  via path: DeviceSession.Path = .nearby) -> String {
        let (refusal, change) = session.receive(update, via: path, enabled: enabled && !quitting,
                                                at: Int64(Date().timeIntervalSince1970), ledger: peerLedger)
        if let refusal {
            if case .ended = change.transition { updateOutputQuiet() }
            return refusal.rawValue
        }
        switch change.transition {
        case .started, .ended:
            let result = updateOutputQuiet(remoteStarted: change.transition == .started)
            lastAction = PeerResult.message(result, device: localMacName)
            return result
        case .updated, .unchanged:
            return update.known ? updateOutputQuiet() : "unknown"
        }
    }

    private func expirePeerRequests() {
        let change = peerLedger.expire(at: Int64(Date().timeIntervalSince1970))
        guard case let .ended(manual) = change else { return }
        updateOutputQuiet()
        lastAction = manual ? L("Kept your Mac volume setting") : L("Remote request timed out. Restoring Mac volume.")
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        preferences.set(value, forKey: "coordinationEnabled")
        for device in (try? MicrophoneStore.load().devices) ?? [] {
            AudioForensics.shared.event(device.selector, "coordination-changed", ["enabled": value])
        }
        if !value { stopResponding() }
        observedInputDemand = localActivity
        refreshSpace(reset: true)
    }

    private func stopResponding() {
        _ = peerLedger.stopResponding(at: Int64(Date().timeIntervalSince1970))
        updateOutputQuiet()
    }

    func setNetworkScope(_ scope: NetworkScope) {
        guard networkScope != scope else { return }
        networkScope = scope
        preferences.set(scope.rawValue, forKey: "networkScope")
        for session in sessions.values { session.lan?.setNetworkScope(scope) }
        refreshSpace(reset: true)
    }

    func setSpaceMode(_ mode: SpaceMode) {
        guard spaceMode != mode else { return }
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

    @discardableResult private func updateOutputQuiet(remoteStarted: Bool = false) -> String {
        let now = Int64(Date().timeIntervalSince1970)
        let local: Float? = enabled && !quitting && localDuckingEnabled && localInputActive
            ? Float(localDuckingTarget) : nil
        let demand = enabled && !quitting ? peerLedger.demand(at: now) : .idle
        let remote = demand == .idle ? nil : Float(macTarget)
        let previous = localOutput.round
        let result = localOutput.update(local: local, remote: remote, manualOverride: demand == .manual,
            remoteStarted: remoteStarted, protected: input?.protectedIdentities ?? [], inputKnown: input?.outputKnown == true)
        if localOutput.round == .manual {
            if demand == .automatic { peerLedger.takeOver(at: now) }
            if previous != .manual { lastAction = L("Stopped lowering apps for this session. Keeping your volume setting.") }
        }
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
        let protectedNames = Set((input?.native ?? [:]).compactMap { pid, identities -> String? in
            return sources.first { identities.contains($0.selector) }?.name ?? NSRunningApplication(processIdentifier: pid)?.localizedName
        }).sorted()
        let nextProtected = protectedNames.isEmpty ? L("No native input apps protected") : L("Protected audio: %@", protectedNames.joined(separator: ", "))
        if protectedOutputStatus != nextProtected { protectedOutputStatus = nextProtected }
        let nextBrowser = browser.summary
        if browserStatus != nextBrowser { browserStatus = nextBrowser }
        if previous == .idle && localOutput.round != .idle { lastAction = PeerResult.message(result, device: localMacName) }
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
        refreshInput(listSources: true)
    }

    private func refreshInput(listSources: Bool = false) {
        do {
            let next = try InputSnapshot()
            if listSources || input != next {
                let rows = next.availableSources()
                if sources != rows { sources = rows }
                if input != next { input = next }
                if settingsError != nil { settingsError = nil }
            }
        } catch {
            let message = L("Could not read app settings: %@", error)
            if settingsError != message { settingsError = message }
            if input != nil {
                input = nil
                sources = []
            }
        }
        refreshMicrophoneAgentStatus()
        publishInputDemandIfChanged()
        updateOutputQuiet()
    }

    private func refreshPhysicalInputNames() {
        let names = Dictionary(uniqueKeysWithValues: PhysicalInputSource.available().map { ($0.id, $0.name) })
        if physicalInputNames != names {
            physicalInputNames = names
            if microphoneSharing { refreshSharing() }
        }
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
            return true
        } catch {
            errorMessage = L("Could not save exclusions: %@", error.localizedDescription)
            return false
        }
    }

    private func toggleMute(_ selector: String) {
        if editMicrophone(selector, .toggleMute), !sharedShortcutEnabled {
            muteFeedback?.stop()
            muteFeedback?.currentTime = 0
            muteFeedback?.play()
        }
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
            let devices = Set(try MicrophoneStore.load().devices.map(\.selector))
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

    func setShortcut(_ shortcut: MicrophoneHotKey?, for selector: String) {
        if let shortcut, microphoneShortcuts.contains(where: { $0.key != selector &&
            $0.value.keyCode == shortcut.keyCode && $0.value.modifiers == shortcut.modifiers }) {
            shortcutMessage = L("Another dedicated microphone already uses this shortcut.")
            return
        }
        do {
            var updated = microphoneShortcuts
            updated[selector] = shortcut
            try HotKeyStore.save(updated)
            microphoneShortcuts = updated
            if recordingShortcutFor == selector { cancelShortcutRecording() }
            activateMicrophoneShortcuts()
        } catch {
            shortcutMessage = shortcut == nil ? L("Could not clear shortcut: %@", error.localizedDescription)
                : L("Could not set shortcut: %@", error.localizedDescription)
        }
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

    func mountMicrophone(peerID: String, microphone: PeerMicrophone) throws -> DedicatedMicrophone {
        let device = try MicrophoneStore.mount(peerID: peerID, microphone: microphone)
        refreshSources()
        return device
    }

    func changeMicrophoneSource(_ source: SourceCandidate) {
        guard source.usage == .idle else {
            errorMessage = source.usage == .unknown ? L("Cannot switch sources while microphone use is unknown.")
                : L("Stop recording with %@ before switching sources.", source.microphoneName ?? source.name)
            return
        }
        guard let selected = choosePhysicalSource() else { return }
        editMicrophone(source.selector, .select(name: source.name, source: selected))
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

    private func diagnosticDestination(_ panel: NSSavePanel, unknown: String, busy: String) -> URL? {
        func idle() -> Bool {
            guard input?.activeMicrophones?.isEmpty == true else {
                diagnosticMessage = input?.activeMicrophones == nil ? unknown : busy
                return false
            }
            return true
        }
        guard idle() else { return nil }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        // A recording can start while the destination picker is open.
        refreshInput()
        return idle() ? panel.url : nil
    }

    func chooseForensicLocation() {
        let panel = NSOpenPanel()
        panel.message = L("Choose a folder for raw audio. You can use an external SSD.")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard let url = diagnosticDestination(panel, unknown: L("Cannot change the diagnostics folder while microphone use is unknown."),
            busy: L("Stop recording with dedicated microphones before changing the diagnostics folder.")) else { return }
        AudioForensics.shared.setLocation(url)
        diagnosticMessage = L("New recordings will go to %@. Existing files will stay in the previous folder.", url.path)
    }

    func setForensicLimitGB(_ value: Int) {
        AudioForensics.shared.setLimitGB(value)
        diagnosticMessage = L("Storage limit set to %@ GB.", value)
    }

    func exportForensics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Shenglin-Diagnostics.zip"
        guard let url = diagnosticDestination(panel, unknown: L("Cannot export diagnostics while microphone use is unknown."),
            busy: L("Stop recording with dedicated microphones before exporting diagnostics. Audio history is saved automatically.")) else { return }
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

    @discardableResult func editMicrophone(_ selector: String, _ edit: MicrophoneStore.Edit) -> Bool {
        do {
            switch try MicrophoneStore.apply(edit, to: selector) {
            case .configured: break
            case .removed:
                if microphoneShortcuts[selector] != nil || recordingShortcutFor == selector { setShortcut(nil, for: selector) }
            case .muted(let muted): AudioForensics.shared.event(selector, "mute-changed", ["muted": muted])
            }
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
            let ids = Set(try MicrophoneStore.load().devices.compactMap { VirtualMicrophone.deviceID(uid: $0.uid) })
            if !inputDevicesIdle(ids) {
                driverInstallStatus = L("Stop using dedicated microphones before installing the driver.")
                return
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
            editMicrophone("bundle:\(bundle)", .select(name: url.deletingPathExtension().lastPathComponent, source: source))
        }
        else { _ = setExcluded("bundle:\(bundle)", add: true) }
    }

    func beginDeviceDiscovery() {
        beginPairing()
        if pairClient != nil { startLANPairing().browse() }
    }

    private func beginPairing() {
        guard cancelPairing() else { return }
        showPairing = true
        pairingPhase = .searching([])
        pairingStatus = L("Searching for nearby iPads")
        errorMessage = ""
        pairClient = PairClient(onDevices: { [weak self] devices in
            guard let self else { return }
            let pairedIDs = Set(self.sessions.values.compactMap(\.peer.peripheralID))
            self.nearbyPads = devices.filter { !pairedIDs.contains($0.id) }
        }, onStatus: { [weak self] in self?.pairingStatus = $0
        }, onNeedCode: { [weak self] in self?.pairingPhase = .enteringCode($0)
        }, onComplete: { [weak self] key, name, peripheralID in
            guard let self else { return }
            self.pairClient = nil
            do {
                let deadline = try PairingStore.stage(key, name: name, peripheralID: peripheralID).expiresAt
                self.pairingStatus = L("Code verified. Checking the new key.")
                let peer = try PairedPeer(key: key, name: name, platform: .ipad,
                                          localRole: .initiator, peripheralID: peripheralID)
                self.pairingPhase = .idle
                self.startPeer(peer, activation: .waitingForAck(until: deadline))
            } catch {
                self.pairingPhase = .failed
                self.errorMessage = L("Could not save new pairing: %@", error.localizedDescription)
            }
        }, onFailure: { [weak self] message in
            guard let self else { return }
            self.pairClient = nil
            self.nearbyPads = []
            if self.macPairing == nil { self.pairingPhase = .failed }
            self.pairingStatus = message
            self.errorMessage = message
        })
    }

    private func stopBluetoothPairing() {
        pairClient?.reject()
        pairClient = nil
        nearbyPads = []
    }

    func endDevicePairingPresentation() {
        // Closing a sheet must not discard a key already waiting for its first authenticated link.
        stopBluetoothPairing()
        macPairing?.stop()
        macPairing = nil
        pairingPhase = .idle
        showPairing = false
    }

    func offerDevicePairingCode() {
        guard cancelPairing() else { return }
        showPairing = true
        errorMessage = ""
        do {
            try startLANPairing().offer()
            pairingStatus = L("Enter this code on the other device within two minutes")
        } catch {
            pairingPhase = .failed
            pairingStatus = L("Could not start device pairing: %@", error.localizedDescription)
        }
    }

    func choosePad(_ id: UUID) {
        guard let pad = nearbyPads.first(where: { $0.id == id }), let pairClient else { return }
        macPairing?.stop()
        macPairing = nil
        pairingPhase = .connecting(pad.name)
        pairClient.choose(id)
    }

    func chooseMac(_ id: String) {
        stopBluetoothPairing()
        errorMessage = ""
        macPairing?.choose(id)
    }

    @discardableResult func submitPairingCode(_ code: String) -> Bool {
        guard case .enteringCode(let name) = pairingPhase else {
            pairingStatus = L("Select an iPad in pairing mode first")
            return false
        }
        do {
            if let pairClient {
                try pairClient.enterCode(code)
                pairingPhase = .verifying(name)
            } else if let macPairing {
                try macPairing.enterCode(code)
            } else { throw PairingError.wrongStep }
            return true
        } catch {
            pairingStatus = error.localizedDescription
            return false
        }
    }

    private func cancelPairing() -> Bool {
        endDevicePairingPresentation()
        guard let pendingPad else { return true }
        do { try PairingStore.clearPending() }
        catch {
            errorMessage = L("Could not cancel pending pairing: %@", error.localizedDescription)
            return false
        }
        detach(pendingPad)
        return true
    }

    private func startLANPairing() -> WiFiPairing {
        let session = WiFiPairing(localName: localMacName, platform: .mac,
            onPhase: { [weak self] phase in
                guard let self else { return }
                if !phase.active { self.macPairing = nil }
                self.pairingPhase = phase == .idle && self.pairClient != nil ? .searching([]) : phase
            }, onStatus: { [weak self] in self?.pairingStatus = $0.text },
            onComplete: { [weak self] peer in try self?.stagePeer(peer) })
        macPairing = session
        return session
    }

    private func expirePendingPairing() {
        guard let pendingPad, case .waitingForAck(let deadline) = pendingPad.activation, Date() >= deadline else { return }
        do { try PairingStore.clearPending() }
        catch { errorMessage = L("Could not clear expired pairing: %@", error.localizedDescription); return }
        detach(pendingPad)
        errorMessage = L("Could not connect to the iPad. The previous pairing was kept. Pair again.")
    }

    private var pairingPadName: String {
        switch pairingPhase {
        case .enteringCode(let name), .verifying(let name): pairClient == nil ? "" : name
        default: pendingPad?.peer.name ?? ""
        }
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
                      loginEnabled: loginEnabled, pairingActive: pairClient != nil,
                      pairingStatus: pairingStatus, pairingAwaitingCode: pairClient != nil && pairingPhase.awaitingCode,
                      pairingPadName: pairingPadName,
                      pairingPendingActivation: pairingPendingActivation,
                      nearbyPads: nearbyPads.map { .init(id: $0.id, name: $0.name) },
                      sources: sources.map { .init(selector: $0.selector, name: $0.name,
                                                   excluded: $0.isExcluded, muted: $0.isMuted,
                                                   active: $0.isActive, microphone: $0.microphoneName,
                                                   microphoneInUse: $0.usage == .inUse, usageUnknown: $0.usage == .unknown) },
                      error: errorMessage)
    }

    private func handleControl(_ request: ControlRequest) async -> ControlResponse {
        var problem: String?
        do {
            switch request.command {
            case .browser:
                guard let snapshot = request.browser else { throw NSError(domain: "ShenglinBrowser", code: 1) }
                try browser.accept(snapshot)
                publishInputDemandIfChanged()
                updateOutputQuiet()
                return .init(browser: BrowserReply(gain: localOutput.browserGain, leaseSeconds: 5, message: browserStatus))
            case .inputs:
                return .init(microphones: MicrophoneSharing.inputs())
            case .share, .unshare:
                if request.command == .share {
                    if let ids = request.sourceIDs ?? request.sourceID.map({ [$0] }) {
                        let available = Set(MicrophoneSharing.inputs().map(\.id))
                        guard !ids.isEmpty, Set(ids).isSubset(of: available) else {
                            throw MicrophoneProtocol.failure(L("Microphone unavailable or access denied"))
                        }
                        selectMicrophones(SharedInputs(Set(ids)))
                    } else if request.value == "all" { selectMicrophones(SharedInputs(nil)) }
                    else { throw PairingError.invalidMessage }
                }
                setMicrophoneSharing(request.command == .share)
                return .init()
            case .peers:
                let shared = microphoneSharing ? MicrophoneSharing.inputs().map(\.id).filter(sharedInputs.allows) : []
                return .init(microphonePeers: try PairingStore.peers().map {
                    ControlMicrophonePeer(id: MicrophoneProtocol.peerID($0), name: $0.name, platform: $0.platform, sharedInputUIDs: shared)
                })
            case .mounts:
                return .init(mounts: try MicrophoneStore.load().devices.filter { $0.remoteSource != nil })
            case .gain:
                guard let selector = request.value, let gain = request.gain else {
                    throw MicrophoneProtocol.failure(L("Missing mount ID or input gain"))
                }
                guard editMicrophone(selector, .gain(gain)) else { return .init(ok: false, message: errorMessage) }
                return .init(message: L("Input gain saved"))
            case .sources, .mount:
                guard let id = request.value else { throw MicrophoneProtocol.failure(L("Missing peer ID")) }
                if request.command == .mount, request.sourceID == nil {
                    return .init(ok: false, message: L("The other device has not granted access to this input"))
                }
                let peer = try MicrophoneStore.peer(id)
                let inputs = try await Task.detached { try MicrophoneProtocol.sources(peer: peer) }.value
                if request.command == .sources { return .init(microphones: inputs) }
                guard let source = inputs.first(where: { $0.id == request.sourceID }) else {
                    throw MicrophoneProtocol.failure(L("The other device has not granted access to this input"))
                }
                return .init(mounts: [try mountMicrophone(peerID: id, microphone: source)])
            case .unmount:
                guard let selector = request.value else { throw MicrophoneProtocol.failure(L("Missing mount ID")) }
                guard editMicrophone(selector, .remove(.remoteOnly)) else { return .init(ok: false, message: errorMessage) }
                return .init(message: L("Remote microphone removed"))
            case .status: refreshSources()
            case .driver: installDriver()
            case .stopAgent:
                do { try await performServiceOperation { try MicrophoneAgentStatus.service.unregister() } }
                catch { problem = L("Could not stop the background microphone service: %@", error.localizedDescription) }
            case .start:
                beginPairing()
                if pairClient == nil { problem = errorMessage }
            case .cancel: if !cancelPairing() { problem = errorMessage }
            case .choose:
                if let value = request.value, let id = UUID(uuidString: value),
                   nearbyPads.contains(where: { $0.id == id }), pairClient != nil { choosePad(id) }
                else { problem = L("Device not in scan results or pairing not started") }
            case .code:
                if let value = request.value {
                    if pairClient == nil { problem = L("Select an iPad in pairing mode first") }
                    else if !submitPairingCode(value.trimmingCharacters(in: .whitespacesAndNewlines)) { problem = pairingStatus }
                } else { problem = L("Enter the 6-digit code") }
            case .enable: setEnabled(true)
            case .disable: setEnabled(false)
            case .exclude, .include, .mute, .unmute:
                if let selector = request.value.flatMap(ExclusionStore.normalized) {
                    let command = request.command
                    let ok = command == .exclude || command == .include
                        ? setExcluded(selector, add: command == .exclude) : editMicrophone(selector, .mute(command == .mute))
                    if !ok { problem = errorMessage }
                } else { problem = L("Invalid app ID") }
            case .add, .remove:
                if let value = request.value, let selector = ExclusionStore.normalized(value), selector.hasPrefix("bundle:") {
                    let name = sources.first(where: { $0.selector == selector })?.name ?? String(selector.dropFirst(7))
                    let edit: MicrophoneStore.Edit = request.command == .add ? .addDefault(name: name) : .remove(.any)
                    if !editMicrophone(selector, edit) { problem = errorMessage }
                } else { problem = L("Enter the app bundle ID") }
            case .target:
                if let value = request.value, let split = value.lastIndex(of: ":"),
                   let number = Double(value[value.index(after: split)...]), (0...0.5).contains(number),
                   let session = sessions[String(value[..<split])], session.legacyPad {
                    setPadTarget(session.id, value: number)
                    padTargetEditChanged(session.id, false)
                } else { problem = L("Specify a paired device ID and a target volume from 0 to 0.5") }
            case .unknownMicrophone: return .init(ok: false, message: L("Unknown microphone operation"))
            case .unknown: problem = L("Unknown command")
            }
        } catch { return .init(ok: false, message: error.localizedDescription) }
        return .init(ok: problem == nil, message: problem, status: controlStatus())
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
        for session in sessions.values { session.control?.stop() }
        endDevicePairingPresentation()
        for session in sessions.values { session.publish() }
        stopResponding()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.sessions.values.forEach { $0.stop() }
            NSApp.terminate(nil)
        }
    }
}

extension AppModel {
    func hasDirectConnection(to id: String, at address: DirectAudioAddress) -> Bool {
        sessions[id]?.control?.isConnected(to: address) == true
    }

    func setDirectAddress(_ address: DirectAudioAddress?, for id: String) throws {
        guard let session = sessions[id], !session.pending else { throw audioFailure(L("Device has been unpaired")) }
        try session.change(.address(address))
        configureDirect(session)
        refreshDisplays()
    }

    func setRemoteDucking(_ allowed: Bool, for id: String) {
        guard let session = sessions[id], !session.pending else { return }
        do {
            try session.change(.remoteDucking(allowed))
            refreshDisplays()
        } catch { errorMessage = L("Could not save remote coordination. %@", error.localizedDescription) }
    }

    private func configureDirect(_ session: PeerSession) {
        session.control?.stop()
        guard session.peer.platform == .ipad else { return }
        let hosts = preferences.stringArray(forKey: "iPadDiscoveryHosts") ?? []
        session.control = DirectCoordination(peer: { [unowned session] in session.peer }, hosts: hosts,
            routeChanged: { [unowned self, unowned session] route in
                do { try session.change(.route(route)) }
                catch { errorMessage = error.localizedDescription }
            }, enabled: { [unowned self] in enabled && !quitting },
            request: { [unowned self, unowned session] in
                session.directRequest(recording: recording, revision: MacPreferences.nextSequence())
            }, incoming: { [unowned self, unowned session] update in
                if let update { _ = receivePeerState(update, from: session, via: .direct) }
                else { releaseDemand(DirectCoordination.source(session.id)) }
            }, changed: { [weak self] in self?.refreshDisplays() })
        session.control?.start()
    }
}

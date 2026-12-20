import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import os
import ServiceManagement
import UniformTypeIdentifiers

struct MacPeerDisplay: Identifiable, Equatable {
    let id: String
    let name: String
    let authenticated: Bool
    let spaceAllowed: Bool
    let pending: Bool
    let platform: PeerPlatform
    let requiresBLE: Bool
    let bleAuthenticated: Bool
    var connected: Bool { authenticated || bleAuthenticated }
    var link: String {
        if authenticated && bleAuthenticated { return L("Bluetooth and LAN verified") }
        if bleAuthenticated { return L("Bluetooth verified") }
        return authenticated ? L("LAN verified") : L("Disconnected")
    }
    var status: String {
        if pending { return L("%@: verifying new pairing", name) }
        if requiresBLE { return L("%@: waiting for Bluetooth proximity verification", name) }
        return "\(name) · \(link) · \(spaceAllowed ? (connected ? L("Coordination allowed") : L("Reconnection grace period")) : L("Waiting for proximity requirements"))"
    }
}

struct PadPeerDisplay: Identifiable, Equatable {
    let id: String
    let name: String
    let status: String
    let link: String
    let connected: Bool
    let spaceAllowed: Bool
    let target: Double
    let targetKnown: Bool
    var bluetooth = false
}

struct PeerDisplay: Identifiable, Equatable {
    let id: String
    let name: String
    let status: String
    let link: String
    var connected: Bool
    let spaceAllowed: Bool
    let pending: Bool
    var supportsAudio = true
    var platform: PeerPlatform = .ipad
    var bluetooth = false
    var direct = false
    var localLink = false
    var directConfigured = false
    var acceptsRemote = false
    var remoteAccepts = false

    var route: String {
        if pending { return L("Verifying pairing") }
        if direct && !localLink { return L("Direct") }
        if !connected {
            if directConfigured {
                return platform == .ipad ? L("Open Shenglin on iPad") : L("Retrying direct connection")
            }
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

@MainActor private final class PadPeerSession {
    let id: String
    let key: Data
    var name: String
    var peripheralID: UUID?
    var connectionState = BLEConnectionState.message(L("Connecting"))
    var bleReachable = false
    var wifiVerified = false
    var wifiEvidence = false
    var wifiIssue: String?
    var spaceGate = SpaceGate()
    var spaceAllowed = false
    var target = 0.0
    var targetKnown = false
    var targetEditing = false
    var pendingTargetMilli: Int?
    var lastAckSequence: UInt64?
    var client: BLEClient?
    var wifiPeer: WiFiPeer?

    init(id: String, key: Data, name: String, peripheralID: UUID?) {
        self.id = id
        self.key = key
        self.name = name
        self.peripheralID = peripheralID
    }

    func stop() {
        client?.stop()
        wifiPeer?.stop()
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
    @Published private(set) var padPeerDisplays = [PadPeerDisplay]()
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
    @Published private(set) var nearbyMacs = [NearbyMac]()
    @Published private(set) var macPairCode: String?
    @Published private(set) var macPairStatus = ""
    @Published private(set) var macPairAwaitingCode = false
    @Published private(set) var macPairBrowsing = false
    @Published private(set) var macPeerCount = 0
    @Published private(set) var macPeerDisplays = [MacPeerDisplay]()
    @Published private(set) var directMacCount = 0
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
    private var padSessions = [String: PadPeerSession]()
    private var macPairServer: MacPairServer?
    private var macPairClient: MacPairClient?
    private var macWifiPeers = [String: WiFiPeer]()
    private var directBLEPeers = [String: BLEClient]()
    private var directBLEVerified = Set<String>()
    private var savedMacPeers = [PairedPeer]()
    private var pendingMacIDs = Set<String>()
    private var lastPendingMacCheck = Date.distantPast
    private var macPeerVerified = Set<String>()
    private var macPeerWiFiEvidence = Set<String>()
    private var macPeerGates = [String: SpaceGate]()
    private var macPeerAllowed = Set<String>()
    private var quitting = false
    private var pairClient: PairClient?
    private var controlServer: ControlServer?
    // smd 可能长期不回复。所有服务操作串行执行，主线程只消费结果。
    private let serviceQueue = DispatchQueue(label: "Shenglin.ServiceManagement", qos: .utility)
    private var microphoneServicePending = false
    private var microphoneServiceEnabled: Bool?
    private var lastAgentStatusRead = Date.distantPast
    private var pendingKey: Data?
    private var pendingExpiresAt: Date?
    private var pendingPadName: String?
    private var pendingPadPeripheralID: UUID?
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
    var paired: Bool { !padPeerDisplays.isEmpty || macPeerCount > 0 }
    var pairingPendingActivation: Bool { pendingKey != nil || !pendingMacIDs.isEmpty }
    var peerDisplays: [PeerDisplay] {
        (padPeerDisplays.map {
            PeerDisplay(id: $0.id, name: $0.name, status: $0.status, link: $0.link,
                        connected: $0.connected, spaceAllowed: $0.spaceAllowed,
                        pending: pendingKey.map { sourceID(for: $0) } == $0.id, bluetooth: $0.bluetooth)
        } + macPeerDisplays.map {
            PeerDisplay(id: $0.id, name: $0.name, status: $0.status,
                        link: "\($0.platform.displayName) · \($0.link)",
                        connected: $0.connected, spaceAllowed: $0.spaceAllowed, pending: $0.pending, supportsAudio: $0.platform != .mac, platform: $0.platform, bluetooth: $0.bleAuthenticated)
        }).map { item in
            var row = item
            row.localLink = item.connected
            row.direct = directOnline.contains(row.id)
            row.directConfigured = directConfigured.contains(row.id)
            row.connected = row.connected || row.direct
            row.acceptsRemote = remoteAllowed.contains(row.id)
            row.remoteAccepts = remoteReceivers.contains(row.id)
            return row
        }
            .sorted { $0.name == $1.name ? $0.id < $1.id :
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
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
        let allowed = padPeerDisplays.filter(\.spaceAllowed).count + macPeerAllowed.count
        return L("Devices meeting proximity requirements: %@ / %@", allowed, padPeerDisplays.count + macPeerCount)
    }

    var iconName: String {
        if runLock == nil { return "exclamationmark.triangle.fill" }
        if !enabled { return "waveform.slash" }
        if paired && !isConnected { return "exclamationmark.circle" }
        return inputState.localRecording ? "waveform.circle.fill" : "waveform"
    }

    private func recordConnection(_ event: String) {
        connectionLog.notice("event=\(event, privacy: .public) pid=\(getpid()) app=\(Bundle.main.bundleURL.path, privacy: .public) padPaired=\(self.padPeerDisplays.count) padAllowed=\(self.padPeerDisplays.filter(\.spaceAllowed).count) macPaired=\(self.macPeerCount) macVerified=\(self.directMacCount) macAllowed=\(self.macPeerAllowed.count)")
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
                self?.refreshMacPeerSpaces()
                self?.expirePeerRequests()
            }
        }
        let generation = credentialLoadGeneration
        Task.detached { [weak self] in
            do {
                let peers = try MacCredentials.peers()
                var pending: MacCredentials.Pending?
                var pendingError: String?
                do { pending = try MacCredentials.pendingPairing(excluding: peers) }
                catch { pendingError = L("Could not read pending pairing: %@", error.localizedDescription) }
                await self?.loadedKeys(peers, pending: pending, errorMessage: pendingError, generation: generation)
            } catch {
                await self?.startupFailed(error.localizedDescription, generation: generation)
            }
        }
    }

    private func loadedKeys(_ peers: [PairedPeer],
                            pending: MacCredentials.Pending?,
                            errorMessage: String?, generation: Int) {
        guard generation == credentialLoadGeneration else { return }
        startMacPeers()
        for peer in peers where peer.platform == .ipad { configureDirect(peer) }
        for peer in peers where peer.platform == .ipad && peer.transport == nil { startPadPeer(peer) }
        if let pending {
            pendingKey = pending.key
            pendingExpiresAt = pending.expiresAt
            pendingPadName = pending.name
            pendingPadPeripheralID = pending.peripheralID
            pairingStatus = L("Verifying the last pairing")
            if let peer = try? PairedPeer(key: pending.key,
                                          name: PeerName.display(pending.name, fallback: "iPad"),
                                          platform: .ipad, localRole: .initiator,
                                          peripheralID: pending.peripheralID) { startPadPeer(peer) }
        }
        if let errorMessage { self.errorMessage = errorMessage }
        peerNamesAvailable = true
        recordConnection("credentials-loaded")
    }

    private func startupFailed(_ message: String, generation: Int) {
        guard generation == credentialLoadGeneration else { return }
        startMacPeers()
        errorMessage = message
        recordConnection("peer-keychain-read-failed")
    }

    private func refreshPadDisplays() {
        let displays: [PadPeerDisplay] = padSessions.values.map { session in
            let link = session.bleReachable ? L("Bluetooth verified") : session.wifiVerified ? L("LAN verified") : session.connectionState.text
            let space = session.spaceAllowed
                ? (session.bleReachable || session.wifiVerified ? L("Coordination allowed") : L("Reconnection grace period"))
                : L("Waiting for proximity requirements")
            return PadPeerDisplay(id: session.id, name: session.name,
                                  status: "\(session.name) · \(link) · \(space)",
                                  link: link,
                                  connected: session.bleReachable || session.wifiVerified,
                                  spaceAllowed: session.spaceAllowed, target: session.target,
                                  targetKnown: session.targetKnown, bluetooth: session.bleReachable)
        }.sorted { (left: PadPeerDisplay, right: PadPeerDisplay) in
            let order = left.name.localizedCaseInsensitiveCompare(right.name)
            return order == .orderedSame ? left.id < right.id : order == .orderedAscending
        }
        if displays != padPeerDisplays { padPeerDisplays = displays }
    }

    private func startPadPeer(_ peer: PairedPeer) {
        let id = sourceID(for: peer.key)
        if let existing = padSessions[id] {
            existing.name = peer.name
            existing.peripheralID = peer.peripheralID
            refreshPadDisplays()
            return
        }
        let session = PadPeerSession(id: id, key: peer.key, name: peer.name,
                                     peripheralID: peer.peripheralID)
        padSessions[id] = session
        refreshPadDisplays()
        session.client = BLEClient(key: peer.key, targetPeripheralID: peer.peripheralID,
            onStatus: { [weak self, weak session] status in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.padSessions[id] === session else { return }
                    session.connectionState = status
                    session.bleReachable = status.isReady
                    self.refreshPadSpace(session)
                }
            }, onPeerAck: { [weak self, weak session] ack in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.padSessions[id] === session else { return }
                    self.acceptPeerAck(ack, session: session)
                }
            }, onPeerState: { [weak self, weak session] update, done in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.padSessions[id] === session else { done("stale"); return }
                    done(self.receivePeerState(update, key: session.key,
                                               expectedOrigin: PeerRole.responder.rawValue, allowed: session.spaceAllowed))
                }
            }, onAuthenticated: { [weak self, weak session] peripheralID in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.padSessions[id] === session,
                          session.peripheralID == nil else { return }
                    do {
                        try MacCredentials.updatePadPeripheralID(session.key, peripheralID: peripheralID)
                        session.peripheralID = peripheralID
                    } catch { self.errorMessage = L("Could not save device ID: %@", error.localizedDescription) }
                }
            }, onPeerName: { [weak self, weak session] name in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.padSessions[id] === session,
                          session.name != name else { return }
                    self.updatePadName(session, name: name)
                }
            })
        session.wifiPeer = WiFiPeer(localOrigin: PeerRole.initiator.rawValue,
            remoteOrigin: PeerRole.responder.rawValue, listens: true,
            key: peer.key, localUpdate: { [unowned self, unowned session] in
                PeerQuietUpdate(origin: PeerRole.initiator.rawValue, revision: MacCredentials.nextSequence(),
                                quiet: !self.quitting && self.enabled && self.needsQuiet && session.spaceAllowed,
                                known: !self.enabled || self.quitting || !session.spaceAllowed || self.inputKnown,
                                validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds, targetMilli: session.pendingTargetMilli, key: session.key)
            }, localName: { [unowned self] in self.localMacName },
            receiveName: { [unowned self, unowned session] name in
                if session.name != name { self.updatePadName(session, name: name) }
            }, receiveUpdate: { [unowned self, unowned session] update in
                (self.receivePeerState(update, key: session.key, expectedOrigin: PeerRole.responder.rawValue,
                                       allowed: session.spaceAllowed), nil)
            }, receiveAck: { [unowned self, unowned session] ack in
                self.acceptPeerAck(ack, session: session)
            }, verifiedChanged: { [unowned self, unowned session] verified in
                session.wifiVerified = verified
                self.refreshPadSpace(session)
            }, networkScope: networkScope, wifiEvidenceChanged: { [unowned self, unowned session] verified in
                session.wifiEvidence = verified
                self.refreshPadSpace(session)
            }, onIssue: { [unowned self, unowned session] issue in
                session.wifiIssue = issue
                if let issue { self.errorMessage = L("%@ LAN: %@", session.name, issue) }
            })
        session.wifiPeer?.start()
        publishLocalDemand()
    }

    private func updatePadName(_ session: PadPeerSession, name: String) {
        do {
            if pendingKey == session.key { pendingPadName = name }
            else { try MacCredentials.updatePeerName(session.key, name: name) }
            session.name = name
            lastAction = L("Updated device name for %@", name)
            refreshPadDisplays()
        } catch { errorMessage = L("Could not save device name: %@", error.localizedDescription) }
    }

    func audioPeer(_ id: String) throws -> PairedPeer {
        guard let peer = try MacCredentials.peers().first(where: { sourceID(for: $0.key) == id }) else {
            throw audioFailure(L("Device has been unpaired"))
        }
        return peer
    }

    func removePeer(_ id: String) {
        guard !pendingMacIDs.contains(id), pendingKey.map({ sourceID(for: $0) }) != id,
              let key = savedMacPeers.first(where: { sourceID(for: $0.key) == id })?.key ?? padSessions[id]?.key else { return }
        do { try MacCredentials.removePeer(key) }
        catch { errorMessage = L("Could not unpair: %@", error.localizedDescription); return }
        // Persist first: a Keychain failure must leave the live relationship intact.
        controlLinks.removeValue(forKey: id)?.stop()
        remoteAllowed.remove(id)
        directConfigured.remove(id)
        clearRemoteDemand(id)
        savedMacPeers.removeAll { $0.key == key }
        removePadSession(for: key)
        macWifiPeers.removeValue(forKey: id)?.stop()
        directBLEPeers.removeValue(forKey: id)?.stop()
        directBLEVerified.remove(id)
        macPeerVerified.remove(id)
        macPeerWiFiEvidence.remove(id)
        macPeerGates.removeValue(forKey: id)
        macPeerAllowed.remove(id)
        let change = peerLedger.stopResponding(to: id, at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        if change.ended { updateOutputQuiet() }
        macPeerCount = savedMacPeers.count - pendingMacIDs.count
        directMacCount = macPeerVerified.count
        refreshMacPeerSpaces()
        lastAction = L("Unpaired")
    }

    private func removePadSession(for key: Data) {
        let id = sourceID(for: key)
        guard let session = padSessions.removeValue(forKey: id) else { return }
        session.stop()
        let change = peerLedger.stopResponding(to: id, at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        if change.ended { updateOutputQuiet() }
        refreshPadDisplays()
    }

    private func promotePendingPairing(_ key: Data) {
        if pendingKey == key {
            do {
                // Keep the old key until the iPad proves it accepted the new one.
                let confirmedName = PeerName.display(pendingPadName ?? pairingPadName, fallback: "iPad")
                let peer = try MacCredentials.promotePairing(key, name: confirmedName,
                                                             peripheralID: pendingPadPeripheralID)
                pendingKey = nil
                pendingExpiresAt = nil
                pendingPadName = nil
                pendingPadPeripheralID = nil
                preferences.set(sourceID(for: key), forKey: "pairedPadIdentity")
                preferences.set(confirmedName, forKey: "pairedPadName")
                padSessions[sourceID(for: key)]?.name = confirmedName
                configureDirect(peer)
                refreshPadDisplays()
                pairingStatus = L("Paired. %@ accepted the new key.", confirmedName)
                showPairing = false
            } catch {
                errorMessage = L("iPad accepted the pairing but this Mac could not save it: %@", error.localizedDescription)
                pairingStatus = errorMessage
            }
        }
    }

    private func acceptPeerAck(_ ack: PeerStateAck, session: PadPeerSession) {
        promotePendingPairing(session.key)
        guard ack.revision >= (session.lastAckSequence ?? 0) else { return }
        session.lastAckSequence = ack.revision
        lastAckSequence = max(lastAckSequence ?? 0, ack.revision)
        if session.pendingTargetMilli == ack.targetMilli { session.pendingTargetMilli = nil }
        session.client?.confirmTargetMilli(ack.targetMilli)
        if !session.targetEditing, let milli = ack.targetMilli, (0...500).contains(milli) {
            session.target = Double(milli) / 1000
            session.targetKnown = true
            refreshPadDisplays()
        }
        lastAction = PeerResult.message(ack.result, device: session.name)
    }

    private func persistPeerLedger() {
        preferences.set(try? JSONEncoder().encode(peerLedger), forKey: "peerDemandLedgerV3")
    }

    private func sourceID(for key: Data) -> String { Authentication.sign("paired-peer-id", key: key) }

    private func startMacPeers() {
        let peers: [PairedPeer]
        do {
            let pending = try MacCredentials.pendingMacPeers()
            pendingMacIDs = Set(pending.map { sourceID(for: $0.key) })
            peers = try MacCredentials.peers().filter { $0.platform == .mac || $0.transport == .wifiDirect } + pending
        } catch {
            errorMessage = L("Could not read pairing: %@", error.localizedDescription)
            return
        }
        savedMacPeers = peers
        macPeerCount = peers.count - pendingMacIDs.count
        recordConnection("mac-credentials-loaded")
        for (index, peer) in peers.enumerated() {
            let source = sourceID(for: peer.key)
            guard macWifiPeers[source] == nil else { continue }
            let localOrigin = peer.localRole.rawValue
            let remoteOrigin = peer.localRole.remote.rawValue
            let link = WiFiPeer(localOrigin: localOrigin, remoteOrigin: remoteOrigin,
                                listens: peer.transport == .wifiDirect ? peer.localRole == .initiator : peer.localRole == .responder, key: peer.key, localUpdate: { [unowned self] in
                PeerQuietUpdate(origin: localOrigin, revision: MacCredentials.nextSequence(),
                                quiet: !self.quitting && self.enabled && self.needsQuiet &&
                                       self.macPeerAllowed.contains(source),
                                known: !self.enabled || self.quitting || !self.macPeerAllowed.contains(source) || self.inputKnown,
                                validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds, key: peer.key)
            }, localName: { [unowned self] in self.localMacName },
            receiveName: { [unowned self] name in
                guard let index = self.savedMacPeers.firstIndex(where: { $0.key == peer.key }),
                      self.savedMacPeers[index].name != name else { return }
                do {
                    try MacCredentials.updatePeerName(peer.key, name: name)
                    self.savedMacPeers[index].name = name
                    self.refreshMacPeerSpaces()
                } catch { self.errorMessage = L("Could not save device name: %@", error.localizedDescription) }
            }, receiveUpdate: { [unowned self] update in
                (self.receivePeerState(update, key: peer.key, expectedOrigin: remoteOrigin,
                                       allowed: self.macPeerAllowed.contains(source)), nil)
            }, verifiedChanged: { [unowned self] verified in
                guard self.savedMacPeers.contains(where: { $0.key == peer.key }) else { return }
                if verified {
                    self.macPeerVerified.insert(source)
                    if self.pendingMacIDs.contains(source) {
                        do {
                            try MacCredentials.promoteMacPeer(peer.key)
                            self.pendingMacIDs.remove(source)
                            self.macPeerCount += 1
                            self.startDirectBLEPeer(peer)
                            if peer.platform == .ipad { self.configureDirect(peer) }
                        } catch { self.errorMessage = L("Could not save verified device: %@", error.localizedDescription) }
                    }
                }
                else { self.macPeerVerified.remove(source) }
                self.directMacCount = self.macPeerVerified.count
                self.refreshMacPeerSpaces()
                self.recordConnection(verified ? "mac-peer-\(index)-verified" : "mac-peer-\(index)-disconnected")
                if verified { self.macWifiPeers[source]?.sendCurrentState() }
            }, networkScope: networkScope, wifiEvidenceChanged: { [unowned self] verified in
                if verified { self.macPeerWiFiEvidence.insert(source) }
                else { self.macPeerWiFiEvidence.remove(source) }
                self.refreshMacPeerSpaces()
            }, onIssue: { [unowned self] issue in
                if let issue { self.macPairStatus = L("%@ connection: %@", peer.name, issue) }
            })
            macWifiPeers[source] = link
            link.start()
            if !pendingMacIDs.contains(source) { startDirectBLEPeer(peer) }
        }
        refreshMacPeerSpaces()
    }

    private func startDirectBLEPeer(_ peer: PairedPeer) {
        let source = sourceID(for: peer.key)
        guard peer.transport == .wifiDirect, [.ipad, .android].contains(peer.platform), directBLEPeers[source] == nil else { return }
        let client = BLEClient(key: peer.key, targetPeripheralID: peer.peripheralID,
            rediscoverPeripheral: peer.platform == .android,
            otherAuthenticatedPeripherals: { [weak self] in
                guard let self else { return [] }
                return Set(self.padSessions.values.compactMap { $0.client?.authenticatedPeripheralID } +
                    self.directBLEPeers.filter { $0.key != source }.values.compactMap { $0.authenticatedPeripheralID })
            }, localRole: peer.localRole,
            onStatus: { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.savedMacPeers.contains(where: { $0.key == peer.key }) else { return }
                    if state.isReady { self.directBLEVerified.insert(source) }
                    else { self.directBLEVerified.remove(source) }
                    self.refreshMacPeerSpaces()
                }
            }, onPeerState: { [weak self] update, done in
                Task { @MainActor [weak self] in
                    guard let self else { done("stalePairing"); return }
                    done(self.receivePeerState(update, key: peer.key, expectedOrigin: peer.localRole.remote.rawValue,
                                               allowed: self.macPeerAllowed.contains(source)))
                }
            }, onAuthenticated: { [weak self] peripheralID in
                Task { @MainActor [weak self] in
                    guard let self, let index = self.savedMacPeers.firstIndex(where: { $0.key == peer.key }),
                          self.savedMacPeers[index].peripheralID != peripheralID else { return }
                    do {
                        try MacCredentials.updatePadPeripheralID(peer.key, peripheralID: peripheralID)
                        self.savedMacPeers[index].peripheralID = peripheralID
                    } catch { self.errorMessage = L("Could not save Bluetooth device ID: %@", error.localizedDescription) }
                }
            })
        directBLEPeers[source] = client
        client.setDesired(enabled && needsQuiet && macPeerAllowed.contains(source),
                          known: !enabled || !macPeerAllowed.contains(source) || inputKnown)
    }

    private func expirePendingMacPeers() {
        guard !pendingMacIDs.isEmpty,
              Date().timeIntervalSince(lastPendingMacCheck) >= 5 else { return }
        lastPendingMacCheck = Date()
        do {
            let current = Set(try MacCredentials.pendingMacPeers().map { sourceID(for: $0.key) })
            let expired = pendingMacIDs.subtracting(current)
            guard !expired.isEmpty else { return }
            let saved = Set(try MacCredentials.peers().map { sourceID(for: $0.key) })
            for id in expired {
                if saved.contains(id) { macPeerCount += 1; continue }
                macWifiPeers.removeValue(forKey: id)?.stop()
                directBLEPeers.removeValue(forKey: id)?.stop()
                directBLEVerified.remove(id)
                macPeerVerified.remove(id)
                macPeerWiFiEvidence.remove(id)
                macPeerGates.removeValue(forKey: id)
                macPeerAllowed.remove(id)
            }
            pendingMacIDs = current
            savedMacPeers.removeAll { peer in
                let id = sourceID(for: peer.key)
                return expired.contains(id) && !saved.contains(id)
            }
            directMacCount = macPeerVerified.count
            refreshMacPeerSpaces()
        } catch { errorMessage = L("Could not check pending pairing: %@", error.localizedDescription) }
    }

    private func refreshMacPeerSpaces() {
        let now = Int64(Date().timeIntervalSince1970)
        var next = Set<String>()
        for source in macWifiPeers.keys {
            var gate = macPeerGates[source] ?? SpaceGate()
            if enabled, !pendingMacIDs.contains(source),
               gate.allows(spaceMode, ble: directBLEVerified.contains(source), wifi: networkScope.allows(lanVerified: macPeerVerified.contains(source), wifiVerified: macPeerWiFiEvidence.contains(source)), at: now) {
                next.insert(source)
            }
            macPeerGates[source] = gate
        }
        let removed = macPeerAllowed.subtracting(next)
        let changed = next != macPeerAllowed
        macPeerAllowed = next
        let displays = savedMacPeers.map { peer in
            let id = sourceID(for: peer.key)
            return MacPeerDisplay(id: id, name: peer.name,
                authenticated: macPeerVerified.contains(id), spaceAllowed: next.contains(id),
                pending: pendingMacIDs.contains(id), platform: peer.platform, requiresBLE: spaceMode.requiresBluetooth && !directBLEVerified.contains(id) && !next.contains(id),
                bleAuthenticated: directBLEVerified.contains(id))
        }
        if displays != macPeerDisplays { macPeerDisplays = displays }
        guard changed else { return }
        for source in removed {
            let change = peerLedger.stopResponding(to: source, at: now)
            if change.ended { updateOutputQuiet() }
        }
        if !removed.isEmpty { persistPeerLedger() }
        publishLocalDemand()
    }

    private func publishInputDemandIfChanged() {
        let current = [enabled, needsQuiet, inputKnown]
        guard current != observedInputDemand else { return }
        observedInputDemand = current
        publishLocalDemand()
    }

    private func publishLocalDemand() {
        for session in padSessions.values {
            session.client?.setDesired(enabled && needsQuiet && session.spaceAllowed, known: !enabled || !session.spaceAllowed || inputKnown)
            session.wifiPeer?.sendCurrentState()
        }
        for peer in macWifiPeers.values { peer.sendCurrentState() }
        for (source, client) in directBLEPeers {
            client.setDesired(enabled && !quitting && needsQuiet && macPeerAllowed.contains(source),
                              known: !enabled || quitting || !macPeerAllowed.contains(source) || inputKnown)
        }
    }

    private func refreshSpace() {
        for session in padSessions.values { refreshPadSpace(session) }
    }

    private func refreshPadSpace(_ session: PadPeerSession) {
        let allowed = enabled && session.spaceGate.allows(spaceMode, ble: session.bleReachable,
                                               wifi: networkScope.allows(lanVerified: session.wifiVerified, wifiVerified: session.wifiEvidence),
                                               at: Int64(Date().timeIntervalSince1970))
        guard allowed != session.spaceAllowed else { refreshPadDisplays(); return }
        session.spaceAllowed = allowed
        refreshPadDisplays()
        if !allowed {
            let change = peerLedger.stopResponding(to: session.id,
                                                  at: Int64(Date().timeIntervalSince1970))
            persistPeerLedger()
            if change.ended { updateOutputQuiet() }
        }
        publishLocalDemand()
    }

    private func receivePeerState(_ update: PeerQuietUpdate, key: Data,
                                  expectedOrigin: String, allowed: Bool, direct: Bool = false) -> String {
        let now = Int64(Date().timeIntervalSince1970)
        guard enabled && !quitting else { return "paused" }
        guard allowed else { return "outsideSpace" }
        let id = sourceID(for: key)
        let source = direct ? DirectCoordination.source(id) : id
        let change = peerLedger.accept(update, from: source, expectedOrigin: expectedOrigin, key: key, at: now)
        persistPeerLedger()
        if change.ended {
            let result = updateOutputQuiet()
            lastAction = PeerResult.message(result, device: localMacName)
            return result
        }
        if change.started {
            let result = updateOutputQuiet()
            lastAction = PeerResult.message(result, device: localMacName)
            return result
        }
        if !update.known { return "unknown" }
        return updateOutputQuiet()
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
        if !value {
            _ = peerLedger.stopResponding(at: Int64(Date().timeIntervalSince1970))
            persistPeerLedger()
            updateOutputQuiet()
        }
        resetSpaceEligibility()
    }

    func setNetworkScope(_ scope: NetworkScope) {
        networkScope = scope
        preferences.set(scope.rawValue, forKey: "networkScope")
        for session in padSessions.values { session.wifiPeer?.setNetworkScope(scope) }
        for peer in macWifiPeers.values { peer.setNetworkScope(scope) }
        resetSpaceEligibility()
    }

    func setSpaceMode(_ mode: SpaceMode) {
        spaceMode = mode
        preferences.set(mode.rawValue, forKey: "spaceMode")
        resetSpaceEligibility()
    }

    private func resetSpaceEligibility() {
        for session in padSessions.values { session.spaceGate.reset() }
        macPeerGates.removeAll()
        refreshSpace()
        refreshMacPeerSpaces()
        publishLocalDemand()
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
            let name = savedMacPeers.first {
                !pendingMacIDs.contains(sourceID(for: $0.key)) && MicrophoneProtocol.peerID($0) == remote.peerID
            }?.name ?? padSessions.values.first {
                $0.key != pendingKey && serviceName(key: $0.key) == remote.peerID
            }?.name ?? (peerNamesAvailable ? L("Unpaired device") : L("Device name unavailable"))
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
                if let source = selectedSource ?? (devices.contains(where: { $0.selector == selector }) ? nil :
                    PhysicalInputSource.available().first(where: \.isDefault)) {
                    if let old = devices.firstIndex(where: { $0.selector == selector }) {
                        if let id = VirtualMicrophone.deviceID(uid: devices[old].uid),
                           (activeInputPIDs(on: id)?.isEmpty != true) {
                            throw NSError(domain: "Shenglin", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: L("Stop using this dedicated microphone before changing sources")])
                        }
                        devices[old] = DedicatedMicrophone(bundle: String(selector.dropFirst(7)), name: name,
                            sourceUID: source.id, sampleRate: source.sampleRate, channels: source.channels)
                    } else {
                        devices.append(DedicatedMicrophone(bundle: String(selector.dropFirst(7)), name: name,
                            sourceUID: source.id, sampleRate: source.sampleRate, channels: source.channels))
                    }
                } else if !devices.contains(where: { $0.selector == selector }) {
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
        if pendingKey != nil {
            do { try MacCredentials.clearPendingPairing() }
            catch { errorMessage = L("Could not clear the previous pending pairing: %@", error.localizedDescription); return }
            if let pendingKey { removePadSession(for: pendingKey) }
            pendingKey = nil
            pendingExpiresAt = nil
            pendingPadName = nil
            pendingPadPeripheralID = nil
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
            let pairedIDs = Set(self.padSessions.values.compactMap(\.peripheralID) +
                                self.savedMacPeers.compactMap(\.peripheralID))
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
                let deadline = try MacCredentials.stagePairing(key, name: name, peripheralID: peripheralID)
                self.pendingKey = key
                self.pendingExpiresAt = deadline
                self.pendingPadName = name
                self.pendingPadPeripheralID = peripheralID
                self.pairingStatus = L("Code verified. Checking the new key.")
                self.startPadPeer(try PairedPeer(key: key, name: name, platform: .ipad,
                                                 localRole: .initiator, peripheralID: peripheralID))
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

    func cancelDeviceDiscovery() {
        cancelPairing()
        cancelMacPairing()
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
        if pendingKey != nil {
            do { try MacCredentials.clearPendingPairing() }
            catch { errorMessage = L("Could not cancel pending pairing: %@", error.localizedDescription) }
        }
        restorePreviousPairing()
        showPairing = false
    }

    func offerMacPairing() {
        cancelMacPairing()
        errorMessage = ""
        do {
            let server = try MacPairServer(localName: localMacName, platform: .mac, onStatus: { [weak self] status in
                self?.macPairStatus = status.text
                if status == .expired { self?.macPairCode = nil; self?.macPairServer = nil }
            }, onComplete: { [weak self] peer in
                try MacCredentials.stageMacPeer(peer)
                self?.startMacPeers()
                self?.macPairCode = nil
            })
            macPairServer = server
            macPairCode = server.code
            macPairStatus = L("Enter this code on the other device within two minutes")
            try server.start()
        } catch {
            cancelMacPairing()
            macPairStatus = L("Could not start device pairing: %@", error.localizedDescription)
        }
    }

    func browseMacPairing() {
        cancelMacPairing()
        macPairBrowsing = true
        let browser = MacPairClient(localName: localMacName, platform: .mac, onDevices: { [weak self] devices in
            self?.nearbyMacs = devices
        }, onStatus: { [weak self] status in
            self?.macPairStatus = status.text
            if status == .disconnected { self?.macPairAwaitingCode = false }
            if status == .expired { self?.cancelMacPairing() }
        }, onReadyForCode: { [weak self] in
            self?.macPairAwaitingCode = true
            self?.macPairStatus = L("Enter the code shown on the other device")
        }, onComplete: { [weak self] peer in
            try MacCredentials.stageMacPeer(peer)
            self?.startMacPeers()
            self?.macPairBrowsing = false
            self?.macPairAwaitingCode = false
        })
        macPairClient = browser
        browser.start()
    }

    func chooseMac(_ id: String) {
        cancelPairing()
        macPairClient?.choose(id)
    }

    func submitMacPairCode() {
        guard let macPairClient, macPairAwaitingCode else { return }
        do {
            try macPairClient.enterCode(macPairCodeInput.trimmingCharacters(in: .whitespacesAndNewlines))
            macPairCodeInput = ""
            macPairAwaitingCode = false
        } catch { macPairStatus = error.localizedDescription }
    }

    func cancelMacPairing() {
        macPairServer?.stop()
        macPairServer = nil
        macPairClient?.stop()
        macPairClient = nil
        macPairCode = nil
        macPairCodeInput = ""
        macPairAwaitingCode = false
        macPairBrowsing = false
        nearbyMacs = []
    }

    private func restorePreviousPairing() {
        if let pendingKey { removePadSession(for: pendingKey) }
        pendingKey = nil
        pendingExpiresAt = nil
        pendingPadName = nil
        pendingPadPeripheralID = nil
    }

    private func expirePendingPairing() {
        guard let pendingExpiresAt, Date() >= pendingExpiresAt else { return }
        do { try MacCredentials.clearPendingPairing() }
        catch { errorMessage = L("Could not clear expired pairing: %@", error.localizedDescription); return }
        if let pendingKey { removePadSession(for: pendingKey) }
        pendingKey = nil
        self.pendingExpiresAt = nil
        pendingPadName = nil
        pendingPadPeripheralID = nil
        restorePreviousPairing()
        errorMessage = L("Could not connect to the iPad. The previous pairing was kept. Pair again.")
    }

    private func controlStatus() -> ControlStatus {
        let peerStatuses = padSessions.values.map { session in
            ControlStatus.Peer(id: session.id, name: session.name, platform: .ipad,
                               bluetoothVerified: session.bleReachable, wifiVerified: session.wifiVerified,
                               directVerified: directOnline.contains(session.id), spaceAllowed: session.spaceAllowed,
                               target: session.targetKnown ? session.target : nil)
        } + savedMacPeers.map { peer in
            let id = sourceID(for: peer.key)
            return ControlStatus.Peer(id: id, name: peer.name, platform: peer.platform,
                                      bluetoothVerified: directBLEVerified.contains(id), wifiVerified: macPeerVerified.contains(id),
                                      directVerified: directOnline.contains(id), spaceAllowed: macPeerAllowed.contains(id), target: nil)
        }
        return ControlStatus(connection: connection, paired: paired, enabled: enabled, inputCount: inputCount,
                      captureDiagnostics: MicrophoneAgentStatus.current()?.diagnostics,
                      peers: peerStatuses.sorted { $0.name == $1.name ? $0.id < $1.id :
                          $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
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
                    let peers = try MacCredentials.peers().map { ControlMicrophonePeer(id: MicrophoneProtocol.peerID($0), name: $0.name, platform: $0.platform) }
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
        case "exclude.add", "exclude.remove":
            if let value = request.value, let selector = ExclusionStore.normalized(value) {
                if !setExcluded(selector, add: request.command == "exclude.add") { problem = errorMessage }
            } else { problem = L("Invalid app ID") }
        case "mute.add", "mute.remove":
            if let value = request.value, let selector = ExclusionStore.normalized(value) {
                if !setMuted(selector, add: request.command == "mute.add") { problem = errorMessage }
            } else { problem = L("Invalid app ID") }
        case "microphone.add", "microphone.remove":
            if let value = request.value, let selector = ExclusionStore.normalized(value), selector.hasPrefix("bundle:") {
                let name = sources.first(where: { $0.selector == selector })?.name ?? String(selector.dropFirst(7))
                if !setMicrophone(selector, name: name, add: request.command == "microphone.add") { problem = errorMessage }
            } else { problem = L("Enter the app bundle ID") }
        case "target.set":
            if let value = request.value, let split = value.lastIndex(of: ":"),
               let number = Double(value[value.index(after: split)...]), (0...0.5).contains(number),
               let session = padSessions[String(value[..<split])] {
                setPadTarget(session.id, value: number)
                padTargetEditChanged(session.id, false)
            } else { problem = L("Specify a paired device ID and a target volume from 0 to 0.5") }
        default: problem = L("Unknown command")
        }
        return ControlResponse(ok: problem == nil, message: problem, status: controlStatus())
    }

    func setPadTarget(_ id: String, value: Double) {
        guard let session = padSessions[id] else { return }
        session.target = value
        refreshPadDisplays()
    }

    func padTargetEditChanged(_ id: String, _ editing: Bool) {
        guard let session = padSessions[id] else { return }
        session.targetEditing = editing
        if !editing {
            let milli = Int((session.target * 1000).rounded())
            session.pendingTargetMilli = milli
            session.client?.setTargetMilli(milli)
            session.wifiPeer?.sendCurrentState()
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
        for session in padSessions.values {
            session.client?.setDesired(false)
            session.wifiPeer?.sendCurrentState()
        }
        for peer in macWifiPeers.values { peer.sendCurrentState() }
        for peer in directBLEPeers.values { peer.setDesired(false) }
        _ = peerLedger.stopResponding(at: Int64(Date().timeIntervalSince1970))
        persistPeerLedger()
        updateOutputQuiet()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.padSessions.values.forEach { $0.stop() }
            self?.macWifiPeers.values.forEach { $0.stop() }
            self?.directBLEPeers.values.forEach { $0.stop() }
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
        try MacCredentials.setAudioAddress(address, for: peer.key)
        peer.audioAddress = address
        if peer.platform == .ipad { configureDirect(peer) }
    }

    func setRemoteDucking(_ allowed: Bool, for id: String) {
        do {
            let peer = try audioPeer(id)
            try MacCredentials.setRemoteDucking(allowed, for: peer.key)
            if allowed { remoteAllowed.insert(id) }
            else {
                remoteAllowed.remove(id)
                clearRemoteDemand(id)
            }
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
                try MacCredentials.rememberRoute(route, for: peer.key)
                self.directConfigured.insert(id)
            } catch { self.errorMessage = error.localizedDescription }
        }, outgoing: { [unowned self] requested in
            let active = self.enabled && !self.quitting
            return CoordinationFrame(acceptsRequests: active && self.remoteAllowed.contains(id),
                                     requestedByPeer: requested && active) {
                let quiet = self.needsQuiet
                let known = self.inputKnown
                guard quiet || !known else { return nil }
                return PeerQuietUpdate(origin: peer.localRole.rawValue, revision: MacCredentials.nextSequence(),
                                quiet: quiet, known: known,
                                validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds, key: peer.key)
            }
        }, incoming: { [unowned self] update in
            guard let update else { self.clearRemoteDemand(id); return }
            _ = self.receivePeerState(update, key: peer.key, expectedOrigin: peer.localRole.remote.rawValue,
                                      allowed: self.remoteAllowed.contains(id), direct: true)
        }, state: { [unowned self] online, accepts in
            if online { self.directOnline.insert(id) }
            else { self.directOnline.remove(id); self.clearRemoteDemand(id) }
            if accepts { self.remoteReceivers.insert(id) }
            else { self.remoteReceivers.remove(id) }
        })
        controlLinks[id] = link
        link.start()
    }
}

import AVFAudio
import Foundation
import Network
import UIKit

/// The two services share connection handling but have independent settings, listeners and clients.
@MainActor final class AudioSharing {
    private let session: RemoteAudioSession
    private let kind: PeerAudioKind
    private let readVolume: () -> Float?
    private let setVolume: (Float) -> Void
    private var level: SpeakerLevel? { readVolume().flatMap(SpeakerLevel.init) }
    private var peers = [String: PairedPeer]()
    private let listeners: AudioListeners
    private var clients = [UUID: (binding: AudioListeners.Binding, wire: PeerAudioConnection)]()
    // A connected sender can send silence indefinitely. Reserve the connection,
    // but leave the audio session and input routes alone until the first signal.
    private var waitingSpeaker: UUID?
    private var activeID: UUID? { waitingSpeaker ?? session.client(for: kind) }
    private var notifications = [NSObjectProtocol]()
    private var permissionRequest = 0
    private var preference: String { kind == .microphone ? "shareAudioInput" : "receiveAudio" }
    private(set) var selection = SharedInputs(defaults: .standard)
    private var sharedInputs: [PeerMicrophone] { inputs.filter { selection.allows($0.id) } }
    private(set) var inputs = [PeerMicrophone]()
    private var permitted: Bool { kind == .speaker || AVAudioApplication.shared.recordPermission == .granted }
    private var interrupted = false
    private var handoff: UIBackgroundTaskIdentifier = .invalid

    private(set) var enabled = false
    private(set) var status: LocalizedStatus
    var running: Bool { activeID != nil }
    var changed: () -> Void = {}

    init(_ kind: PeerAudioKind, session: RemoteAudioSession,
         readVolume: @escaping () -> Float? = { nil }, setVolume: @escaping (Float) -> Void = { _ in }) {
        self.readVolume = readVolume
        self.setVolume = setVolume
        self.session = session
        self.kind = kind
        listeners = AudioListeners(kind)
        status = kind == .microphone ? LocalizedStatus("Sharing off") : LocalizedStatus("Reception off")
        enabled = UserDefaults.standard.bool(forKey: preference)
        if kind == .speaker {
            SpeakerInvitations.shared.onInvitation = { [weak self] in
                self?.beginHandoff()
                self?.reconcile()
            }
        }
        let events = [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification,
                      AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                      kind == .microphone ? AVAudioSession.routeChangeNotification : .AVAudioEngineConfigurationChange]
        notifications = events.map { event in
            NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in self?.handle(note) }
            }
        }
    }

    deinit { notifications.forEach(NotificationCenter.default.removeObserver) }

    // Give the sender time to discover the listener and finish selecting the output.
    // Once audio starts the playback session owns background execution.
    private func beginHandoff() {
        guard enabled, !peers.isEmpty, handoff == .invalid, session.stream(SpeakerPlayback.self)?.hasPlayedAudio != true,
              UIApplication.shared.applicationState == .background else { return }
        handoff = UIApplication.shared.beginBackgroundTask(withName: "Shenglin speaker handoff") { [weak self] in
            self?.endHandoff()
        }
    }

    private func endHandoff() {
        guard handoff != .invalid else { return }
        UIApplication.shared.endBackgroundTask(handoff)
        handoff = .invalid
    }

    private func handle(_ note: Notification) {
        switch note.name {
        case UIApplication.didBecomeActiveNotification:
            interrupted = false
            endHandoff()
            reconcile()
        case UIApplication.didEnterBackgroundNotification:
            if kind == .speaker { beginHandoff() } else { reconcile() }
        case AVAudioSession.routeChangeNotification:
            if let capture = session.stream(MicrophoneCapture.self), !capture.routeMatches { stopStream() }
            reconcile()
        default:
            if note.name == AVAudioSession.interruptionNotification {
                interrupted = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            } else {
                if note.name == .AVAudioEngineConfigurationChange {
                    guard let player = session.stream(SpeakerPlayback.self), (note.object as? AVAudioEngine) === player.engine else { return }
                }
                interrupted = false
            }
            let wasPlaying = kind == .speaker && running
            if interrupted || note.name != AVAudioSession.interruptionNotification { stopStream() }
            reconcile(message: wasPlaying ? LocalizedStatus("Playback interrupted. Restart playback on the sending device.") : nil)
        }
    }

    func selectInputs(_ selection: SharedInputs) {
        guard kind == .microphone else { return }
        self.selection = selection
        selection.save(to: .standard)
        if let capture = session.stream(MicrophoneCapture.self), !selection.allows(capture.sourceID) {
            stopStream()
        }
        reconcile()
    }

    func setEnabled(_ value: Bool) {
        permissionRequest += 1
        guard value, !permitted else { saveEnabled(value); return }
        let request = permissionRequest
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self, self.permissionRequest == request else { return }
                if granted { self.saveEnabled(true) }
                else { self.reconcile(message: LocalizedStatus("Allow microphone access in Settings")) }
            }
        }
    }

    private func saveEnabled(_ value: Bool) {
        enabled = value
        if value { interrupted = false }
        UserDefaults.standard.set(value, forKey: preference)
        reconcile()
    }

    func update(peers: [PairedPeer]) {
        self.peers = Dictionary(uniqueKeysWithValues: peers.map { (MicrophoneProtocol.peerID($0), $0) })
        reconcile()
    }

    private func reconcile(message: LocalizedStatus? = nil) {
        let foreground = UIApplication.shared.applicationState == .active
        if kind == .microphone && !interrupted && foreground && session.client(for: .speaker) == nil {
            let audio = AVAudioSession.sharedInstance()
            // Enumerating input routes requires an input-capable category, not live capture.
            if audio.category != .playAndRecord {
                try? audio.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
            }
            inputs = MicrophoneCapture.inputs()
        }
        let missing = kind == .microphone && sharedInputs.isEmpty
        let available = !interrupted && permitted && (kind == .speaker || (foreground && !missing))
        if kind == .speaker {
            SpeakerInvitations.shared.retainOnly(enabled ? Set(peers.keys) : [])
            if !enabled || peers.isEmpty || session.stream(SpeakerPlayback.self)?.hasPlayedAudio == true { endHandoff() }
        }
        for (id, client) in clients where !enabled || !permitted || !client.binding.allowed(by: peers) || (!available && id != activeID) {
            if id == activeID { stopStream() }
            else { clients.removeValue(forKey: id)?.wire.cancel() }
        }
        if let message { status = message }
        else if !enabled { status = kind == .microphone ? LocalizedStatus("Sharing off") : LocalizedStatus("Reception off") }
        else if !permitted { status = LocalizedStatus("Allow microphone access in Settings") }
        else if interrupted { status = LocalizedStatus("Audio interrupted. Waiting to resume.") }
        else if kind == .microphone {
            if running { status = LocalizedStatus("Sharing microphone") }
            else if !foreground { status = LocalizedStatus("Return to the iPad to use it again") }
            else if selection.ids?.isEmpty == true { status = LocalizedStatus("No microphones selected") }
            else if session.client(for: .speaker) != nil { status = LocalizedStatus("Stop remote playback on the iPad first") }
            else if inputs.isEmpty { status = LocalizedStatus("No microphones available") }
            else if missing { status = LocalizedStatus("Source disconnected") }
            else { status = peers.isEmpty ? LocalizedStatus("No devices added") : LocalizedStatus("Waiting for a device to use the microphone") }
        } else if let activeID, let peerID = clients[activeID]?.binding.peerID, let name = peers[peerID]?.name {
            status = session.stream(SpeakerPlayback.self)?.hasPlayedAudio == true ? LocalizedStatus("Playing audio from %@", name) :
                LocalizedStatus("Connected to %@. Waiting for audio.", name)
        } else {
            status = peers.isEmpty ? LocalizedStatus("No devices added") : LocalizedStatus("Waiting for audio")
        }
        changed()
        listeners.update(enabled && available ? peers : [:], accept: { [weak self] connection, peer, binding in
            guard let self, self.enabled, self.permitted, !self.interrupted, binding.allowed(by: self.peers), self.clients.count < 8 else { connection.cancel(); return }
            self.accept(connection, peer: peer, binding: binding)
        }, failure: { [weak self] error in
            guard let self, !self.running else { return }
            self.status = self.kind == .microphone ? LocalizedStatus("Could not start the microphone listener. %@", error)
                : LocalizedStatus("Could not start the speaker listener. %@", error)
            self.changed()
        })
    }

    private func accept(_ connection: NWConnection, peer: PairedPeer, binding: AudioListeners.Binding) {
        let id = UUID(), wire = PeerAudioConnection(kind: kind)
        clients[id] = (binding, wire)
        DispatchQueue.global(qos: .userInitiated).async { [weak self, kind] in
            var problem: LocalizedStatus?
            defer {
                wire.cancel()
                let message = problem
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.clients.removeValue(forKey: id)
                    guard self.activeID == id else { return }
                    self.stopStream()
                    self.reconcile(message: message)
                }
            }
            do { try wire.accept(connection, peer: peer, direct: binding.port != nil) }
            catch { return } // Never respond to an unauthenticated peer.
            do {
                let request = try wire.readRequest()
                if kind == .speaker {
                    try DispatchQueue.main.sync {
                        guard let self, self.enabled, self.clients[id] != nil, binding.allowed(by: self.peers) else {
                            throw audioFailure(L("Sharing stopped"))
                        }
                        if binding.port != nil {
                            SpeakerInvitations.shared.listen(request.fields, from: connection.endpoint, peer: binding.peerID)
                        }
                    }
                }
                switch request.operation {
                case .probe:
                    var reply = ["available": true]
                    if kind == .speaker { reply["volume"] = DispatchQueue.main.sync { self?.level != nil } }
                    try wire.respond(reply)
                case .list:
                    let sources = DispatchQueue.main.sync {
                        guard let self, self.clients[id] != nil else { return [PeerMicrophone]() }
                        return self.sharedInputs
                    }
                    try wire.respond(["sources": sources])
                case .stream(let source):
                    let samples = try DispatchQueue.main.sync {
                        guard let self, self.sharedInputs.contains(where: { $0.id == source }) else { throw audioFailure(L("Microphone unavailable or access denied")) }
                        return try self.start(MicrophoneCapture(sourceID: source), for: id).samples
                    }
                    try wire.respond(MicrophoneFormat())
                    while true { try wire.send(Data([2]) + samples.next()) }
                case .play:
                    let decoder = request.fields["codec"] == "opus" ? SpeakerOpusDecoder() : nil
                    let timing: SpeakerProtocol.Timing = decoder != nil && binding.port != nil ? .directOpus : .standard
                    let slots = DispatchSemaphore(value: timing.prebuffer + SpeakerProtocol.acknowledgementInterval + 1)
                    let initial: SpeakerLevel? = try DispatchQueue.main.sync {
                        guard let self, self.enabled, !self.interrupted, self.clients[id] != nil else { throw audioFailure(L("Sharing stopped")) }
                        guard self.activeID == nil else { throw audioFailure(L("Another device is streaming audio")) }
                        self.waitingSpeaker = id
                        self.reconcile()
                        return request.fields["volume"] == "1" ? self.level : nil
                    }
                    try wire.respond(SpeakerProtocol.Ready(level: initial, opus: decoder != nil))
                    var received = 0
                    while true {
                        let frame = try wire.next()
                        let boundary = received % SpeakerProtocol.acknowledgementInterval == 0
                        let edit = initial != nil && boundary ? try SpeakerProtocol.volumeCommand(from: frame) : nil
                        let audio = edit == nil ? frame : try wire.next()
                        let pcm = try decoder?.decode(audio) ?? SpeakerPlayback.uncompressed(audio)
                        guard slots.wait(timeout: .now() + 0.3) == .success else {
                            problem = LocalizedStatus("Playback is falling behind. Restart playback on the sending device.")
                            throw audioFailure(L("Remote playback buffer full"))
                        }
                        received += 1
                        let acknowledge = received % SpeakerProtocol.acknowledgementInterval == 0
                        let level: SpeakerLevel? = try DispatchQueue.main.sync {
                            guard let self, self.activeID == id else { throw audioFailure(L("Reception stopped")) }
                            if let edit { self.setVolume(edit.scalar) }
                            if let player = self.session.stream(SpeakerPlayback.self) {
                                player.enqueue(pcm)
                            } else if SpeakerPlayback.hasSignal(pcm) {
                                let player = try self.start(SpeakerPlayback(timing: timing, slots: slots) { [weak self] in
                                    guard let self, self.activeID == id else { return }
                                    self.reconcile()
                                }, for: id)
                                self.waitingSpeaker = nil
                                player.enqueue(pcm)
                            } else {
                                slots.signal()
                            }
                            return acknowledge && initial != nil ? self.level : nil
                        }
                        if acknowledge { try wire.send(SpeakerProtocol.receipt(level: level)) }
                    }
                }
            } catch {
                try? wire.respond(["error": String(error.localizedDescription.prefix(120))])
            }
        }
    }

    private func start<S: RemoteAudioStream>(_ stream: @autoclosure () -> S, for id: UUID) throws -> S {
        guard enabled, permitted, !interrupted, let client = clients[id], client.binding.allowed(by: peers) else { throw audioFailure(L("Sharing stopped")) }
        if kind == .microphone && UIApplication.shared.applicationState != .active {
            throw audioFailure(L("Return to the iPad to resume sharing"))
        }
        let started = try session.start(stream(), for: id)
        reconcile()
        return started
    }

    private func stopStream() {
        guard let id = activeID else { return }
        clients.removeValue(forKey: id)?.wire.cancel()
        waitingSpeaker = nil
        session.stop(id)
    }
}

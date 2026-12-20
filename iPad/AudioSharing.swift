import AVFAudio
import Foundation
import Network
import UIKit

/// The two services share connection handling but never share grants, listeners or clients.
@MainActor final class AudioSharing {
    private let session: RemoteAudioSession
    private let kind: PeerAudioKind
    private let readVolume: () -> Float?
    private let setVolume: (Float) -> Void
    private var level: SpeakerLevel? { readVolume().flatMap(SpeakerLevel.init) }
    private var peers = [String: PairedPeer]()
    private let listeners: AudioListeners
    private var clients = [UUID: (binding: AudioListeners.Binding, wire: PeerAudioConnection)]()
    private var activeID: UUID? { session.client(for: kind) }
    private var notifications = [NSObjectProtocol]()
    private var permissionRequest = 0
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

    // Give the Mac time to discover the listener and finish selecting the output.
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
            endHandoff()
            reconcile()
        case UIApplication.didEnterBackgroundNotification:
            if kind == .speaker { beginHandoff() } else { reconcile() }
        case AVAudioSession.routeChangeNotification:
            guard let capture = session.stream(MicrophoneCapture.self), !capture.routeMatches else { return }
            disable(LocalizedStatus("Audio input changed. Turn sharing back on."))
        default:
            if kind == .microphone {
                disable(LocalizedStatus("Recording interrupted. Turn sharing back on."))
            } else if let player = session.stream(SpeakerPlayback.self) {
                if note.name == .AVAudioEngineConfigurationChange, (note.object as? AVAudioEngine) !== player.engine { return }
                stopStream()
                reconcile(message: LocalizedStatus("Playback interrupted. Start playback again from your Mac."))
            }
        }
    }

    func setEnabled(_ value: Bool) {
        permissionRequest += 1
        guard value, kind == .microphone else { enabled = value; reconcile(); return }
        let request = permissionRequest
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self, self.permissionRequest == request else { return }
                self.enabled = granted
                self.reconcile(message: granted ? nil : LocalizedStatus("Allow microphone access in Settings"))
            }
        }
    }

    private func disable(_ message: LocalizedStatus) {
        permissionRequest += 1
        enabled = false
        reconcile(message: message)
    }

    func update(peers: [PairedPeer]) {
        let allowed = peers.filter { kind == .microphone ? $0.microphoneShared == true : $0.platform == .mac && $0.speakerShared == true }
        self.peers = Dictionary(uniqueKeysWithValues: allowed.map { (MicrophoneProtocol.peerID($0), $0) })
        reconcile()
    }

    private func reconcile(message: LocalizedStatus? = nil) {
        let available = kind == .speaker || UIApplication.shared.applicationState == .active
        if kind == .speaker {
            SpeakerInvitations.shared.retainOnly(enabled ? Set(peers.keys) : [])
            if !enabled || peers.isEmpty || session.stream(SpeakerPlayback.self)?.hasPlayedAudio == true { endHandoff() }
        }
        for (id, client) in clients where !enabled || !client.binding.allowed(by: peers) || (!available && id != activeID) {
            if id == activeID { stopStream() }
            else { clients.removeValue(forKey: id)?.wire.cancel() }
        }
        if let message { status = message }
        else if kind == .microphone {
            status = !enabled ? LocalizedStatus("Sharing off") : running ? LocalizedStatus("Sharing built-in microphone") :
                !available ? LocalizedStatus("Return to the iPad to use it again") : peers.isEmpty ? LocalizedStatus("Allow microphone access for the receiving device") : LocalizedStatus("Waiting for a device to use the microphone")
        } else if let activeID, let peerID = clients[activeID]?.binding.peerID, let name = peers[peerID]?.name {
            status = session.stream(SpeakerPlayback.self)?.hasPlayedAudio == true ? LocalizedStatus("Playing audio from %@", name) :
                LocalizedStatus("Connected to %@. Waiting for audio.", name)
        } else {
            status = !enabled ? LocalizedStatus("Reception off") : peers.isEmpty ? LocalizedStatus("Grant this Mac access in Device Details") :
                LocalizedStatus("Waiting for audio from a Mac")
        }
        changed()
        listeners.update(enabled && available ? peers : [:], accept: { [weak self] connection, peer, binding in
            guard let self, self.clients.count < 8 else { connection.cancel(); return }
            self.accept(connection, peer: peer, binding: binding)
        }, failure: { [weak self] error in
            guard let self else { return }
            self.status = self.kind == .microphone ? LocalizedStatus("Could not start the microphone listener. %@", error.localizedDescription)
                : LocalizedStatus("Could not start the speaker listener. %@", error.localizedDescription)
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
                    let source = PeerMicrophone(id: "ipad.builtin", name: L("Built-in microphone"), sampleRate: 48000, channels: 1)
                    try wire.respond(["sources": [source]])
                case .stream(let source):
                    guard source == "ipad.builtin" else { throw audioFailure(L("Microphone unavailable or access denied")) }
                    let samples = try DispatchQueue.main.sync { try self?.start(MicrophoneCapture(), for: id).samples }
                    guard let samples else { return }
                    try wire.respond(MicrophoneFormat())
                    while true { try wire.send(Data([2]) + samples.next()) }
                case .play:
                    let decoder = request.fields["codec"] == "opus" ? SpeakerOpusDecoder() : nil
                    let timing: SpeakerProtocol.Timing = decoder != nil && binding.port != nil ? .directOpus : .standard
                    let (slots, initial) = try DispatchQueue.main.sync {
                        guard let self else { throw audioFailure(L("Sharing stopped")) }
                        let player = try self.start(SpeakerPlayback(timing: timing) { [weak self] in
                            guard let self, self.activeID == id else { return }
                            self.reconcile()
                        }, for: id)
                        return (player.slots, request.fields["volume"] == "1" ? self.level : nil)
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
                            problem = LocalizedStatus("Playback is falling behind. Start streaming again from your Mac.")
                            throw audioFailure(L("Remote playback buffer full"))
                        }
                        received += 1
                        let acknowledge = received % SpeakerProtocol.acknowledgementInterval == 0
                        let level: SpeakerLevel? = try DispatchQueue.main.sync {
                            guard let self, self.activeID == id, let player = self.session.stream(SpeakerPlayback.self) else {
                                throw audioFailure(L("Reception stopped"))
                            }
                            if let edit { self.setVolume(edit.scalar) }
                            try player.enqueue(pcm)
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
        guard enabled, let client = clients[id], client.binding.allowed(by: peers) else { throw audioFailure(L("Sharing stopped")) }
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
        session.stop(id)
    }
}

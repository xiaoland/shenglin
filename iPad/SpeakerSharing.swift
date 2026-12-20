import AVFAudio
import Foundation
import Network
import UIKit

@MainActor final class SpeakerSharing {
    private struct Client {
        let binding: AudioListeners.Binding
        let wire: PeerAudioConnection
    }

    private(set) var enabled = false
    private(set) var status = LocalizedStatus("Reception off")
    var changed: () -> Void = {}
    private let session: RemoteAudioSession
    private let readVolume: () -> Float?
    private let setVolume: (Float) -> Void
    private var level: SpeakerLevel? { readVolume().flatMap(SpeakerLevel.init) }

    private var peers = [String: PairedPeer]()
    private let listeners = AudioListeners(.speaker)
    private var clients = [UUID: Client]()
    private var player: SpeakerPlayback? { session.stream(SpeakerPlayback.self) }
    private var playingID: UUID? { session.client(for: .speaker) }
    private var retry: Task<Void, Never>?
    private var notifications = [NSObjectProtocol]()
    private var handoff: UIBackgroundTaskIdentifier = .invalid

    init(session: RemoteAudioSession, readVolume: @escaping () -> Float?, setVolume: @escaping (Float) -> Void) {
        self.session = session
        self.readVolume = readVolume
        self.setVolume = setVolume
        SpeakerInvitations.shared.onInvitation = { [weak self] in
            self?.beginHandoff()
            self?.reconcile()
        }
        let center = NotificationCenter.default
        notifications.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.endHandoff()
                self?.reconcile()
            }
        })
        notifications.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.beginHandoff() }
        })
        for event in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                      .AVAudioEngineConfigurationChange] {
            notifications.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let self, let player = self.player else { return }
                    if event == .AVAudioEngineConfigurationChange && (note.object as? AVAudioEngine) !== player.engine { return }
                    self.stopPlayback()
                    self.reconcile()
                    self.report(LocalizedStatus("Playback interrupted. Start playback again from your Mac."))
                }
            })
        }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        reconcile()
    }

    // Give the Mac time to discover the listener and finish selecting the output.
    // Once audio starts the playback session owns background execution.
    private func beginHandoff() {
        guard enabled, !peers.isEmpty, handoff == .invalid, player?.hasPlayedAudio != true,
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

    func update(peers: [PairedPeer]) {
        self.peers = Dictionary(uniqueKeysWithValues: peers.filter { $0.platform == .mac && $0.speakerShared == true }
            .map { (MicrophoneProtocol.peerID($0), $0) })
        reconcile()
    }

    private func reconcile() {
        SpeakerInvitations.shared.retainOnly(enabled ? Set(peers.keys) : [])
        if !enabled || peers.isEmpty || player?.hasPlayedAudio == true { endHandoff() }
        for (id, client) in clients where !enabled || !client.binding.allowed(by: peers) {
            if id == playingID { stopPlayback() }
            clients.removeValue(forKey: id)?.wire.cancel()
        }
        if let playingID, let peerID = clients[playingID]?.binding.peerID, let name = peers[peerID]?.name {
            report(player?.hasPlayedAudio == true ? LocalizedStatus("Playing audio from %@", name) :
                LocalizedStatus("Connected to %@. Waiting for audio.", name))
        } else {
            report(!enabled ? LocalizedStatus("Reception off") : peers.isEmpty ? LocalizedStatus("Grant this Mac access in Device Details") :
                LocalizedStatus("Waiting for audio from a Mac"))
        }
        listeners.update(enabled ? peers : [:], accept: { [weak self] connection, peer, binding in
            self?.accept(connection, peer: peer, binding: binding)
        }, failure: { [weak self] error in
            guard let self, self.retry == nil else { return }
            if self.playingID == nil {
                self.report(LocalizedStatus("Could not start the speaker listener. %@", error.localizedDescription))
            }
            // A defunct Bonjour connection can report failure after didBecomeActive.
            self.retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.retry = nil
                self?.reconcile()
            }
        })
    }

    private func report(_ message: LocalizedStatus) {
        status = message
        changed()
    }

    private func accept(_ connection: NWConnection, peer: PairedPeer, binding: AudioListeners.Binding) {
        let peerID = binding.peerID
        guard enabled, peers[peerID] != nil, clients.count < 8 else { connection.cancel(); return }
        let id = UUID(), wire = PeerAudioConnection(kind: .speaker)
        clients[id] = Client(binding: binding, wire: wire)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var playbackError: LocalizedStatus?
            defer {
                wire.cancel()
                let message = playbackError
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.playingID == id {
                        self.stopPlayback()
                        self.clients.removeValue(forKey: id)
                        self.reconcile()
                        if let message { self.report(message) }
                    } else {
                        self.clients.removeValue(forKey: id)
                    }
                }
            }
            do {
                try wire.accept(connection, peer: peer, direct: binding.port != nil)
                do {
                    guard let request = try JSONSerialization.jsonObject(with: wire.response()) as? [String: String],
                          let operation = request["operation"], operation == "probe" || operation == "play" else {
                        throw audioFailure(L("Unsupported speaker request"))
                    }
                    let decoder = operation == "play" && request["codec"] == "opus" ? SpeakerOpusDecoder() : nil
                    let (slots, initial): (DispatchSemaphore?, SpeakerLevel?) = try DispatchQueue.main.sync {
                        guard let self, self.enabled, self.clients[id] != nil, binding.allowed(by: self.peers) else {
                            throw audioFailure(L("Sharing stopped"))
                        }
                        if binding.port != nil {
                            SpeakerInvitations.shared.listen(request, from: connection.endpoint, peer: peerID)
                        }
                        guard operation == "play" else { return (nil, self.level) }
                        let timing: SpeakerProtocol.Timing = decoder != nil && binding.port != nil ? .directOpus : .standard
                        let player = try self.session.start(SpeakerPlayback(timing: timing) { [weak self] in
                            guard let self, self.playingID == id else { return }
                            self.reconcile()
                        }, for: id)
                        self.reconcile()
                        return (player.slots, request["volume"] == "1" ? self.level : nil)
                    }
                    guard let slots else {
                        try wire.respond(["available": true, "volume": initial != nil])
                        return
                    }
                    var response: [String: Any] = ["ready": true]
                    if let initial { response["volume"] = initial.value }
                    if decoder != nil { response["codec"] = "opus" }
                    try wire.respond(response)
                    var received = 0
                    while true {
                        let frame = try wire.next()
                        let boundary = received % SpeakerProtocol.acknowledgementInterval == 0
                        let edit = initial != nil && boundary ? try SpeakerProtocol.volumeCommand(from: frame) : nil
                        let audio = edit == nil ? frame : try wire.next()
                        let pcm = try decoder?.decode(audio) ?? SpeakerPlayback.uncompressed(audio)
                        guard slots.wait(timeout: .now() + 0.3) == .success else {
                            playbackError = LocalizedStatus("Playback is falling behind. Start streaming again from your Mac.")
                            throw audioFailure(L("Remote playback buffer full"))
                        }
                        received += 1
                        let acknowledge = received % SpeakerProtocol.acknowledgementInterval == 0
                        let level: SpeakerLevel? = try DispatchQueue.main.sync {
                            guard let self, self.playingID == id, let player = self.player else { throw audioFailure(L("Reception stopped")) }
                            if let edit { self.setVolume(edit.scalar) }
                            try player.enqueue(pcm)
                            return acknowledge && initial != nil ? self.level : nil
                        }
                        if acknowledge { try wire.send(SpeakerProtocol.receipt(level: level)) }
                    }
                } catch {
                    try? wire.respond(["error": String(error.localizedDescription.prefix(120))])
                }
            } catch { /* 未认证的连接直接关闭。 */ }
        }
    }

    private func stopPlayback() {
        guard let playingID else { return }
        clients[playingID]?.wire.cancel()
        session.stop(playingID)
    }

    deinit { notifications.forEach(NotificationCenter.default.removeObserver) }
}

@MainActor private final class SpeakerPlayback: RemoteAudioStream {
    static let kind = PeerAudioKind.speaker
    private var activated = false
    let engine = AVAudioEngine()
    let slots: DispatchSemaphore
    private let session = AVAudioSession.sharedInstance()
    private let node = AVAudioPlayerNode()
    private var packetsBeforeStart: Int
    private(set) var hasPlayedAudio = false
    private var onFirstAudio: (@MainActor () -> Void)?
    private nonisolated static let format = AVAudioFormat(standardFormatWithSampleRate: Double(SpeakerProtocol.sampleRate),
                                                         channels: AVAudioChannelCount(SpeakerProtocol.channels))!

    init(timing: SpeakerProtocol.Timing, onFirstAudio: @escaping @MainActor () -> Void) {
        packetsBeforeStart = timing.prebuffer
        slots = DispatchSemaphore(value: timing.prebuffer + SpeakerProtocol.acknowledgementInterval + 1)
        self.onFirstAudio = onFirstAudio
    }

    func start() throws {
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        activated = true
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: Self.format)
        try engine.start()
    }

    nonisolated static func uncompressed(_ frame: Data) throws -> AVAudioPCMBuffer {
        let pcm = try SpeakerProtocol.pcm(from: frame)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(SpeakerProtocol.packetFrames)),
              let channels = buffer.floatChannelData else { throw audioFailure(L("Could not allocate playback buffer")) }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            for frame in 0..<SpeakerProtocol.packetFrames {
                channels[0][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8, as: Float.self)
                channels[1][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8 + 4, as: Float.self)
            }
        }
        return buffer
    }

    func enqueue(_ buffer: AVAudioPCMBuffer) throws {
        guard let channels = buffer.floatChannelData else { throw audioFailure(L("Invalid speaker audio packet format")) }
        // Confirm playback only after a signal reaches the output.
        let containsSignal = onFirstAudio != nil && (0..<Int(buffer.frameLength)).contains {
            abs(channels[0][$0]) > 0.0001 || abs(channels[1][$0]) > 0.0001
        }
        // Idle packets keep control flowing before the Mac starts playing.
        // Counting those toward pre-roll can leave an empty queue at the first note.
        if onFirstAudio != nil && !containsSignal {
            slots.signal()
            return
        }
        let slots = slots
        let notify = onFirstAudio
        onFirstAudio = nil
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            slots.signal()
            guard let notify else { return }
            Task { @MainActor in
                guard let self else { return }
                self.hasPlayedAudio = true
                notify()
            }
        }
        if packetsBeforeStart > 0 {
            packetsBeforeStart -= 1
            if packetsBeforeStart == 0 { node.play() }
        }
    }

    func stop() {
        guard activated else { return }
        node.stop()
        engine.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}

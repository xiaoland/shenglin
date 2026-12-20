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

    private var peers = [String: PairedPeer]()
    private let listeners = AudioListeners(.speaker)
    private var clients = [UUID: Client]()
    private var player: SpeakerPlayback? { session.stream(SpeakerPlayback.self) }
    private var playingID: UUID? { session.client(for: .speaker) }
    private var notifications = [NSObjectProtocol]()

    init(session: RemoteAudioSession) {
        self.session = session
        let center = NotificationCenter.default
        for event in [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification] {
            notifications.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reconcile() }
            })
        }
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

    func update(peers: [PairedPeer]) {
        self.peers = Dictionary(uniqueKeysWithValues: peers.filter { $0.platform == .mac && $0.speakerShared == true }
            .map { (MicrophoneProtocol.peerID($0), $0) })
        reconcile()
    }

    private func reconcile() {
        let foreground = UIApplication.shared.applicationState == .active
        for (id, client) in clients where !enabled || !client.binding.allowed(by: peers) || (!foreground && id != playingID) {
            if id == playingID { stopPlayback() }
            clients.removeValue(forKey: id)?.wire.cancel()
        }
        if let playingID, let peerID = clients[playingID]?.binding.peerID, let name = peers[peerID]?.name {
            report(player?.hasPlayedAudio == true ? LocalizedStatus("Playing audio from %@", name) :
                LocalizedStatus("Connected to %@. Waiting for audio.", name))
        } else {
            report(!enabled ? LocalizedStatus("Reception off") : peers.isEmpty ? LocalizedStatus("Grant this Mac access in Device Details") :
                foreground ? LocalizedStatus("Keep Shenglin open until playback starts on your Mac.") : LocalizedStatus("Return to Shenglin to start a new stream"))
        }
        listeners.update(enabled && foreground ? peers : [:], accept: { [weak self] connection, peer, binding in
            self?.accept(connection, peer: peer, binding: binding)
        }, failure: { [weak self] error in
            self?.report(LocalizedStatus("Could not start the speaker listener. %@", error.localizedDescription))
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
                    let request = try JSONSerialization.jsonObject(with: wire.response()) as? [String: String]
                    if request?["operation"] == "probe" { try wire.respond(["available": true]); return }
                    guard request?["operation"] == "play" else { throw audioFailure(L("Unsupported speaker request")) }
                    let slots = try DispatchQueue.main.sync {
                        guard let self, self.enabled, self.clients[id] != nil, self.peers[peerID] != nil,
                              UIApplication.shared.applicationState == .active else { throw audioFailure(L("Return to Shenglin and enable reception")) }
                        let player = try self.session.start(SpeakerPlayback { [weak self] in
                            guard let self, self.playingID == id else { return }
                            self.reconcile()
                        }, for: id)
                        self.reconcile()
                        return player.slots
                    }
                    try wire.respond(["ready": true])
                    var received = 0
                    while true {
                        let pcm = try SpeakerProtocol.pcm(from: wire.next())
                        guard slots.wait(timeout: .now() + 0.3) == .success else {
                            playbackError = LocalizedStatus("Playback is falling behind. Start streaming again from your Mac.")
                            throw audioFailure(L("Remote playback buffer full"))
                        }
                        try DispatchQueue.main.sync {
                            guard let self, self.playingID == id, let player = self.player else { throw audioFailure(L("Reception stopped")) }
                            try player.enqueue(pcm)
                        }
                        received += 1
                        if received % SpeakerProtocol.acknowledgementInterval == 0 {
                            try wire.send(SpeakerProtocol.acknowledgement)
                        }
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
    let slots = DispatchSemaphore(value: 8)
    private let session = AVAudioSession.sharedInstance()
    private let node = AVAudioPlayerNode()
    private var packetsBeforeStart = 3
    private(set) var hasPlayedAudio = false
    private var onFirstAudio: (@MainActor () -> Void)?
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(SpeakerProtocol.sampleRate),
                                       channels: AVAudioChannelCount(SpeakerProtocol.channels))!

    init(onFirstAudio: @escaping @MainActor () -> Void) {
        self.onFirstAudio = onFirstAudio
    }

    func start() throws {
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        activated = true
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    func enqueue(_ pcm: Data) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(SpeakerProtocol.packetFrames)),
              let channels = buffer.floatChannelData else { throw audioFailure(L("Could not allocate playback buffer")) }
        buffer.frameLength = buffer.frameCapacity
        // The sender fills idle time with silence. Confirm playback only after a signal reaches the output.
        var containsSignal = false
        pcm.withUnsafeBytes { bytes in
            for frame in 0..<SpeakerProtocol.packetFrames {
                channels[0][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8, as: Float.self)
                channels[1][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8 + 4, as: Float.self)
                if onFirstAudio != nil && (abs(channels[0][frame]) > 0.0001 || abs(channels[1][frame]) > 0.0001) {
                    containsSignal = true
                }
            }
        }
        let slots = slots
        let notify = containsSignal ? onFirstAudio : nil
        if containsSignal { onFirstAudio = nil }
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

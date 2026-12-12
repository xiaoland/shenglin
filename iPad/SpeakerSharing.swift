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
    private(set) var status = "接收已关闭"
    var changed: () -> Void = {}
    var beforePlayback: () throws -> Void = {}
    var sessionRouteChanged: () -> Void = {}
    var playing: Bool { player != nil }

    private var peers = [String: PairedPeer]()
    private let listeners = AudioListeners(.speaker)
    private var clients = [UUID: Client]()
    private var player: SpeakerPlayback?
    private var playingID: UUID?
    private var notifications = [NSObjectProtocol]()

    init() {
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
                    self.report("播放已被系统中断，请从 Mac 重新投放")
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
            report("正在播放来自 \(name) 的音频")
        } else {
            report(!enabled ? "接收已关闭" : peers.isEmpty ? "请在设备详情中授权 Mac" :
                foreground ? "等待 Mac 投放" : "回到声邻后可开始新的投放")
        }
        listeners.update(enabled && foreground ? peers : [:], accept: { [weak self] connection, peer, binding in
            self?.accept(connection, peer: peer, binding: binding)
        }, failure: { [weak self] error in
            self?.report("扬声器监听失败。\(error.localizedDescription)")
        })
    }

    private func report(_ message: String) {
        status = message
        changed()
    }

    private func accept(_ connection: NWConnection, peer: PairedPeer, binding: AudioListeners.Binding) {
        let peerID = binding.peerID
        guard enabled, peers[peerID] != nil, clients.count < 8 else { connection.cancel(); return }
        let id = UUID(), wire = PeerAudioConnection(kind: .speaker)
        clients[id] = Client(binding: binding, wire: wire)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var playbackError: String?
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
                    guard request?["operation"] == "play" else { throw audioFailure("不支持的扬声器请求") }
                    let slots = try DispatchQueue.main.sync {
                        guard let self, self.enabled, self.clients[id] != nil, self.peers[peerID] != nil,
                              UIApplication.shared.applicationState == .active else { throw audioFailure("请回到声邻并开启接收") }
                        guard !self.playing else { throw audioFailure("另一台 Mac 正在投放") }
                        try self.beforePlayback()
                        let player = try SpeakerPlayback()
                        self.player = player
                        self.playingID = id
                        self.sessionRouteChanged()
                        self.reconcile()
                        return player.slots
                    }
                    try wire.respond(["ready": true])
                    var received = 0
                    while true {
                        let pcm = try SpeakerProtocol.pcm(from: wire.next())
                        guard slots.wait(timeout: .now() + 0.3) == .success else {
                            playbackError = "播放跟不上接收速度，请从 Mac 重新投放"
                            throw audioFailure("远端播放缓冲已满")
                        }
                        try DispatchQueue.main.sync {
                            guard let self, self.playingID == id, let player = self.player else { throw audioFailure("接收已停止") }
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
        if let playingID { clients[playingID]?.wire.cancel() }
        playingID = nil
        if let player {
            self.player = nil
            player.stop()
            sessionRouteChanged()
        }
    }

    deinit { notifications.forEach(NotificationCenter.default.removeObserver) }
}

@MainActor private final class SpeakerPlayback {
    let engine = AVAudioEngine()
    let slots = DispatchSemaphore(value: 8)
    private let session = AVAudioSession.sharedInstance()
    private let node = AVAudioPlayerNode()
    private var packetsBeforeStart = 3
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(SpeakerProtocol.sampleRate),
                                       channels: AVAudioChannelCount(SpeakerProtocol.channels))!

    init() throws {
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        do {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
        } catch { stop(); throw error }
    }

    func enqueue(_ pcm: Data) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(SpeakerProtocol.packetFrames)),
              let channels = buffer.floatChannelData else { throw audioFailure("无法分配播放缓冲") }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            for frame in 0..<SpeakerProtocol.packetFrames {
                channels[0][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8, as: Float.self)
                channels[1][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8 + 4, as: Float.self)
            }
        }
        let slots = slots
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in slots.signal() }
        if packetsBeforeStart > 0 {
            packetsBeforeStart -= 1
            if packetsBeforeStart == 0 { node.play() }
        }
    }

    func stop() {
        node.stop()
        engine.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}

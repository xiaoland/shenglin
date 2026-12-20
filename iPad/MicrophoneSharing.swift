import AVFAudio
import Foundation
import Network
import UIKit

@MainActor final class MicrophoneSharing {
    private(set) var enabled = false
    private(set) var status = LocalizedStatus("Sharing off")
    var capturing: Bool { capture != nil }
    var changed: () -> Void = {}
    private let session: RemoteAudioSession
    private var peers = [String: PairedPeer]()
    private let listeners = AudioListeners(.microphone)
    private struct Client { let binding: AudioListeners.Binding; let wire: PeerAudioConnection }
    private var clients = [UUID: Client]()
    private var capture: MicrophoneCapture? { session.stream(MicrophoneCapture.self) }
    private var captureID: UUID? { session.client(for: .microphone) }
    private var notifications = [NSObjectProtocol]()
    private var permissionRequest = 0

    init(session: RemoteAudioSession) {
        self.session = session
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reconcile() }
            })
        }
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stopCapture(message: LocalizedStatus("Recording interrupted. Turn sharing back on.")); self?.disableAfterInterruption() }
            })
        }
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let capture = self.capture, !capture.routeMatches else { return }
                self.stopCapture(message: LocalizedStatus("Audio input changed. Turn sharing back on."))
                self.disableAfterInterruption()
            }
        })
    }

    func setEnabled(_ value: Bool) {
        permissionRequest += 1
        let request = permissionRequest
        guard value else { enabled = false; stopCapture(); return }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self, self.permissionRequest == request else { return }
                self.enabled = granted
                self.reconcile()
                if !granted { self.status = LocalizedStatus("Allow microphone access in Settings"); self.changed() }
            }
        }
    }

    func update(peers: [PairedPeer]) {
        self.peers = Dictionary(uniqueKeysWithValues: peers.filter { $0.microphoneShared == true }.map { (MicrophoneProtocol.peerID($0), $0) })
        reconcile()
    }

    private func disableAfterInterruption() {
        guard enabled else { return }
        enabled = false
        let message = status
        reconcile()
        status = message; changed()
    }

    private func reconcile() {
        let foreground = UIApplication.shared.applicationState == .active
        for (id, client) in clients where !enabled || !client.binding.allowed(by: peers) || (!foreground && id != captureID) {
            if id == captureID { stopCapture(); return }
            clients.removeValue(forKey: id)?.wire.cancel()
        }
        let available = enabled && (foreground || capturing)
        status = !enabled ? LocalizedStatus("Sharing off") : capturing ? LocalizedStatus("Sharing built-in microphone") :
            !available ? LocalizedStatus("Return to the iPad to use it again") : peers.isEmpty ? LocalizedStatus("Allow microphone access for the receiving device") : LocalizedStatus("Waiting for a device to use the microphone")
        changed()
        listeners.update(enabled && foreground ? peers : [:], accept: { [weak self] connection, peer, binding in
            self?.accept(connection, peer: peer, binding: binding)
        }, failure: { [weak self] error in
            self?.status = LocalizedStatus("Could not start the microphone listener. %@", error.localizedDescription)
            self?.changed()
        })
    }

    private func accept(_ connection: NWConnection, peer: PairedPeer, binding: AudioListeners.Binding) {
        let peerID = binding.peerID
        guard enabled, peers[peerID] != nil, clients.count < 8 else { connection.cancel(); return }
        let id = UUID(), wire = PeerAudioConnection()
        clients[id] = Client(binding: binding, wire: wire)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                wire.cancel()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.clients.removeValue(forKey: id)
                    if self.captureID == id { self.stopCapture() }
                }
            }
            do {
                try wire.accept(connection, peer: peer, direct: binding.port != nil)
                let request = try JSONSerialization.jsonObject(with: wire.response()) as? [String: String]
                do {
                    switch request?["operation"] {
                    case "probe": try wire.respond(["available": true])
                    case "list":
                        try wire.respond(["sources": [["id": "ipad.builtin", "name": L("Built-in microphone"), "sampleRate": 48000, "channels": 1]]])
                    case "stream":
                        guard request?["sourceID"] == "ipad.builtin" else { throw MicrophoneProtocol.failure(L("Microphone unavailable or access denied")) }
                        let samples: AudioPacketBuffer = try DispatchQueue.main.sync {
                            guard let self, self.enabled, self.clients[id] != nil, self.peers[peerID] != nil else { throw MicrophoneProtocol.failure(L("Sharing stopped")) }
                            guard UIApplication.shared.applicationState == .active else { throw MicrophoneProtocol.failure(L("Return to the iPad to resume sharing")) }
                            let capture = try self.session.start(MicrophoneCapture(), for: id)
                            self.reconcile()
                            return capture.samples
                        }
                        try wire.respond(["sampleRate": 48000, "channels": 1, "encoding": "f32le", "packetFrames": 960])
                        while true { try wire.send(Data([2]) + samples.next()) }
                    default: throw MicrophoneProtocol.failure(L("Unsupported microphone request"))
                    }
                } catch {
                    try wire.respond(["error": String(error.localizedDescription.prefix(120))])
                }
            } catch { /* Unauthenticated clients and closed connections receive no detail. */ }
        }
    }

    private func stopCapture(message: LocalizedStatus? = nil) {
        if let id = captureID {
            clients[id]?.wire.cancel()
            session.stop(id)
        }
        reconcile()
        if let message { status = message; changed() }
    }
}

@MainActor private final class MicrophoneCapture: RemoteAudioStream {
    static let kind = PeerAudioKind.microphone
    let samples = AudioPacketBuffer()
    private let engine = AVAudioEngine()
    private let session = AVAudioSession.sharedInstance()
    private var tapped = false
    private var activated = false
    private var inputUID: String?
    var routeMatches: Bool { session.currentRoute.inputs.count == 1 && session.currentRoute.inputs.first?.uid == inputUID }

    func start() throws {
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
        try session.setPreferredSampleRate(48000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true); activated = true
        guard let builtin = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { throw MicrophoneProtocol.failure(L("Built-in microphone unavailable")) }
        try session.setPreferredInput(builtin); inputUID = builtin.uid
        guard routeMatches else { throw MicrophoneProtocol.failure(L("Could not select the built-in microphone")) }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: outputFormat) else { throw MicrophoneProtocol.failure(L("Unsupported microphone format")) }
        let samples = samples
        input.installTap(onBus: 0, bufferSize: 960, format: format) { buffer, _ in
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 48000 / format.sampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { samples.close(); return }
            var supplied = false, error: NSError?
            let result = converter.convert(to: output, error: &error) { _, status in
                guard !supplied else { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return buffer
            }
            guard result != .error, let values = output.floatChannelData?[0] else { samples.close(error ?? MicrophoneProtocol.failure(L("Audio conversion failed"))); return }
            samples.append(Data(bytes: values, count: Int(output.frameLength) * MemoryLayout<Float>.size))
        }
        tapped = true
        try engine.start()
    }
    func stop() {
        samples.close(); engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if activated {
            do { try session.setActive(false, options: .notifyOthersOnDeactivation) }
            catch { NSLog("Microphone session release: %@", error.localizedDescription) }
            activated = false
        }
    }
}

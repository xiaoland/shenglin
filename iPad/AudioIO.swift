import AVFAudio
import Foundation

@MainActor final class MicrophoneCapture: RemoteAudioStream {
    static let kind = PeerAudioKind.microphone
    let samples = AudioPacketBuffer()
    private let engine = AVAudioEngine()
    private let session = AVAudioSession.sharedInstance()
    private var tapped = false
    private var activated = false
    static let builtInID = "ipad.builtin"
    private let sourceID: String
    init(sourceID: String) { self.sourceID = sourceID }
    private static func id(_ port: AVAudioSessionPortDescription) -> String {
        port.portType == .builtInMic ? builtInID : "ipad.port." + port.uid
    }
    static func inputs() -> [PeerMicrophone] {
        let ports = AVAudioSession.sharedInstance().availableInputs ?? []
        return ports.map { port in
            PeerMicrophone(id: id(port), name: port.portType == .builtInMic ? L("Built-in microphone") : port.portName,
                           sampleRate: 48000, channels: 1)
        }
    }

    private var inputUID: String?
    var routeMatches: Bool { session.currentRoute.inputs.count == 1 && session.currentRoute.inputs.first?.uid == inputUID }

    func start() throws {
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
        try session.setPreferredSampleRate(48000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true); activated = true
        guard let port = session.availableInputs?.first(where: { Self.id($0) == sourceID }) else {
            throw MicrophoneProtocol.failure(L("Microphone unavailable or access denied"))
        }
        try session.setPreferredInput(port)
        inputUID = port.uid
        guard routeMatches else { throw MicrophoneProtocol.failure(L("Could not select the microphone")) }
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

@MainActor final class SpeakerPlayback: RemoteAudioStream {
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
                                                         channels: AVAudioChannelCount(SpeakerProtocol.channels))

    init(timing: SpeakerProtocol.Timing, onFirstAudio: @escaping @MainActor () -> Void) {
        packetsBeforeStart = timing.prebuffer
        slots = DispatchSemaphore(value: timing.prebuffer + SpeakerProtocol.acknowledgementInterval + 1)
        self.onFirstAudio = onFirstAudio
    }

    func start() throws {
        guard let format = Self.format else { throw audioFailure(L("Could not create playback format")) }
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        activated = true
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    nonisolated static func uncompressed(_ frame: Data) throws -> AVAudioPCMBuffer {
        let pcm = try PeerAudioKind.speaker.pcm(from: frame)
        guard let format, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(SpeakerProtocol.packetFrames)),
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

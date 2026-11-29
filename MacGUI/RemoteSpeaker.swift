import AVFAudio
import CoreAudio
import Foundation
import Network

/// Owns the tap on the main actor; networking and conversion never run on the HAL callback.
@MainActor final class RemoteSpeaker {
    private var wire: PeerAudioConnection?
    private var capture: AnyObject?
    private(set) var peerID: String?
    var changed: (String, Bool) -> Void = { _, _ in }
    var routingChanged: () -> Void = {}
    var routing: Bool { capture != nil }

    func start(peer: PairedPeer, id: String) {
        guard wire == nil else { return }
        guard #available(macOS 14.2, *) else { changed("远程扬声器需要 macOS 14.2 或更新版本", false); return }
        let wire = PeerAudioConnection(kind: .speaker)
        self.wire = wire
        peerID = id
        changed("正在连接 \(peer.name)…", true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try wire.connect(peer: peer)
                try wire.request(["operation": "play"])
                let response = try JSONSerialization.jsonObject(with: wire.response()) as? [String: Bool]
                guard response?["ready"] == true else { throw audioFailure("对端未确认可以播放") }
                let packets = try DispatchQueue.main.sync {
                    guard let self, self.wire === wire else { throw audioFailure("投放已停止") }
                    // Remove the other muting tap before starting this one.
                    let tap = try SpeakerCapture()
                    self.capture = tap
                    self.routingChanged()
                    try tap.start()
                    return tap.packets
                }
                var sent = 0
                while true {
                    try wire.send(Data([2]) + packets.next())
                    sent += 1
                    if sent % SpeakerProtocol.acknowledgementInterval == 0 {
                        guard try wire.next(timeout: 1) == SpeakerProtocol.acknowledgement else {
                            throw audioFailure("对端播放回执无效")
                        }
                        if sent == SpeakerProtocol.acknowledgementInterval {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.wire === wire else { return }
                                self.changed("正在向 \(peer.name) 播放", true)
                            }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.wire === wire else { return }
                    let problem: String
                    if error is NWError {
                        problem = self.routing ? "与接收设备的连接已中断" : "请检查两台设备的网络连接和声邻的局域网权限"
                    } else {
                        problem = error.localizedDescription
                    }
                    self.stop(message: "投放已结束。\(problem)")
                }
            }
        }
    }

    func stop(message: String = "Mac 本地播放") {
        guard let wire else { return }
        self.wire = nil
        peerID = nil
        if #available(macOS 14.2, *), let tap = capture as? SpeakerCapture { tap.stop() }
        capture = nil
        routingChanged()
        wire.cancel()
        changed(message, false)
    }
}

@available(macOS 14.2, *)
final class SpeakerCapture {
    let packets: SpeakerPackets
    private let samples: AudioPacketBuffer
    private var tap: AudioObjectID = 0
    private var aggregate: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var running = false

    init() throws {
        var pid = getpid()
        var process = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = outputAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let found = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process) == noErr && process != 0
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: found ? [process] : [])
        description.name = "声邻远程扬声器"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var id = AudioObjectID(0)
        try outputCheck(AudioHardwareCreateProcessTap(description, &id), "创建系统音频 Tap（请检查系统音频录制授权）")
        do {
            var stream = AudioStreamBasicDescription()
            address = outputAddress(kAudioTapPropertyFormat)
            size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try outputCheck(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &stream), "读取系统音频格式")
            let packets = try SpeakerPackets(stream: stream)
            self.packets = packets
            samples = packets.samples
            tap = id
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "声邻远程扬声器（临时）",
                kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                   kAudioSubTapDriftCompensationKey: true]]]
            try outputCheck(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), "创建系统音频采集设备")
            let samples = samples
            try outputCheck(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil) { _, input, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard buffers.count == 1, buffers[0].mNumberChannels == 2,
                      let data = buffers[0].mData else { return }
                let size = Int(buffers[0].mDataByteSize)
                if size > 0 && size % 8 == 0 { samples.append(Data(bytes: data, count: size)) }
            }, "创建系统音频采集回调")
        } catch {
            if let io { AudioDeviceDestroyIOProcID(aggregate, io) }
            if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
            AudioHardwareDestroyProcessTap(id)
            io = nil
            aggregate = 0
            tap = 0
            throw error
        }
    }

    func start() throws {
        try outputCheck(AudioDeviceStart(aggregate, io), "启动系统音频采集")
        running = true
    }

    func stop() {
        if running { AudioDeviceStop(aggregate, io) }
        if let io { AudioDeviceDestroyIOProcID(aggregate, io) }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        io = nil
        aggregate = 0
        tap = 0
        running = false
        samples.close()
    }

    deinit { stop() }
}

final class SpeakerPackets {
    let samples: AudioPacketBuffer
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private let converter: AVAudioConverter
    private var pending = Data()

    init(stream: AudioStreamBasicDescription) throws {
        let rate = stream.mSampleRate
        let frames = rate / 50
        guard stream.mFormatID == kAudioFormatLinearPCM, stream.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              stream.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
              stream.mChannelsPerFrame == 2, stream.mBitsPerChannel == 32, stream.mBytesPerFrame == 8,
              rate.isFinite, (8000...192000).contains(rate), frames.rounded() == frames,
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(SpeakerProtocol.sampleRate),
                                         channels: AVAudioChannelCount(SpeakerProtocol.channels), interleaved: true),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(SpeakerProtocol.packetFrames + 64)),
              let converter = AVAudioConverter(from: source, to: target) else {
            throw audioFailure("暂不支持此系统音频格式")
        }
        self.input = input
        self.output = output
        self.converter = converter
        converter.primeMethod = .none
        samples = AudioPacketBuffer(packetBytes: Int(frames) * 8, subject: "系统音频")
    }

    func next() throws -> Data {
        while pending.count < SpeakerProtocol.packetBytes {
            let pcm = try samples.next()
            if input.format.sampleRate == output.format.sampleRate { return pcm }
            input.frameLength = input.frameCapacity
            pcm.copyBytes(to: input.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: UInt8.self),
                          count: pcm.count)
            var supplied = false
            var error: NSError?
            let result = converter.convert(to: output, error: &error) { [input] _, status in
                status.pointee = supplied ? .noDataNow : .haveData
                if supplied { return nil }
                supplied = true
                return input
            }
            guard result != .error, let bytes = output.audioBufferList.pointee.mBuffers.mData else {
                throw error ?? audioFailure("系统音频转换失败")
            }
            pending.append(Data(bytes: bytes, count: Int(output.frameLength) * 8))
        }
        let packet = Data(pending.prefix(SpeakerProtocol.packetBytes))
        pending.removeFirst(SpeakerProtocol.packetBytes)
        return packet
    }
}

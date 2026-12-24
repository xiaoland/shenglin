#!/bin/sh
# Run the sample layout and queue checks offline. Passing UIDs also exercises real capture.
set -eu
if [ "$#" -gt 2 ]; then
    echo "用法：$0 [物理麦克风 UID [第二物理麦克风 UID]]" >&2
    exit 2
fi
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/stubs.swift" <<'SWIFT'
import CoreAudio
import Foundation

enum PairingError: Error { case invalidMessage }
func audioFailure(_ message: String) -> Error { MicrophoneProtocol.failure(message) }
enum MicrophoneProtocol { static func failure(_ message: String) -> NSError { NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) } }
enum MicrophoneGain { static func apply(_ pcm: Data, gain: Float) -> Data { pcm } }
struct RemoteMicrophoneSource: Hashable { let peerID: String; let sourceID: String }
final class RemoteMicrophoneCapture {
    var error: String? { nil }
    init(source: RemoteMicrophoneSource, receive: @escaping (Data) throws -> Void) {
        preconditionFailure("本机采集回归不应启动远端输入")
    }
    func stop() {}
}

struct DedicatedMicrophone: Equatable {
    let bundle: String
    let name: String
    let uid: String
    let selector: String
    let outputSampleRate: Int
    let outputChannels: Int
    var sourceUID: String? { nil }
    var remoteSource: RemoteMicrophoneSource? { nil }
    var inputGain: Float = 1
    var deviceName: String { name }
}
enum DedicatedInputPolicy {
    static func mutedPIDs(_ inputs: [pid_t: Set<AudioObjectID>], mutedDevices: Set<AudioObjectID>) -> Set<pid_t> {
        []
    }
}
final class AudioForensics {
    static let shared = AudioForensics()
    private let lock = NSLock()
    private var frames = [String: Int64]()
    private(set) var lastSamples = [Float]()
    func event(_ selector: String, _ event: String, _ values: [String: Any] = [:]) {}
    func recordSource(_ selector: String, sampleRate: Int, channels: Int, hostTime: UInt64,
                      sampleTime: Int64, pcm: Data) {
        let samples = pcm.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) }
        }
        lock.lock()
        frames[selector, default: 0] += Int64(samples.count / channels)
        if selector == "layout" { lastSamples = samples }
        lock.unlock()
    }
    func frameCount(_ selector: String) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return frames[selector, default: 0]
    }
}
SWIFT
cat "$repo/Mac/VirtualMicrophone.swift" > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'

extension VirtualMicrophone {
    static func verifySharing() throws {
        let packets = AudioPacketBuffer()
        let source = VirtualMicrophone(.physical("usb", rate: 48000, channels: 1), packets: packets)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
        buffer.frameLength = 960
        source.pendingFrameLimit = 960
        for i in 0..<960 {
            buffer.floatChannelData![0][i] = 0.75
            buffer.floatChannelData![1][i] = -0.25
        }
        source.forward(buffer, when: AVAudioTime(sampleTime: 0, atRate: 48000), converter: nil, target: format)
        let packet = try packets.next()
        precondition(packet.count == 3840 && packet.withUnsafeBytes { $0.bindMemory(to: Float.self).allSatisfy { $0 == 0.25 } })
    }

    static func verifySampleLayout() {
        for tag in [kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_Quadraphonic] {
            let layout = AVAudioChannelLayout(layoutTag: tag)!
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       interleaved: false, channelLayout: layout)
            let inputs = Int(format.channelCount)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            buffer.frameLength = 3
            for outputs in [1, 2] {
                let capture = VirtualMicrophone(.systemDefault(rate: 48000, channels: outputs))
                capture.pendingFrameLimit = 512
                capture.history = ["layout"]
                let before = AudioForensics.shared.frameCount("layout")
                let channels = buffer.floatChannelData!
                for c in 0..<inputs {
                    channels[c][0] = Float(c)
                    channels[c][1] = -0.5
                    channels[c][2] = 1 - Float(c)
                }
                // The next capture can overwrite these buffers before the queued push runs.
                let release = DispatchSemaphore(value: 0)
                capture.queue.async { release.wait() }
                capture.forward(buffer, when: AVAudioTime(hostTime: 1), converter: nil, target: format)
                channels[0][0] = -1
                release.signal()
                capture.queue.sync {}
                let expected: [Float]
                if outputs == 1 {
                    expected = inputs == 1 ? [0, -0.5, 1] : [0.5, -0.5, 0.5]
                } else {
                    expected = inputs == 1 ? [0, 0, -0.5, -0.5, 1, 1] : [0, 1, -0.5, -0.5, 1, 0]
                }
                precondition(AudioForensics.shared.frameCount("layout") == before + 3)
                precondition(AudioForensics.shared.lastSamples == expected, "声道转换必须按有效帧交错并独立持有样本")
            }
        }
    }

    static func verifyQueueBudget() {
        let capture = VirtualMicrophone(.systemDefault(rate: 48000, channels: 1))
        capture.pendingFrameLimit = 14400
        capture.history = ["queue-budget"]
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                   channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        buffer.frameLength = 512
        buffer.floatChannelData![0].initialize(repeating: 0, count: 512)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        capture.queue.async { entered.signal(); release.wait() }
        entered.wait()
        // A blocked driver must not shrink the old 300 ms tolerance to three 512-frame callbacks.
        for _ in 0..<28 {
            capture.forward(buffer, when: AVAudioTime(hostTime: mach_absolute_time()),
                            converter: nil, target: format)
        }
        precondition(capture.diagnostics().busyDroppedFrames == 0, "小回调不能缩短既有缓冲时间窗")
        capture.forward(buffer, when: AVAudioTime(hostTime: mach_absolute_time()),
                        converter: nil, target: format)
        precondition(capture.diagnostics().busyDroppedFrames == 512, "缓冲达到时间上限后必须丢弃而非无限增长")
        release.signal()
        capture.queue.sync {}
        precondition(AudioForensics.shared.frameCount("queue-budget") == 28 * 512,
                     "恢复后的队列必须转发所有预算内音频")
        precondition(OSAtomicAdd64Barrier(0, capture.counters.advanced(by: Counter.queued)) == 0,
                     "转发或丢弃音频后必须归还全部预算")
        // An unusable PCM result must return its nonzero reservation as well.
        let integerFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000,
                                          channels: 1, interleaved: false)!
        let unusable = AVAudioPCMBuffer(pcmFormat: integerFormat, frameCapacity: 512)!
        unusable.frameLength = 512
        capture.forward(unusable, when: AVAudioTime(hostTime: mach_absolute_time()),
                        converter: nil, target: format)
        precondition(capture.diagnostics().conversionDroppedFrames == 512)
        precondition(OSAtomicAdd64Barrier(0, capture.counters.advanced(by: Counter.queued)) == 0,
                     "转换失败必须归还源帧预算")
    }

    static func verifyCaptureFormat(uids: [String]) throws {
        let primary = uids[0]
        let captures = [VirtualMicrophone(.physical(primary, rate: 48000, channels: 1)),
                        VirtualMicrophone(.physical(primary, rate: 44100, channels: 2))] +
            uids.dropFirst().map { VirtualMicrophone(.physical($0, rate: 48000, channels: 1)) }
        defer { for capture in captures { capture.suspend() } }
        for (index, capture) in captures.enumerated() {
            capture.history = ["test-\(index)"]
            do {
                try capture.start(device: AudioObjectID.max)
                fatalError("无效设备不得启动成功")
            } catch {
                precondition(capture.inputUnit == nil && capture.inputBuffer == nil &&
                    capture.converter == nil && capture.targetFormat == nil && capture.pendingFrameLimit == 0,
                    "启动失败后必须释放捕获资源与预算")
            }
        }
        // Fail after format, callback, and buffer setup, then reuse that same instance below.
        let failedCapture = captures[0]
        failedCapture.destinations = [.init(selector: "test-0", gain: 1, device: AudioObjectID.max)]
        do {
            try failedCapture.start(device: deviceID(uid: primary)!)
            fatalError("无效目的设备不得启动成功")
        } catch {
            precondition(failedCapture.inputUnit == nil && failedCapture.inputBuffer == nil &&
                failedCapture.converter == nil && failedCapture.targetFormat == nil && failedCapture.pendingFrameLimit == 0,
                "初始化后的启动失败必须释放全部捕获资源")
        }
        failedCapture.destinations = []
        for round in 1...2 {
            for capture in captures {
                guard case .physical(let uid, _, _) = capture.input, let device = deviceID(uid: uid) else {
                    fatalError("物理麦克风不存在")
                }
                precondition(!capture.isNearbyDevice(device), "测试必须使用物理麦克风")
                try capture.start(device: device)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            for second in 1...5 {
                let before = captures.map { $0.diagnostics().tappedFrames }
                let forwarded = captures.indices.map { AudioForensics.shared.frameCount("test-\($0)") }
                RunLoop.current.run(until: Date().addingTimeInterval(1))
                for (index, capture) in captures.enumerated() {
                    let diagnostics = capture.diagnostics()
                    precondition(capture.isCapturing, "采集意外停止")
                    var actualDevice = AudioObjectID(kAudioObjectUnknown)
                    var size = UInt32(MemoryLayout<AudioObjectID>.size)
                    let status = AudioUnitGetProperty(capture.inputUnit!, kAudioOutputUnitProperty_CurrentDevice,
                        kAudioUnitScope_Global, 0, &actualDevice, &size)
                    precondition(status == noErr && actualDevice == capture.sourceDeviceID,
                                 "捕获必须保持绑定所选物理麦克风")
                    let incoming = diagnostics.tappedFrames - before[index]
                    let outgoing = AudioForensics.shared.frameCount("test-\(index)") - forwarded[index]
                    let sourceRate = diagnostics.sourceSampleRate!
                    precondition(Double(incoming) > sourceRate * 0.8 && Double(incoming) < sourceRate * 1.2,
                                 "物理采集必须逐秒持续供音")
                    precondition(Double(outgoing) > Double(capture.outputSampleRate) * 0.8 &&
                                 Double(outgoing) < Double(capture.outputSampleRate) * 1.2,
                                 "转换后的输出必须逐秒持续供音")
                    precondition(diagnostics.pushFailedFrames == 0 && diagnostics.conversionDroppedFrames == 0,
                                 "采集与转换不能丢失音频")
                    print("第 \(round) 轮第 \(second) 秒，源 \(actualDevice)：\(sourceRate) Hz 收到 \(incoming) 帧 → \(capture.outputSampleRate) Hz 输出 \(outgoing) 帧")
                }
            }
            for capture in captures {
                capture.suspend()
                precondition(capture.inputUnit == nil && capture.inputBuffer == nil && capture.pendingFrameLimit == 0,
                             "停止后必须释放捕获资源与预算")
                precondition(OSAtomicAdd64Barrier(0, capture.counters.advanced(by: Counter.queued)) == 0,
                             "停止后必须排空队列并归还全部预算")
            }
        }
    }
}
try VirtualMicrophone.verifySharing()
VirtualMicrophone.verifySampleLayout()
VirtualMicrophone.verifyQueueBudget()
print("通过：声道布局、样本独立性与采集队列预算。")
if CommandLine.arguments.count > 1 {
    try VirtualMicrophone.verifyCaptureFormat(uids: Array(CommandLine.arguments.dropFirst()))
}
SWIFT
xcrun swiftc "$repo/Shared/Localization.swift" "$repo/Shared/AudioPacketBuffer.swift" "$repo/Mac/AudioProperties.swift" "$work/stubs.swift" "$work/main.swift" -o "$work/capture-format"
"$work/capture-format" "$@"

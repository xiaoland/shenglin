#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 - "$repo" "$work" <<'PY'
from pathlib import Path
import sys
root,work=map(Path,sys.argv[1:]);source=(root/'scripts/test-mac-capture-format.sh').read_text()
stubs=source.split('cat > "$work/stubs.swift" <<\'SWIFT\'\n',1)[1].split('\nSWIFT',1)[0]
p=(root/'Shared/Protocol.swift').read_text();gain=p[p.index('public enum MicrophoneGain {'):p.index('public enum DedicatedInputPolicy {')]
stubs=stubs.replace('enum MicrophoneGain { static func apply(_ pcm: Data, gain: Float) -> Data { pcm } }',gain)
stubs=stubs.replace('        lock.lock()\n        frames[selector', '        delivered[selector] = samples\n        lock.lock()\n        frames[selector')
(work/'stubs.swift').write_text(stubs)
(work/'main.swift').write_text((root/'Mac/VirtualMicrophone.swift').read_text())
PY
cat >> "$work/main.swift" <<'SWIFT'

var delivered = [String: [Float]]()
var writes = [AudioObjectID: Data]()
var chunks = [Data]()
var publications = [Data]()
var muteUpdates = 0
var failing: AudioObjectID?
func AudioObjectGetPropertyData(_ object: AudioObjectID,
    _ address: UnsafePointer<AudioObjectPropertyAddress>, _ qualifierSize: UInt32,
    _ qualifier: UnsafeRawPointer?, _ size: UnsafeMutablePointer<UInt32>, _ value: UnsafeMutableRawPointer) -> OSStatus {
    let plugin = address.pointee.mSelector == kAudioHardwarePropertyTranslateBundleIDToPlugIn
    value.storeBytes(of: plugin ? 99 : 103, as: AudioObjectID.self)
    return noErr
}
func AudioObjectHasProperty(_ object: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>) -> Bool {
    object == 99 && address.pointee.mSelector == 0x4e414453
}
func AudioObjectSetPropertyData(_ object: AudioObjectID,
    _ address: UnsafePointer<AudioObjectPropertyAddress>, _ qualifierSize: UInt32,
    _ qualifier: UnsafeRawPointer?, _ size: UInt32, _ value: UnsafeRawPointer) -> OSStatus {
    let data = value.assumingMemoryBound(to: CFData.self).pointee as Data
    switch address.pointee.mSelector {
    case 0x4e414453: publications.append(data)
    case 0x4e414d44: muteUpdates += 1
    case 0x4e414d50:
        if object == failing { return -50 }
        writes[object] = data
        if object == 103 { chunks.append(data) }
    default: preconditionFailure()
    }
    return noErr
}
extension VirtualMicrophone {
    static func verifyLocalDelivery() throws {
        var device = DedicatedMicrophone(bundle: "org.test", name: "Mic", uid: "mic", selector: "active",
                                         outputSampleRate: 48000, outputChannels: 1)
        let ids = try prepare([device], muted: [])
        device.inputGain = 2
        _ = try prepare([device], muted: [])
        precondition(publications.count == 1 && muteUpdates == 1, "调整增益不得重新发布设备或重置静音")
        let specs = try PropertyListSerialization.propertyList(from: publications[0], format: nil) as! [NSDictionary]
        precondition(specs == [["bundle": "org.test", "name": "Mic", "sampleRate": 48000, "channels": 1, "remote": false]])
        var remote = device
        remote.remoteSource = .init(peerID: "phone", sourceID: "builtin")
        _ = try prepare([remote], muted: [])
        let inputs = try PropertyListSerialization.propertyList(from: publications[1], format: nil) as! [NSDictionary]
        precondition(inputs[0]["remote"] as? Bool == true)
        let capture = VirtualMicrophone(Input(device))
        capture.running = true
        capture.pendingFrameLimit = 4096
        capture.history = ["active", "inactive"]
        capture.destinations = [.init(selector: "active", gain: 1, device: ids["active"]!)]
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2500)!
        buffer.frameLength = 2500
        let samples = (0..<2500).map { Float($0) / 2500 }
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        func deliver() {
            capture.forward(buffer, when: AVAudioTime(hostTime: 1), converter: nil, target: format)
            capture.queue.sync {}
        }
        deliver()
        precondition(chunks.map(\.count) == [8192, 1808])
        precondition(chunks[0] + chunks[1] == samples.withUnsafeBytes { Data($0) })
        precondition(delivered["active"] == samples && delivered["inactive"] == samples)
        try capture.update([], history: capture.history)
        deliver()
        precondition(chunks.count == 2 && capture.diagnostics().pushedFrames == 2500)
        precondition(AudioForensics.shared.frameCount("inactive") == 5000)
        print("通过：发布配置、分块投递、同源诊断和静音宽限期。")
    }

    static func verifyRemoteGain() throws {
        let capture = VirtualMicrophone(.remote(RemoteMicrophoneSource(peerID: "phone", sourceID: "builtin")))
        capture.generation = 2
        capture.destinations = [.init(selector: "original", gain: 1, device: 101),
                                .init(selector: "amplified", gain: 8, device: 102)]
        capture.history = ["original", "amplified", "muted"]
        var input = [Float](repeating: 0, count: 960)
        input.replaceSubrange(0..<5, with: [-0.25, -0.01, 0, 0.01, 0.25])
        let pcm = input.withUnsafeBytes { Data($0) }
        try capture.receiveRemotePCM(pcm, epoch: 2)
        precondition(writes[101] == pcm, "1倍必须逐字节保留原始PCM")
        let expected = input.map { min(1, max(-1, $0 * 8)) }
        precondition(writes[102] == expected.withUnsafeBytes { Data($0) }, "实际写入HAL的PCM必须应用该挂载增益")
        precondition(delivered["original"] == input && delivered["amplified"] == expected,
                     "取证必须记录实际送入HAL的样本")
        precondition(delivered["muted"] == nil && writes.count == 2)
        capture.destinations[1] = .init(selector: "amplified", gain: 2, device: 102)
        try capture.receiveRemotePCM(pcm, epoch: 2)
        precondition(delivered["amplified"]?[4] == 0.5, "增益改变不能等待采集重启")
        let before = writes
        try capture.receiveRemotePCM(pcm, epoch: 1)
        precondition(writes == before && capture.diagnostics().tappedFrames == 1920,
                     "旧会话不得写入或增加供音计数")
        failing = 102
        do { try capture.receiveRemotePCM(pcm, epoch: 2); preconditionFailure("HAL失败必须上报") }
        catch { precondition(capture.diagnostics().pushFailedFrames == 960) }
        capture.running = true
        try capture.update([], history: ["amplified"])
        let muted = writes
        try capture.receiveRemotePCM(pcm, epoch: 2)
        precondition(writes == muted, "最后一个目标静音后，停止宽限期内不得继续写入")
        print("通过：真实远程供音边界的独立增益、峰值限制、取证一致、热更新、旧会话拒绝及HAL失败。")
    }
}
try VirtualMicrophone.verifyRemoteGain()
try VirtualMicrophone.verifyLocalDelivery()
SWIFT
xcrun swiftc "$repo/Shared/Localization.swift" "$repo/Shared/AudioPacketBuffer.swift" "$repo/Mac/AudioProperties.swift" "$work/stubs.swift" "$work/main.swift" -o "$work/check"
"$work/check"

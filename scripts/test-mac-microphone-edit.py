#!/usr/bin/env python3
"""在临时目录运行 Mac 的实际配置操作，替换硬件、配对和写入故障边界。"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
protocol = (root / 'Shared/Protocol.swift').read_text()
selection = (root / 'Mac/Selection.swift').read_text()
stores = selection[selection.index('extension MicrophoneStore'):selection.index('struct PhysicalInputSource')]
stores = stores.replace('try next.save', 'if failSave { throw CocoaError(.fileWriteNoPermission) }; try next.save')
source = r'''
import Foundation
func L(_ text: String, _ args: CVarArg...) -> String { text }
enum ExclusionStore { static let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("exclude") }
struct PairedPeer { let name = "Phone" }
enum PairingStore { static func audioPeers() throws -> [PairedPeer] { [PairedPeer()] } }
enum MicrophoneProtocol {
    static func peerID(_ peer: PairedPeer) -> String { "Shenglin-0123456789abcdef" }
    static func failure(_ s: String) -> Error { NSError(domain: s, code: 1) }
}
struct PhysicalInputSource {
    let id: String
    let sampleRate = 48000, channels = 1, isDefault = true
    static func available() -> [Self] { [Self(id: "default")] }
}
enum VirtualMicrophone {
    static var pluginID: Int? = 1
    static func deviceID(uid: String) -> Int? { 1 }
}
var clients: Set<Int>? = []
func inputDevicesIdle(_ ids: Set<Int>) -> Bool { clients?.isEmpty == true }
var failSave = false
''' + protocol[protocol.index('public struct RemoteMicrophoneSource'):protocol.index('public enum DedicatedInputPolicy')] + stores
source += (root / 'Mac/MicrophoneEdit.swift').read_text() + r'''
func rejected(_ selector: String, _ edit: MicrophoneStore.Edit) throws {
    let before = try MicrophoneStore.load()
    do { try MicrophoneStore.apply(edit, to: selector); fatalError("accepted \(edit)") } catch {}
    let after = try MicrophoneStore.load()
    precondition(before == after)
}
let local = "bundle:com.test"
let phone = PeerMicrophone(id: "mic", name: "Mic", sampleRate: 48000, channels: 1)
func mount() throws -> DedicatedMicrophone {
    try MicrophoneStore.mount(peerID: MicrophoneProtocol.peerID(PairedPeer()), microphone: phone)
}
try MicrophoneStore.apply(.addDefault(name: "A"), to: local)
let select = MicrophoneStore.Edit.select(name: "B", source: PhysicalInputSource(id: "usb"))
try MicrophoneStore.apply(select, to: local)
try MicrophoneStore.apply(.addDefault(name: "C"), to: local)
let remote = try mount().selector
try MicrophoneStore.apply(.gain(4), to: remote)
let again = try mount()
let localDevice = try MicrophoneStore.load().devices.first
precondition(again.inputGain == 4 && localDevice?.sourceUID == "usb")
try rejected(local, .gain(4))
try rejected(local, .remove(.remoteOnly))
try rejected(remote, select)
for active: Set<Int>? in [nil, [42]] {
    clients = active
    try rejected(local, select)
    try rejected(local, .remove(.any))
    try rejected(remote, .remove(.remoteOnly))
}
clients = []
try MicrophoneStore.update { $0.setMuted("path:/other", true) }
for (selector, scope) in [(local, MicrophoneStore.Removal.any), (remote, .remoteOnly)] {
    try MicrophoneStore.apply(.mute(true), to: selector)
    failSave = true
    try rejected(selector, .remove(scope))
    failSave = false
    let muted = try MicrophoneStore.load().muted
    precondition(muted == [selector, "path:/other"])
    let data = try Data(contentsOf: MicrophoneStore.url)
    try Data("invalid".utf8).write(to: MicrophoneStore.url)
    do { try MicrophoneStore.apply(.remove(scope), to: selector); fatalError("overwrote invalid config") } catch {}
    let stillInvalid = try Data(contentsOf: MicrophoneStore.url)
    precondition(stillInvalid == Data("invalid".utf8))
    try data.write(to: MicrophoneStore.url)
    let value = try MicrophoneStore.apply(.toggleMute, to: selector)
    precondition(value == .muted(false))
    try MicrophoneStore.apply(.toggleMute, to: selector)
    try MicrophoneStore.apply(.remove(scope), to: selector)
    let remaining = try MicrophoneStore.load().muted
    precondition(remaining == ["path:/other"])
}
let devices = try MicrophoneStore.load()
precondition(devices.devices.isEmpty)
DispatchQueue.concurrentPerform(iterations: 32) { index in
    try! MicrophoneStore.update { $0.setMuted("bundle:parallel." + String(index), true) }
}
let concurrent = try MicrophoneStore.load()
precondition(concurrent.muted.count == 33 && concurrent.devices.isEmpty)
print("本地和远端麦克风配置、活动保护、失败恢复和静音清理通过")
'''
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / 'main.swift'
    path.write_text(source)
    subprocess.run(['swift', str(path), directory], check=True)

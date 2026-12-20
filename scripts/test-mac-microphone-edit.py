#!/usr/bin/env python3
"""在临时目录运行 Mac 的实际配置操作，替换硬件、配对和写入故障边界。"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
protocol = (root / 'Shared/Protocol.swift').read_text()
selection = (root / 'Mac/Selection.swift').read_text()
stores = selection[selection.index('enum MuteStore'):selection.index('struct PhysicalInputSource')]
stores = stores.replace('try DedicatedMicrophoneStore.save', 'if failSave { throw CocoaError(.fileWriteNoPermission) }; try DedicatedMicrophoneStore.save')
source = r'''
import Foundation
func L(_ text: String, _ args: CVarArg...) -> String { text }
enum ExclusionStore { static let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("exclude") }
struct PairedPeer { let name = "Phone" }
enum PairingStore { static func peers() throws -> [PairedPeer] { [PairedPeer()] } }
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
func activeInputPIDs(on: Int) -> Set<Int>? { clients }
var failSave = false
''' + protocol[protocol.index('public enum InputMuteStore'):protocol.index('public enum DedicatedInputPolicy')] + stores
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
let localDevice = try MicrophoneStore.load().first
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
try MuteStore.change("path:/other", add: true)
for (selector, scope) in [(local, MicrophoneStore.Removal.any), (remote, .remoteOnly)] {
    try MicrophoneStore.apply(.mute(true), to: selector)
    failSave = true
    try rejected(selector, .remove(scope))
    failSave = false
    let muted = try MuteStore.load()
    precondition(muted == [selector, "path:/other"])
    let data = try Data(contentsOf: MuteStore.url)
    try Data("invalid".utf8).write(to: MuteStore.url)
    try rejected(selector, .remove(scope))
    try data.write(to: MuteStore.url)
    try MicrophoneStore.apply(.remove(scope), to: selector)
    let remaining = try MuteStore.load()
    precondition(remaining == ["path:/other"])
}
let devices = try MicrophoneStore.load()
precondition(devices.isEmpty)
print("本地和远端麦克风配置、活动保护、失败恢复和静音清理通过")
'''
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / 'main.swift'
    path.write_text(source)
    subprocess.run(['swift', str(path), directory], check=True)

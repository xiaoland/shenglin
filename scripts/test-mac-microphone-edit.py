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
import Network
func L(_ text: String, _ args: CVarArg...) -> String { text }
enum ExclusionStore { static let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("exclude") }
enum Platform { case ipad, windows }
enum Role { case local; var remote: Self { self } }
struct PairedPeer {
    let name = "Phone", platform = Platform.ipad, localRole = Role.local
    var effectiveAudioAddress: String? = "direct"
}
enum PairingStore {
    static var saved = [PairedPeer()]
    static let peersChanged = Notification.Name(UUID().uuidString)
    static var reads = 0
    static func peers() throws -> [PairedPeer] { reads += 1; return saved }
}
enum PeerAudioKind {
    case microphone
    func instanceName(for peer: PairedPeer, role: Role) -> String { "paired-mic" }
}
final class PeerBrowser {
    class Watch {}
    init(_ service: String) {}
    func watch(_ callback: @escaping ([String: NWEndpoint]) -> Void) -> Watch { Watch() }
}
enum MicrophoneProtocol {
    static let service = "_shenglin-mic._tcp"
    static var authorized = false
    static var queries = 0
    static func sources(peer: PairedPeer, discoveredEndpoint: NWEndpoint?) throws -> [PeerMicrophone] {
        queries += 1
        precondition(discoveredEndpoint != nil || peer.effectiveAudioAddress != nil)
        guard authorized else { throw failure("denied") }
        return [PeerMicrophone(id: "mic", name: "Mic", sampleRate: 48000, channels: 1)]
    }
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
source += (root / 'Mac/RemoteMicrophoneDiscovery.swift').read_text()
source += (root / 'Mac/MicrophoneEdit.swift').read_text() + r'''
extension RemoteMicrophoneDiscovery {
    func changed() { invalidatePeers() }
    func check(_ services: [String: NWEndpoint]) async {
        await discover(services)
    }
}
// Exercise the same invalidation as a cross-process pairing change.
@MainActor func updatePeers(_ peers: [PairedPeer]) {
    PairingStore.saved = peers
    discovery.changed()
}
let discovery = RemoteMicrophoneDiscovery()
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
let peerID = MicrophoneProtocol.peerID(PairedPeer())
let beforeDiscovery = try MicrophoneStore.load()
precondition(beforeDiscovery.hasRoomForMicrophones)
await discovery.check([:])
let denied = try MicrophoneStore.load()
precondition(denied == beforeDiscovery && MicrophoneProtocol.queries == 1)
MicrophoneProtocol.authorized = true
updatePeers([PairedPeer(effectiveAudioAddress: nil)])
let lan = NWEndpoint.service(name: "paired-mic", type: MicrophoneProtocol.service, domain: "local.", interface: nil)
await discovery.check(["other": lan])
precondition(MicrophoneProtocol.queries == 1)
await discovery.check(["paired-mic": lan])
precondition(MicrophoneProtocol.queries == 2)
let lanMic = try MicrophoneStore.load().devices.first { $0.remoteSource != nil }!
try MicrophoneStore.update { $0 = beforeDiscovery }
updatePeers([PairedPeer()])
await discovery.check([:])
let readsAfterMount = PairingStore.reads
await discovery.check([:])
// A phone may expose another input after the first successful mount.
precondition(MicrophoneProtocol.queries == 4)
precondition(PairingStore.reads == readsAfterMount, "unchanged discovery must not read the Keychain")
updatePeers([])
await discovery.check([:])
precondition(MicrophoneProtocol.queries == 4 && PairingStore.reads == readsAfterMount + 1)
updatePeers([PairedPeer()])
try MicrophoneStore.mountDiscovered(peerID: peerID, microphones: [phone, phone])
let discovered = try MicrophoneStore.load()
precondition(discovered.devices.count == 2 && discovered.devices.contains(lanMic))
precondition(discovered.hasRoomForMicrophones)
let remote = try mount().selector
try MicrophoneStore.apply(.gain(4), to: remote)
try MicrophoneStore.mountDiscovered(peerID: peerID, microphones: [phone])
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
// A list request may finish after explicit removal. It cannot undo the edit.
try MicrophoneStore.mountDiscovered(peerID: peerID, microphones: [phone])
let devices = try MicrophoneStore.load()
precondition(devices.devices.isEmpty && devices.hasRoomForMicrophones)
let other = PeerMicrophone(id: "other", name: "Other", sampleRate: 48000, channels: 1)
try MicrophoneStore.mountDiscovered(peerID: peerID, microphones: [phone, other])
let onlyOther = try MicrophoneStore.load().devices
precondition(onlyOther.count == 1 && onlyOther[0].remoteSource?.sourceID == other.id)
try MicrophoneStore.apply(.remove(.any), to: onlyOther[0].selector)
_ = try mount()
let restored = try MicrophoneStore.load()
precondition(restored.devices.count == 1 && restored.devices[0].selector == remote)
precondition(restored.removedRemoteInputs?.contains(restored.devices[0].remoteSource!) == false)
try MicrophoneStore.apply(.remove(.remoteOnly), to: remote)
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

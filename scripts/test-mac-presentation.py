#!/usr/bin/env python3
"""用实际 Mac 展示与关闭配对代码检查状态边界；不启动音频、网络或 Keychain。"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
model = (root / 'MacGUI/AppModel.swift').read_text()
views = (root / 'MacGUI/App.swift').read_text()
pad_views = (root / 'iPad/App.swift').read_text()
assert 'Button(L("Show Code on LAN")) { server.beginWiFiPairing() }' in pad_views
assert 'Button(L("Pair with a Mac via Bluetooth")) { server.beginPairing() }' in pad_views
assert 'Allow direct connections' not in pad_views
assert 'Allow cross-network audio' not in pad_views and 'setDirectAudio' not in pad_views
assert 'setRemoteDucking(' not in views and 'shareInput(' not in views
assert 'Share microphone' in pad_views and 'Use as Remote Speaker' in pad_views
assert '.remoteDucking(' not in pad_views[:pad_views.index('    @Bindable private var language')]
for settings in ((root / 'MacGUI/SettingsPanel.swift').read_text(), pad_views):
    assert '[.bluetoothOnly, .networkOnly, .nearbyOrWiFi, .nearbyAndWiFi]' in settings
    assert 'Also lower volume when these devices record remotely' in settings
    assert 'NetworkScope.allCases' in settings
    assert 'spaceMode != .bluetoothOnly' in settings


def member(source, start, end):
    return source[source.index(start):source.index(end)]

platform = member((root / 'Shared/PairingProtocol.swift').read_text(), 'public enum PeerPlatform:', 'public enum PeerTransport:')
direct = member((root / 'Shared/DirectCoordination.swift').read_text(), 'enum DirectStatus:', '@MainActor final class DirectCoordination')
peers = direct + member(model, 'struct PeerDisplay:', '@MainActor private final class PeerSession')
status = member(model, '    var coordinationStatus:', '    var inputError:')
discovery = member(model, '    func beginDeviceDiscovery()', '        pairClient = PairClient(onDevices:') + '        pairClient = Session()\n    }\n'
close = member(model, '    private func stopBluetoothPairing()', '    func choosePad(')
cancel = member(model, '    private func cancelPairing()', '    private func startLANPairing(')
client = (root / 'Mac/PairClient.swift').read_text()
reject = member(client, '    func reject()', '    private func send(')
fail = member(client, '    private func fail(', '    func stop()')
phase = member((root / 'Shared/WiFiPairing.swift').read_text(), 'public struct NearbyPairingPeer:', '@MainActor public final class WiFiPairing')
code = member(views, '    private var code: String', '    private func submitCode()')
volume = member(views, 'struct VolumeTargetControl:', 'private struct MainPanel:')
volume_range = member(volume, '    private var sliderRange:', '    var body:')
output = member(model, '    @discardableResult private func updateOutputQuiet(', '    func installBrowserAdapter()')
notice = member(output, '        let nextNotice:', '        let protectedNames')
microphone_name = member(model, '    func microphoneSourceDescription(', '    func mountMicrophone(')
nearby_filter = member(model, '            let pairedIDs = Set(self.sessions', '        }, onStatus:')


source = r'''import Foundation
struct NearbyPad { let id: UUID; let name: String }
struct SavedPeripheral { let peripheralID: UUID? }
final class DiscoveryProbe {
 struct Saved { let peer: SavedPeripheral }
 var sessions: [String: Saved] = [:]
 var nearbyPads: [NearbyPad] = []
 func update(_ devices: [NearbyPad]) {
'''+nearby_filter+r'''
 }
}
let discovery = DiscoveryProbe()
let oldPad = UUID(), directPad = UUID(), sameNameNewPad = UUID()
discovery.sessions = ["old": .init(peer: SavedPeripheral(peripheralID: oldPad)),
                      "direct": .init(peer: SavedPeripheral(peripheralID: directPad)),
                      "none": .init(peer: SavedPeripheral(peripheralID: nil))]
discovery.update([NearbyPad(id: oldPad, name: "iPad"), NearbyPad(id: directPad, name: "iPad"), NearbyPad(id: sameNameNewPad, name: "iPad")])
assert(discovery.nearbyPads.map(\.id) == [sameNameNewPad])

enum PairingStore {
 static var denied = false
 static func clearPending() throws { if denied { throw CocoaError(.fileWriteNoPermission) } }
}
struct PairingFrame { enum Kind { case reject }; let kind: Kind; let session: Int }
final class Session {
 var rejected = false, stopped = false, failed = false
 var handshake: PairingFrame? = .init(kind: .reject, session: 1)
 func stop() { stopped = true }
 func send(_ frame: PairingFrame) throws { rejected = true }
 func onFailure(_ message: String) { failed = true }
 func lateDisconnect() { fail("late") }
 func browse() {}
 func offer() throws {}
'''+reject+fail+r'''}
final class Presentation {
 var enabled = true
 var localDuckingEnabled = true
 var peerDisplays = [PeerDisplay]()
 var pairingPendingActivation: Bool { peerDisplays.contains(where: \.pending) }
 var pendingPad: Int?
 var errorMessage = "", pairingStatus = ""
 func detach(_ id: Int) { pendingPad = nil }
 func startLANPairing() -> Session { let lan = Session(); macPairing = lan; return lan }
 var pairClient: Session? = Session()
 var macPairing: Session? = Session()
 var showPairing = true
 var nearbyPads = [NearbyPad(id: UUID(), name: "fixture")]
 var pairingPhase = PairingPhase.enteringCode("fixture")
'''+status+discovery+close+cancel+r'''}
struct CodeProbe {
 var codeInput = ""
'''+code+r'''
 var acceptsCode: Bool { validCode }
}
struct VolumeRangeProbe {
 var relative: Bool
'''+volume_range+r'''
 var range: ClosedRange<Double> { sliderRange }
}
final class OutputNoticeProbe {
 var outputNotice: String?
 func apply(_ result: String) {
'''+notice+r'''
 }
}
struct NamePeer { let key: Data; let name: String }
struct RemoteSource { let peerID: String }
struct DedicatedMicrophone {
 let remoteSource: RemoteSource?
 let sourceUID: String?
 var outputSampleRate = 48000
 var outputChannels = 1
}
func serviceName(key: Data) -> String { "remote-\(key.first!)" }
enum MicrophoneProtocol {
 static func peerID(_ peer: NamePeer) -> String { serviceName(key: peer.key) }
}
final class MicrophoneNameProbe {
 struct Saved { let peer: NamePeer; var pending = false }
 var sessions = [String: Saved]()
 var peerNamesAvailable = false
 var physicalInputNames = [String: String]()
 func sourceID(for key: Data) -> String { "local-\(key.first!)" }
'''+microphone_name+r'''
}
let names = MicrophoneNameProbe()
let remoteMic = DedicatedMicrophone(remoteSource: RemoteSource(peerID: "remote-1"), sourceUID: nil)
assert(names.microphoneSourceDescription(remoteMic).contains("Device name unavailable"))
names.peerNamesAvailable = true
names.sessions["direct"] = .init(peer: NamePeer(key: Data([1]), name: "离线电脑"))
assert(names.microphoneSourceDescription(remoteMic).contains("离线电脑"))
names.sessions["direct"]?.pending = true
assert(names.microphoneSourceDescription(remoteMic).contains("Unpaired"))
names.sessions["pad"] = .init(peer: NamePeer(key: Data([1]), name: "已配对 iPad"))
assert(names.microphoneSourceDescription(remoteMic).contains("已配对 iPad"))
names.sessions["pad"]?.pending = true
assert(names.microphoneSourceDescription(remoteMic).contains("Unpaired"))
let localMic = DedicatedMicrophone(remoteSource: nil, sourceUID: "input")
names.physicalInputNames["input"] = "物理麦克风"
assert(names.microphoneSourceDescription(localMic).contains("物理麦克风"))
names.physicalInputNames.removeAll()
assert(names.microphoneSourceDescription(localMic).contains("Source disconnected"))
assert(VolumeRangeProbe(relative: true).range == 0...1)
assert(VolumeRangeProbe(relative: false).range == 0...0.5)
let notice = OutputNoticeProbe()
notice.apply("preservedManual"); assert(notice.outputNotice?.contains("volume setting") == true)
notice.apply("outputUnsupported"); assert(notice.outputNotice?.contains("cannot be turned down") == true)
notice.apply("unknown"); assert(notice.outputNotice?.contains("status unknown") == true)
for result in ["selectiveApplied", "alreadyQuiet", "restored", "alreadyRestored"] {
 notice.apply(result); assert(notice.outputNotice == nil)
}
func peer(_ id: String, connected: Bool, allowed: Bool, pending: Bool = false) -> PeerDisplay {
 PeerDisplay(id: id, name: "设备", platform: .android, kind: .direct(requiresBLE: false),
             bluetooth: false, lan: connected, spaceAllowed: allowed, pending: pending)
}
let android = PeerDisplay(id: "android", name: "手机", platform: .android, kind: .direct(requiresBLE: true),
                          bluetooth: false, lan: true, spaceAllowed: false, pending: false)
assert(android.platform.displayName == "Android")
assert(android.status.contains("waiting for Bluetooth proximity verification"))
let nearbyAndroid = PeerDisplay(id: "android", name: "手机", platform: .android, kind: .direct(requiresBLE: false),
                                bluetooth: true, lan: true, spaceAllowed: true, pending: false)
assert(nearbyAndroid.connected && nearbyAndroid.status == "手机 · Bluetooth and LAN verified · Coordination allowed")
let legacy = PeerDisplay(id: "pad", name: "Pad", platform: .ipad, kind: .pad(fallback: "Connecting", target: nil),
                         bluetooth: true, lan: true, spaceAllowed: true, pending: true)
assert(legacy.paired && legacy.status == "Pad · Bluetooth verified · Coordination allowed")
assert(!peer("new", connected: false, allowed: false, pending: true).paired)
let state = Presentation()
assert(state.coordinationStatus == "Local Coordination is on")
state.localDuckingEnabled = false
assert(state.coordinationStatus == "No devices added")
state.peerDisplays = [peer("1", connected: true, allowed: false)]
assert(state.coordinationStatus == "Waiting for proximity requirements")
state.peerDisplays = [peer("1", connected: false, allowed: false)]
assert(state.coordinationStatus == "Waiting for devices to connect")
state.peerDisplays = [peer("1", connected: false, allowed: true)]
assert(state.coordinationStatus == "Waiting for devices to reconnect")
assert(state.peerDisplays[0].activity(enabled: true) == "Reconnecting")
state.peerDisplays += [peer("2", connected: true, allowed: true), peer("3", connected: true, allowed: true, pending: true)]
assert(state.coordinationStatus == "Devices ready: 1")
assert(state.peerDisplays[2].activity(enabled: true) == "Awaiting confirmation")
state.enabled = false
assert(state.coordinationStatus == "Auto Coordination paused")
state.enabled = true; state.peerDisplays = [peer("new", connected: false, allowed: false, pending: true)]
assert(state.coordinationStatus == "Verifying new pairing")
var remote = peer("direct", connected: false, allowed: false)
remote.control = .online(peerAccepts: false)
assert(remote.route == "Direct" && remote.activity(enabled: true) == "Nearby only")
remote.acceptsRemote = true
assert(remote.activity(enabled: true) == "Respond here")
remote.control = .online(peerAccepts: true)
assert(remote.activity(enabled: true) == "Both directions")
assert(remote.activity(enabled: false) == "Paused")
remote.acceptsRemote = false
assert(remote.activity(enabled: true) == "Peer responds")
state.peerDisplays = [remote]
assert(state.coordinationStatus == "Devices ready: 1")
remote.control = .online(peerAccepts: false)
state.peerDisplays = [remote]
assert(state.coordinationStatus == "Nearby only")
var offline = PeerDisplay(id: "ipad", name: "iPad", platform: .ipad, kind: .direct(requiresBLE: false), bluetooth: false, lan: false, spaceAllowed: false, pending: false)
assert(offline.route == "Looking for paired devices")
remote = peer("direct", connected: true, allowed: false)
remote.control = .online(peerAccepts: false)
assert(remote.route == "LAN")
remote = nearbyAndroid
assert(remote.route == "Bluetooth")
offline.control = .offline
assert(offline.route == "Open Shenglin on iPad")
offline = peer("android", connected: false, allowed: false)
offline.control = .offline
assert(offline.route == "Retrying direct connection")
state.peerDisplays = [peer("new", connected: false, allowed: false, pending: true)]
var probe = CodeProbe()
for value in ["123456", " 123456\n"] { probe.codeInput = value; assert(probe.acceptsCode) }
for value in ["", "12345", "1234567", "12345a", "１２３４５６"] {
 probe.codeInput = value; assert(!probe.acceptsCode)
}
probe.codeInput = "654321"
assert(probe.acceptsCode)
state.peerDisplays.append(peer("pending", connected: false, allowed: false, pending: true))
let client = state.pairClient!; let macClient = state.macPairing!
state.endDevicePairingPresentation()
assert(client.rejected && macClient.stopped && state.macPairing == nil)
assert(!state.showPairing && state.pairClient == nil && state.nearbyPads.isEmpty)
assert(state.pairingPhase == .idle && !state.pairingPhase.awaitingCode && state.pairingPhase.code == nil)
assert(state.peerDisplays.filter(\.pending).map(\.id) == ["new", "pending"])
state.endDevicePairingPresentation()
assert(state.peerDisplays.filter(\.pending).map(\.id) == ["new", "pending"])
client.lateDisconnect()
assert(!client.failed)
state.pendingPad = 1
PairingStore.denied = true
state.beginDeviceDiscovery()
assert(!state.showPairing && state.macPairing == nil && state.pairClient == nil)
assert(state.pendingPad == 1 && !state.errorMessage.isEmpty)
state.offerDevicePairingCode()
assert(!state.showPairing && state.macPairing == nil && state.pendingPad == 1)
PairingStore.denied = false
state.beginDeviceDiscovery()
assert(state.pendingPad == nil && state.pairClient != nil && state.macPairing != nil)
assert(state.showPairing && state.errorMessage.isEmpty)
print("Mac 展示状态、验证码、关闭后的迟到回调和待激活配对清理失败重试通过。")
'''
with tempfile.TemporaryDirectory(prefix='shenglin-mac-presentation-') as directory:
    path = Path(directory)
    (path / 'main.swift').write_text('import Foundation\n' + platform + phase + peers + source)
    subprocess.run(['swiftc', root / 'Shared/Localization.swift', str(path / 'main.swift'), '-o', str(path / 'check')], check=True)
    subprocess.run([str(path / 'check')], check=True)

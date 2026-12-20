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
assert 'Let this Mac lower volume here remotely' in pad_views
for settings in ((root / 'MacGUI/SettingsPanel.swift').read_text(), pad_views):
    assert '[.bluetoothOnly, .networkOnly, .nearbyOrWiFi, .nearbyAndWiFi]' in settings
    assert 'NetworkScope.allCases' in settings
    assert 'spaceMode != .bluetoothOnly' in settings


def member(source, start, end):
    return source[source.index(start):source.index(end)]

platform = member((root / 'Shared/PairingProtocol.swift').read_text(), 'public enum PeerPlatform:', 'public enum PeerTransport:')
direct = member((root / 'Shared/DirectCoordination.swift').read_text(), 'enum DirectStatus:', '@MainActor final class DirectCoordination')
peers = direct + member(model, 'struct PeerDisplay:', '@MainActor private final class PeerSession')
status = member(model, '    var coordinationStatus:', '    var inputError:')
close = member(model, '    func endDevicePairingPresentation()', '    func offerDevicePairingCode()')
stop = member(model, '    func cancelMacPairing()', '    private func restorePreviousPairing()')
code = member(views, '    private var code: String', '    private func findDevices()')
volume = member(views, 'struct VolumeTargetControl:', 'private struct MainPanel:')
volume_range = member(volume, '    private var sliderRange:', '    var body:')
output = member(model, '    @discardableResult private func updateOutputQuiet(', '    func installBrowserAdapter()')
notice = member(output, '        let nextNotice:', '        let protectedNames')
microphone_name = member(model, '    func microphoneSourceDescription(', '    @discardableResult func setMicrophoneGain(')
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

final class Session {
 var rejected = false
 var stopped = false
 func reject() { rejected = true }
 func stop() { stopped = true }
}
final class Presentation {
 var enabled = true
 var localDuckingEnabled = true
 var peerDisplays = [PeerDisplay]()
 var pairingPendingActivation: Bool { peerDisplays.contains(where: \.pending) }
 var pairingGeneration = 0
 var pairClient: Session? = Session()
 var macPairing: Session? = Session()
 var pairingActive = true
 var pairingCodeInput = "123456"
 var pairingAwaitingCode = true
 var showPairing = true
 var macPairCode: String? = "654321"
 var macPairCodeInput = "654321"
 var macPairAwaitingCode = true
 var macPairBrowsing = true
 var nearbyMacs = ["fixture"]
'''+status+close+stop+r'''}
struct CodeProbe {
 let model: Presentation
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
assert(nearbyAndroid.connected && nearbyAndroid.link == "Android · Bluetooth and LAN verified")
assert(nearbyAndroid.status.contains("Coordination allowed"))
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
let probe = CodeProbe(model: state)
for value in ["123456", " 123456\n"] { state.pairingCodeInput = value; assert(probe.acceptsCode) }
for value in ["", "12345", "1234567", "12345a", "１２３４５６"] {
 state.pairingCodeInput = value; assert(!probe.acceptsCode)
}
state.pairingAwaitingCode = false; state.macPairCodeInput = "654321"
assert(probe.acceptsCode)
state.peerDisplays.append(peer("pending", connected: false, allowed: false, pending: true))
let client = state.pairClient!; let macClient = state.macPairing!
state.endDevicePairingPresentation()
assert(client.rejected && macClient.stopped && state.macPairing == nil)
assert(!state.showPairing && !state.pairingActive && !state.macPairBrowsing)
assert(state.pairingCodeInput.isEmpty && state.macPairCodeInput.isEmpty && state.macPairCode == nil)
assert(!state.pairingAwaitingCode && !state.macPairAwaitingCode)
assert(state.peerDisplays.filter(\.pending).map(\.id) == ["new", "pending"])
state.endDevicePairingPresentation()
assert(state.peerDisplays.filter(\.pending).map(\.id) == ["new", "pending"])
print("Mac 展示状态、验证码边界及配对弹窗关闭检查通过。")
'''
with tempfile.TemporaryDirectory(prefix='shenglin-mac-presentation-') as directory:
    path = Path(directory)
    (path / 'main.swift').write_text('import Foundation\n' + platform + peers + source)
    subprocess.run(['swiftc', root / 'Shared/Localization.swift', str(path / 'main.swift'), '-o', str(path / 'check')], check=True)
    subprocess.run([str(path / 'check')], check=True)

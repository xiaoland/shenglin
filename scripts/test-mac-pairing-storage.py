#!/usr/bin/env python3
"""Exercise both Apple stores with in-memory Keychain failures and legacy records."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
store = (root / "Shared/PairingStore.swift").read_text()
types = (root / "Shared/PairingProtocol.swift").read_text()
peer_types = types[types.index("public enum PeerName {"):types.index("public typealias PeerNameClaim")]
# Replace only the Security adapter, exercising the production account names and record encodings.
start = store.index("    private static func query(")
end = store.rindex("}")
store = store[:start] + """
    static var values = [String: Data]()
    static var failedWrite: String?
    static func read(_ account: String) throws -> Data? { values[account] }
    static func save(_ data: Data, account: String) throws {
        if account == failedWrite { throw TestError.write }
        values[account] = data
    }
    static func delete(_ account: String) throws {
        if account == failedWrite { throw TestError.write }
        values[account] = nil
    }
""" + store[end:]

probe = r'''
func audioFailure(_ message: String) -> Error { PairingError.invalidMessage }
enum AudioKind { case microphone, speaker }
typealias PeerAudioKind = AudioKind
enum PairingError: Error { case invalidMessage, expired }
enum TestError: Error { case write }
func check(_ result: Bool, _ message: String) { precondition(result, message) }
func expectWriteFailure(_ operation: () throws -> Void) throws {
    do { try operation(); preconditionFailure("storage failure must propagate before commit") }
    catch TestError.write {}
}
let wifi = try PairedPeer(key: Data(repeating: 1, count: 32), name: "Wi-Fi", platform: .android,
                          localRole: .initiator, transport: .wifiDirect)
let other = try PairedPeer(key: Data(repeating: 2, count: 32), name: "Other", platform: .windows,
                           localRole: .responder, transport: .wifiDirect)
let legacy = Data(repeating: 3, count: 32)
let peripheral = UUID()
_ = try PairingStore.stage(legacy, name: "iPad", peripheralID: peripheral)
try PairingStore.stageWiFi(wifi)
try PairingStore.stageWiFi(other)
PairingStore.failedWrite = "pairedPeersV3"
try expectWriteFailure { try PairingStore.promoteWiFi(wifi.key) }
try check(PairingStore.peers().isEmpty, "failed commit must not create a saved peer")
try check(PairingStore.pendingWiFi().count == 2, "failed commit must be retryable")
PairingStore.failedWrite = "pendingMacPeersV3"
try PairingStore.promoteWiFi(wifi.key)
try check(PairingStore.pendingWiFi().map(\.key) == [other.key], "stale cleanup cannot hide other peers")
let broken = PairingStore.values["pendingPeerV3"]
PairingStore.values["pendingPeerV3"] = Data("not json".utf8)
let recovered = try PairingStore.Restored()
check(recovered.issue != nil && recovered.ble == nil, "corrupt pending BLE record must be reported")
check(recovered.peers.map(\.key) == [wifi.key] && recovered.wifi.map(\.key) == [other.key], "saved and pending LAN relationships must survive")
PairingStore.values["pendingPeerV3"] = broken
let address = try DirectAudioAddress(host: "studio.example.net")
try PairingStore.change(.address(address), for: wifi.key)
do {
    try PairingStore.change(.remoteDucking(true), for: wifi.key)
    preconditionFailure("Android cannot be granted direct coordination")
} catch PairingError.invalidMessage {}
try check(PairingStore.audioPeers().map(\.key) == [wifi.key], "confirmed Android provides audio")
let renamed = try PairingStore.change(.name("  Renamed  "), for: wifi.key)
check(renamed.name == "Renamed", "live state must use the persisted display name")
try check(PairingStore.peers().first?.audioAddress == address, "renaming must preserve the audio address")
try PairingStore.promoteWiFi(wifi.key)
try check(PairingStore.peers().first?.name == "Renamed", "duplicate promotion must keep saved metadata")
try expectWriteFailure { try PairingStore.removePeer(wifi.key) }
try check(PairingStore.peers().map(\.key) == [wifi.key], "failed revocation must preserve the saved key")
PairingStore.failedWrite = nil
try PairingStore.change(.address(nil), for: wifi.key)
try check(PairingStore.peers().first?.audioAddress == nil, "clearing the address must keep the peer")
try PairingStore.removePeer(wifi.key)
try check(PairingStore.peers().isEmpty && PairingStore.pendingWiFi().map(\.key) == [other.key],
          "revocation must not revive the target or clear another Wi-Fi pairing")
try check(PairingStore.pending(excluding: PairingStore.peers())?.key == legacy,
          "removing a Wi-Fi peer must preserve another iPad pairing")
PairingStore.failedWrite = "pendingPeerV3"
try PairingStore.promotePending(legacy, name: "iPad", peripheralID: peripheral)
try check(PairingStore.peers().map(\.key) == [legacy], "iPad promotion commits before cleanup")
let learned = DeviceRoute(host: "192.0.2.10", port: 42469, audioPort: 42470)!
let replacement = UUID()
try PairingStore.change(.peripheral(replacement), for: legacy)
PairingStore.failedWrite = "pairedPeersV3"
try expectWriteFailure { try PairingStore.change(.route(learned), for: legacy) }
try check(PairingStore.peers().first?.discoveredRoute == nil, "a failed route write is retryable")
PairingStore.failedWrite = "pendingPeerV3"
let routed = try PairingStore.change(.route(learned), for: legacy)
check(routed.peripheralID == replacement, "route update must preserve Bluetooth identity")
try check(PairingStore.peers().first?.effectiveAudioAddress?.host == learned.host, "use authenticated discovery")
try PairingStore.change(.address(address), for: legacy)
try check(PairingStore.peers().first?.effectiveAudioAddress == address, "manual port mapping takes precedence")
try PairingStore.change(.address(nil), for: legacy)
try check(PairingStore.peers().first?.discoveredRoute == learned, "restore discovery after removing manual address")
try check(PairingStore.pending(excluding: PairingStore.peers()) == nil,
          "startup must not restore a promoted iPad as pending")
try expectWriteFailure { try PairingStore.removePeer(legacy) }
try check(PairingStore.peers().map(\.key) == [legacy], "failed iPad cleanup must preserve the saved key")
PairingStore.failedWrite = nil
try PairingStore.removePeer(legacy)
do {
    try PairingStore.change(.route(learned), for: legacy)
    preconditionFailure("late route updates must be rejected")
} catch PairingError.invalidMessage {}
try check(PairingStore.peers().isEmpty, "late callbacks cannot restore a removed route")
try check(PairingStore.pending(excluding: PairingStore.peers()) == nil &&
          PairingStore.pendingWiFi().map(\.key) == [other.key], "iPad revocation must survive reload")
try PairingStore.promoteWiFi(other.key)
try check(PairingStore.peers().first?.sharedInputUID == nil, "pairing cannot authorize microphone capture")
try PairingStore.change(.sharedInput("usb-input"), for: other.key)
try PairingStore.change(.name("Updated"), for: other.key)
try check(PairingStore.peers().first?.sharedInputUID == "usb-input", "grant follows the pairing and exact input")
try PairingStore.change(.sharedInput(nil), for: other.key)
try check(PairingStore.peers().first?.sharedInputUID == nil, "revocation must survive reload")
print("Mac 配对存储通过：提交、清理失败、重试、恢复和单设备撤销。")
'''

with tempfile.TemporaryDirectory(prefix="shenglin-mac-pairing-") as temporary:
    path = Path(temporary)
    source = path / "main.swift"
    ipad = r'''
let mac = Data(repeating: 4, count: 32)
let old: [String: Any] = ["key": mac.base64EncodedString(), "name": "Old Mac",
                          "expiresAt": Date().addingTimeInterval(90).timeIntervalSinceReferenceDate]
PairingStore.values["ShenglinPendingPeerV3"] = try JSONSerialization.data(withJSONObject: old)
let paired = try PairingStore.promotePending(mac)
check(paired.platform == .mac && paired.localRole == .responder, "legacy iPad pairing")
check(PairingStore.values["ShenglinPairedPeersV3"] != nil, "iPad account")
_ = try PairingStore.change(.share(.speaker, true), for: mac)
try PairingStore.stageWiFi(wifi)
try PairingStore.promoteWiFi(wifi.key)
do {
    _ = try PairingStore.change(.share(.speaker, true), for: wifi.key)
    preconditionFailure("Android cannot request Mac speaker access")
} catch PairingError.invalidMessage {}
_ = try PairingStore.change(.share(.microphone, true), for: wifi.key)
do {
    try PairingStore.change(.remoteDucking(true), for: wifi.key)
    preconditionFailure("Only a Mac can request remote ducking")
} catch PairingError.invalidMessage {}
check(paired.directControlPort == DirectAudioAddress.firstControlPort && paired.directAudioPort == DirectAudioAddress.firstPort,
      "pairing assigns both ports")
check(paired.remoteDucking == nil && paired.microphoneShared == nil && paired.speakerShared == nil, "no implicit grants")
try PairingStore.change(.remoteDucking(true), for: mac)
PairingStore.failedWrite = "ShenglinPairedPeersV3"
try expectWriteFailure { try PairingStore.change(.remoteDucking(false), for: mac) }
PairingStore.failedWrite = nil
let revoked = try PairingStore.change(.share(.microphone, false), for: mac)
check(revoked.directControlPort == paired.directControlPort && revoked.remoteDucking == true &&
      revoked.directAudioPort == paired.directAudioPort && revoked.speakerShared == true,
      "failed writes and unrelated revocation preserve other grants")
let remaining = try PairingStore.removePeer(wifi.key)
check(remaining.count == 1 && remaining[0].sharedAudio == [.speaker], "unrelated grants must survive removal")
print("iPad 配对存储通过：旧记录、逐设备授权和单设备撤销。")
'''
    for platform, checks in [("macOS", probe), ("iOS", probe.split("let other =")[0] + ipad)]:
        variant = store.replace("#if os(macOS)", "#if false").replace("#if !os(macOS)", "#if true") if platform == "iOS" else store
        source.write_text(variant + peer_types + checks)
        executable = path / "check"
        subprocess.run(["swiftc", "-j1", root / "Shared/Localization.swift", str(source), "-o", str(executable)], check=True)
        subprocess.run([str(executable)], check=True)

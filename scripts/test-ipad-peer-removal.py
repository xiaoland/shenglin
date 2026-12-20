#!/usr/bin/env python3
"""Exercise the real iPad removal handler with an isolated failing/successful Keychain boundary."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
server = (root / 'iPad/BLEServer.swift').read_text()
handler = server[server.index('    var isPaired:'):server.index('    @Published private(set) var peerRemovalError')]
handler += server[server.index('    private func refreshSpace('):server.index('    private func refreshDisplays()')]
handler += server[server.index('    func removePeer('):server.index('    func restoreNow()')]
source = r'''import Foundation
struct Peer { let key: Data }
struct Proof {
 let key: Data
 var evidence: Self { self }
 var verified = true
 var verifiedKey: Data? { verified ? key : nil }
 var ack: Data?
}
struct SpaceGate {
 func allows(_ mode: Bool, ble: Bool, wifi: Bool, at: Int64) -> Bool { ble || wifi }
}
enum Change { case updated, ended(manual: Bool) }
final class Ledger {
 var removed = [String]()
 func stopResponding(to source: String, at: Int64) -> Change {
  removed.append(source)
  return .updated
 }
}
struct Volume { func release(manual: Bool) {} }
final class Link {
 let inScope = true
 var stopped = false
 var onStop: (() -> Void)?
 func stop() { stopped = true; onStop?() }
}
final class AudioSharing { var keys: [Data]?; func update(peers: [Peer]) { keys = peers.map(\.key) } }
enum PairingStore {
 static var failure = false
 static var remaining: [Peer] = []
 static func removePeer(_ key: Data) throws -> [Peer] {
  if failure { throw NSError(domain: "Keychain", code: -1) }
  return remaining
 }
}
final class Probe {
 let microphone = AudioSharing()
 let speaker = AudioSharing()
 var pairedPeers: [Peer] = []
 let enabled = true, spaceMode = false
 let peerLedger = Ledger()
 var volume: Volume?
 var wifiPeers: [String: Link] = [:]
 var wifiIssues: [String: String] = [:]
 var controlLinks = [String: Link]()
 var cleared = [String]()
 func clearRemoteDemand(_ id: String) { cleared.append(id) }
 var wifiVerified = true
 var subscribed = Set<UUID>()
 var bleSessions: [UUID: Proof] = [:]
 func tick() { refreshSpace() }
 var readSnapshots: [UUID: Data] = [:]
 var spaceGates: [String: SpaceGate] = [:]
 var peerRemovalError: String?
 var refreshed = 0
 func sourceID(for key: Data) -> String { key.base64EncodedString() }
 func refreshDisplays() { refreshed += 1 }
 func publishLocalState() {}
 func publishWiFiState() {}
'''+handler+r'''
}
let android = Peer(key: Data([1])), mac = Peer(key: Data([2]))
let a = android.key.base64EncodedString(), m = mac.key.base64EncodedString()
let aCentral = UUID(), mCentral = UUID()
let aLink = Link(), mLink = Link()
let probe = Probe()
probe.pairedPeers = [android, mac]
probe.microphone.update(peers: probe.pairedPeers)
probe.speaker.update(peers: probe.pairedPeers)
probe.wifiPeers = [a:aLink, m:mLink]
probe.bleSessions = [aCentral:Proof(key: android.key), mCentral:Proof(key:mac.key)]
probe.readSnapshots = [aCentral:Data([1]),mCentral:Data([2])]
probe.spaceGates = [a:SpaceGate(),m:SpaceGate()]
PairingStore.failure = true
probe.removePeer(a)
assert(probe.pairedCount == 2 && probe.pairedPeers.map(\.key) == [android.key,mac.key])
assert(probe.microphone.keys == [android.key,mac.key] && probe.speaker.keys == [android.key,mac.key])
assert(!aLink.stopped && !mLink.stopped && probe.refreshed == 0 && probe.peerLedger.removed.isEmpty)
assert(probe.bleSessions.count == 2 && probe.peerRemovalError != nil)
PairingStore.failure = false; PairingStore.remaining = [mac]
probe.removePeer(a)
assert(probe.pairedCount == 1 && probe.pairedPeers.map(\.key) == [mac.key] && probe.isPaired)
assert(aLink.stopped && !mLink.stopped && probe.wifiPeers[m] === mLink)
assert(probe.wifiPeers[a] == nil && probe.peerLedger.removed == [a])
assert(probe.bleSessions[aCentral] == nil && probe.bleSessions[mCentral]?.key == mac.key)
assert(probe.readSnapshots[aCentral] == nil && probe.readSnapshots[mCentral] != nil)
assert(probe.spaceGates[a] == nil && probe.spaceGates[m] != nil)
assert(probe.refreshed == 1 && probe.peerRemovalError == nil)
assert(probe.speaker.keys == [mac.key] && probe.microphone.keys == [mac.key])
probe.subscribed.insert(mCentral)
probe.bleSessions[mCentral]?.ack = Data([2])
probe.bleSessions[mCentral]?.verified = false
probe.tick()
assert(probe.bleSessions[mCentral] != nil && probe.bleSessions[mCentral]?.ack == nil)
assert(probe.readSnapshots[mCentral] == nil && probe.bleSessions[mCentral]?.verifiedKey == nil)
probe.subscribed.remove(mCentral)
probe.tick()
assert(probe.bleSessions.isEmpty)
let control = Link()
control.onStop = { probe.clearRemoteDemand(m) }
probe.controlLinks = [m:control]
PairingStore.failure = true
probe.removePeer(m)
assert(!control.stopped && probe.cleared.isEmpty)
PairingStore.failure = false
PairingStore.remaining = []
probe.removePeer(m)
assert(control.stopped && probe.controlLinks.isEmpty && probe.cleared == [m])
print("iPad 单设备取消配对：存储失败保留关系，成功仅撤销指定设备，其他配对和链路保留。")
'''
with tempfile.TemporaryDirectory() as temp:
    path = Path(temp)
    (path / 'main.swift').write_text(source)
    subprocess.run(['swiftc', root / 'Shared/Localization.swift', str(path / 'main.swift'), '-o', str(path / 'check')], check=True)
    subprocess.run([str(path / 'check')], check=True)

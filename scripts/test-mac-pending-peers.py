#!/usr/bin/env python3
"""Exercise staging, expiration and promotion with isolated storage and links."""
from pathlib import Path
import subprocess
import tempfile

model = (Path(__file__).resolve().parents[1] / "MacGUI/AppModel.swift").read_text()
handler = model[model.index("    private func stagePeer("):model.index("    private var localActivity:")]
handler = handler.replace("private func ", "func ").replace("Date()", "now")
detach = model[model.index("    private func detach("):model.index("    private func releaseDemand(")]
pairing = model[model.index("    func beginDeviceDiscovery("):model.index("    private func expirePendingPairing(")]
assert "try self?.stagePeer(peer)" in pairing
assert "startLANPairing().offer()" in pairing and "startLANPairing().browse()" in pairing

source = r'''import Foundation
struct PairedPeer { let key: Data }
final class PeerSession {
    enum Activation { case active, waitingForLink }
    let id: String
    var peer: PairedPeer
    var ble: String?
    var activation: Activation
    var stopped = false
    init(_ peer: PairedPeer, _ activation: Activation) {
        self.id = peer.key.base64EncodedString()
        self.peer = peer
        self.activation = activation
    }
    func activate(_ saved: PairedPeer) { peer = saved; activation = .active }
    func stop() { stopped = true }
}
enum PairingStore {
    static var pending = [PairedPeer]()
    static var saved = [PairedPeer]()
    static var pendingReads = 0
    static var savedReads = 0
    static func stageWiFi(_ peer: PairedPeer) throws { pending.append(peer) }
    static func pendingWiFi() throws -> [PairedPeer] { pendingReads += 1; return pending }
    static func peers() throws -> [PairedPeer] { savedReads += 1; return saved }
}
final class Probe {
    var sessions = [String: PeerSession]()
    var lastPendingMacCheck = Date(timeIntervalSince1970: 1000)
    var now = Date(timeIntervalSince1970: 1100)
    var errorMessage: String?
    var released = [String]()
    var activated = [String]()
    var direct = [String]()
    var refreshed = 0
    var sharingRefreshes = 0
    func refreshSharing() { sharingRefreshes += 1 }
    func startPeer(_ peer: PairedPeer, activation: PeerSession.Activation) {
        let session = PeerSession(peer, activation)
        sessions[session.id] = session
    }
    func startBluetooth(_ session: PeerSession) { session.ble = session.id; activated.append(session.id) }
    func configureDirect(_ session: PeerSession) { direct.append(session.id) }
    func releaseDemand(_ id: String) { released.append(id) }
    func refreshDisplays() { refreshed += 1 }
    func refreshSpace() {}
''' + handler + detach + r'''}
let p = Probe()
let active = PairedPeer(key: Data([1])), expired = PairedPeer(key: Data([2])), saved = PairedPeer(key: Data([3]))
PairingStore.pending = [active]
p.expirePendingMacPeers()
assert(PairingStore.pendingReads == 0 && PairingStore.savedReads == 0)
PairingStore.pending = []
for peer in [active, expired, saved] { try p.stagePeer(peer) }
let a = p.sessions[active.key.base64EncodedString()]!
let e = p.sessions[expired.key.base64EncodedString()]!
let s = p.sessions[saved.key.base64EncodedString()]!
for (seconds, reads) in [(1004.9, 0), (1005.0, 1), (1009.9, 1), (1010.01, 2)] {
    p.now = Date(timeIntervalSince1970: seconds)
    p.expirePendingMacPeers()
    assert(PairingStore.pendingReads == reads && PairingStore.savedReads == 0)
    assert(p.sessions.count == 3 && !a.stopped && !s.stopped && !e.stopped)
}
PairingStore.pending = [active]
PairingStore.saved = [saved]
p.now = Date(timeIntervalSince1970: 1100)
p.expirePendingMacPeers()
assert(e.stopped && p.sessions[e.id] == nil && p.released == [e.id] && p.refreshed == 1)
assert(p.sessions[a.id] === a && !a.stopped && a.activation == .waitingForLink)
assert(p.sessions[s.id] === s && !s.stopped && s.activation == .active && p.activated == [s.id])
assert(p.direct == [s.id])
p.now = Date(timeIntervalSince1970: 1110)
p.expirePendingMacPeers()
assert(p.direct == [s.id] && p.activated == [s.id] && p.sharingRefreshes == 1)
print("Mac 待激活配对的检查间隔、到期清理和外部激活检查通过。")
'''
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    (path / "main.swift").write_text(source)
    subprocess.run(["swiftc", Path(__file__).resolve().parents[1] / "Shared/Localization.swift", path / "main.swift", "-o", path / "check"], check=True)
    subprocess.run([path / "check"], check=True)

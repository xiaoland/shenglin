#!/usr/bin/env python3
"""A failed save must keep the session, both links and demand intact."""
from pathlib import Path
import subprocess
import tempfile

model = (Path(__file__).resolve().parents[1] / "MacGUI/AppModel.swift").read_text()
handler = model[model.index("    func removePeer("):model.index("    private func acceptPeerAck(")]
stop = model[model.index("    func stop()"):model.index("\n}", model.index("    func stop()"))]
source = '''import Foundation
struct Peer { let key: Data }
final class Link { var stopped = false; func stop() { stopped = true } }
final class PeerSession {
    let id: String
    let peer: Peer
    var pending = false
    var ble: Link? = Link(), lan: Link? = Link(), control: Link? = Link()
    init(_ id: String) { self.id = id; peer = Peer(key: Data(id.utf8)) }
''' + stop + '''}
struct Change { let ended = false }
final class Ledger {
    struct Record { let validUntil = 100 }
    var records = ["android": Record(), "pad": Record()]
    var removed = [String]()
    func stopResponding(to id: String, at: Int64) -> Change { removed.append(id); return Change() }
}
enum PairingStore {
    static var fail = true
    static func removePeer(_ key: Data) throws { if fail { throw NSError(domain:"test",code:1) } }
}
final class Probe {
    var sessions = [String: PeerSession]()
    var errorMessage: String?, lastAction = "before"
    let peerLedger = Ledger()
    func persistPeerLedger() {}
    func updateOutputQuiet() {}
    func refreshDisplays() {}
''' + handler + '''}
let p = Probe(), android = PeerSession("android"), pad = PeerSession("pad")
p.sessions = [android.id: android, pad.id: pad]
p.removePeer(android.id)
assert(p.sessions.count == 2 && p.peerLedger.removed.isEmpty && p.lastAction == "before")
assert(!android.ble!.stopped && !android.lan!.stopped && !android.control!.stopped)
PairingStore.fail = false
pad.pending = true
p.removePeer(pad.id)
p.removePeer(android.id)
assert(android.ble!.stopped && android.lan!.stopped && android.control!.stopped && p.sessions[android.id] == nil)
assert(!pad.ble!.stopped && !pad.lan!.stopped && p.sessions[pad.id] === pad)
assert(p.peerLedger.removed == [android.id])
print("Mac 取消配对存储失败、单设备撤销和待验证设备保护检查通过。")
'''
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    (path / "main.swift").write_text(source)
    subprocess.run(["swiftc", Path(__file__).resolve().parents[1] / "Shared/Localization.swift", path / "main.swift", "-o", path / "check"], check=True)
    subprocess.run([path / "check"], check=True)

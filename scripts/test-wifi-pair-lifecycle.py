#!/usr/bin/env python3
from pathlib import Path
import subprocess,tempfile
root=Path(__file__).resolve().parents[1];s=(root/'Shared/WiFiPairing.swift').read_text()
helper=s[s.index('func isLocalPairAdvertisement'):s.index('@MainActor public final class WiFiPairing')]
source='''import Foundation
import Network
'''+helper+'''
assert(isLocalPairAdvertisement(.bonjour(NWTXTRecord(["instance":"this-device"])), localID:"this-device"))
assert(!isLocalPairAdvertisement(.bonjour(NWTXTRecord(["instance":"same-name-other-device"])), localID:"this-device"))
assert(!isLocalPairAdvertisement(.bonjour(NWTXTRecord()), localID:"this-device"))
assert(!isLocalPairAdvertisement(.none, localID:"this-device"))
final class Session {
 var mode: Int? = 1
 var stopped: Bool { mode == nil }
 var endpoints = ["A":1]
 var phase = PairingPhase.searching([NearbyPairingPeer(id:"A", name:"A")])
 var statuses=[WiFiPairStatus]()
 var timer: Timer?
 var socket: Socket?
 class Socket { func close() {} }
''' + s[s.index('    public func stop()'):s.rindex('\n}')] + '''

 func onStatus(_ s:WiFiPairStatus){statuses.append(s)}
 func expired(){
'''
start=s.index('guard let self, !self.stopped else { return }',s.index('timer = Timer.scheduledTimer'))
end=s.index('\n            }',start)
body=s[start:end].replace('guard let self, !self.stopped else { return }','guard !self.stopped else { return }')
source+=body+'''
 }
}
let cancelled=Session();cancelled.stop();cancelled.expired();assert(cancelled.statuses.isEmpty)
let active=Session();active.expired();assert(active.stopped && active.statuses == [.expired])
assert(!active.phase.active && active.phase.devices.isEmpty && active.endpoints.isEmpty)
assert(cancelled.phase.devices.isEmpty && cancelled.endpoints.isEmpty)
assert(PairingPhase.enteringCode("A").awaitingCode && !PairingPhase.verifying("A").awaitingCode)
assert(PairingPhase.offering("123456").code == "123456" && PairingPhase.failed.code == nil)
assert(WiFiPairStatus.message(WiFiPairStatus.expired.text) != .expired)
assert(WiFiPairStatus.message(WiFiPairStatus.disconnected.text) != .disconnected)
print("Pairing self-discovery and stale timeout boundaries passed")
'''
with tempfile.TemporaryDirectory() as td:
 p=Path(td);(p/'main.swift').write_text(source)
 subprocess.run(['swiftc',root/'Shared/Localization.swift',str(p/'main.swift'),'-o',str(p/'check')],check=True);subprocess.run([str(p/'check')],check=True)

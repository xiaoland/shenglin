#!/usr/bin/env python3
"""Compile unchanged shipping state methods with a fake media-volume boundary, without private API calls."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
volume = (root / 'iPad/Volume.swift').read_text()
server = (root / 'iPad/BLEServer.swift').read_text()
# Only replace platform I/O and persistence, as in the existing Mac presentation check.
result_type = volume[volume.index('enum VolumeResult'):volume.index('@MainActor final class VolumeCoordinator')]
volume_state = volume[volume.index('    private var snapshot:'):volume.index('    init?()')].replace('UserDefaults.standard', 'preferences')
volume_methods = volume[volume.index('    func setSpeakerVolume('):volume.rindex('\n}')].replace('UserDefaults.standard', 'preferences')
server_methods = server[server.index('    private func prepareForSharedInput('):server.index('    private func receivePeerUpdate(')].replace('UserDefaults.standard', 'preferences')
sharing = (root / 'iPad/AudioSharing.swift').read_text()
events = sharing[sharing.index('    private func handle('):sharing.index('    func selectInputs(')]
save = sharing[sharing.index('    private func saveEnabled('):sharing.index('    func update(peers:')].replace('UserDefaults.standard', 'preferences')
preference = sharing[sharing.index('    private var preference:'):sharing.index('    private(set) var selection')]
restore = next(line for line in sharing.splitlines() if 'enabled = UserDefaults.standard.bool' in line).replace('UserDefaults.standard', 'preferences')
source = r'''import Foundation
import AVFAudio
'''+result_type+r'''
@MainActor final class VolumeCoordinator {
 let preferences = UserDefaults(suiteName: "shenglin-output-boundary-test-\(UUID())")!
 let stateKey = "snapshot"
 var value: Float = 0.6
 var readFails = false
 var writeFails = false
 var routeID = "speaker"
 var writes = 0
'''+volume_state+r'''
 var isRestoring: Bool { restoreTimer != nil }
 var original: Float? { snapshot?.original }
 func current() -> Float? { readFails ? nil : value }
 private func route() -> String { routeID }
 private func write(_ value: Float) -> Bool {
   if writeFails { return false }
   self.value = value; writes += 1; return true
 }
 var timer: Timer? { restoreTimer }
 func step(_ timer: Timer) { restoreStep(timer) }
 func finishRamp() { for _ in 0..<8 { if let timer { step(timer) } } }
'''+volume_methods+r'''
}
@MainActor final class Receiver {
 let preferences = UserDefaults(suiteName: "shenglin-receiver-boundary-test-\(UUID())")!
 var volume: VolumeCoordinator? = VolumeCoordinator()
 var enabled = true
 let peerLedger = PeerDemandLedger()
 struct Microphone { var running = false }
 var microphone = Microphone()
 var recording: Bool? = false
 var lastAction = ""
 let key = Data(repeating: 7, count: 32)
 let deviceName = "iPad"
 init() { preferences.set(0.2, forKey: "targetVolume") }
 func sampleRecording() -> Bool? { recording }
 func request(revision: UInt64, at now: Int64) {
   let update = PeerQuietUpdate(origin: "mac", revision: revision, quiet: true,
                               validUntil: now + 20, key: key)
   _ = peerLedger.accept(update, from: "source", expectedOrigin: "mac", key: key, at: now)
 }
 func end(at now: Int64) -> String {
   let change = peerLedger.stopResponding(at: now)
   return coordinateOutput(at: now, change: change).rawValue
 }
 func after(_ change: RustQuietChange, at now: Int64) -> String { coordinateOutput(at: now, change: change.transition).rawValue }
 func tick(_ now: Int64) -> String { observeManualTakeover(at: now); return coordinateOutput(at: now).rawValue }
 func direct(_ now: Int64) -> String { coordinateOutput(at: now).rawValue }
 func speaker(_ value: Float, at now: Int64) { setSpeakerVolume(value, at: now) }
 func prepare(_ now: Int64) throws { try prepareForSharedInput(at: now) }
'''+server_methods+r'''
}
@MainActor final class Capture: RemoteAudioStream {
 static let kind = PeerAudioKind.microphone
 var routeMatches = true
 var stops = 0
 func start() throws {}
 func stop() { stops += 1 }
}
@MainActor final class Playback: RemoteAudioStream {
 static let kind = PeerAudioKind.speaker
 var engine: AVAudioEngine?
 var fail = false
 var stops = 0
 func start() throws { if fail { throw audioFailure("启动失败") } }
 func stop() { stops += 1 }
}
enum UIApplication {
 static let didBecomeActiveNotification = Notification.Name("active")
 static let didEnterBackgroundNotification = Notification.Name("background")
}
enum AVAudioSession {
 static let routeChangeNotification = Notification.Name("route")
 static let interruptionNotification = Notification.Name("interruption")
 enum InterruptionType: UInt { case ended = 0, began = 1 }
}
let AVAudioSessionInterruptionTypeKey = "type"
typealias MicrophoneCapture = Capture
typealias SpeakerPlayback = Playback

@MainActor final class Sharing {
 let preferences: UserDefaults
 let kind: PeerAudioKind
 let session = RemoteAudioSession(prepareCapture: {}, changed: { _ in })
 var running: Bool { session.client(for: kind) != nil }
 var enabled = false, interrupted = false
'''+preference+r'''
 init(_ kind: PeerAudioKind, _ preferences: UserDefaults) {
   self.kind = kind
   self.preferences = preferences
'''+restore+r'''
 }
 func toggle(_ value: Bool) { saveEnabled(value) }
 func notify(_ name: Notification.Name, type: UInt = 0) {
   handle(Notification(name: name, userInfo: [AVAudioSessionInterruptionTypeKey: type]))
 }
 func stopStream() { if let id = session.client(for: kind) { session.stop(id) } }
 func beginHandoff() {}
 func endHandoff() {}
 func reconcile(message: LocalizedStatus? = nil) {}
'''+events+save+r'''
}
@main struct Check {
 @MainActor static func main() throws {
   let suite = "shenglin-audio-settings-\(UUID())"
   let prefs = UserDefaults(suiteName: suite)!
   defer { prefs.removePersistentDomain(forName: suite) }
   let input = Sharing(.microphone, prefs), output = Sharing(.speaker, prefs)
   assert(!input.enabled && !output.enabled)
   input.toggle(true)
   assert(!Sharing(.speaker, prefs).enabled)
   output.toggle(true)
   let capture = try input.session.start(Capture(), for: UUID())
   capture.routeMatches = false
   input.notify(AVAudioSession.routeChangeNotification)
   assert(capture.stops == 1 && input.enabled)
   _ = try output.session.start(Playback(), for: UUID())
   for feature in [input, output] {
     feature.notify(AVAudioSession.interruptionNotification, type: 1)
     assert(feature.interrupted && !feature.running && feature.enabled)
     feature.notify(AVAudioSession.interruptionNotification)
     assert(!feature.interrupted && Sharing(feature.kind, prefs).enabled)
   }
   input.toggle(false)
   assert(!Sharing(.microphone, prefs).enabled && Sharing(.speaker, prefs).enabled)
   print("通过：iPad 共享偏好独立保存，切换路由与系统中断结束音频流并保留开关。")
   let pad = Receiver(), level = pad.volume!
   pad.request(revision: 1, at: 100)
   assert(pad.tick(100) == "applied")
   level.writeFails = true
   pad.speaker(0.4, at: 101)
   assert(!pad.peerLedger.manualTakeover && level.hasSnapshot)
   level.writeFails = false
   pad.speaker(.nan, at: 101)
   assert(!pad.peerLedger.manualTakeover && level.value == 0.2)
   pad.speaker(0.4, at: 102)
   assert(pad.peerLedger.manualTakeover && !level.hasSnapshot)
   _ = pad.tick(103); _ = pad.end(at: 104)
   assert(level.value == 0.4)
   pad.request(revision: 2, at: 106)
   _ = pad.tick(106)
   assert(pad.end(at: 107) == "restoring")
   pad.speaker(0.125, at: 108)
   level.finishRamp()
   assert(level.value == 0.125 && !level.isRestoring && !level.hasSnapshot)

   for manual in [false, true] {
     let next = Receiver(), v = next.volume!
     v.value = 0.1
     next.request(revision: 1, at: 100)
     assert(next.tick(100) == "alreadyBelowTarget")
     v.value = 0.7
     if manual { _ = next.tick(101); assert(next.peerLedger.manualTakeover) }
     let update = PeerQuietUpdate(origin: "mac", revision: 2, quiet: true, validUntil: 141, key: next.key)
     let change = next.peerLedger.accept(update, from: "source", expectedOrigin: "mac", key: next.key, at: 121)
     assert(next.after(change, at: 121) == "applied")
     assert(!next.peerLedger.manualTakeover && v.original == 0.7)
   }

   let a = Receiver(), va = a.volume!
   a.request(revision: 1, at: 100)
   assert(a.tick(100) == "applied" && abs(va.value - 0.2) < 0.001)
   a.recording = true; va.writeFails = true
   assert(a.tick(101) == "restoreFailed")
   assert(va.original == 0.6 && !a.peerLedger.manualTakeover)
   va.writeFails = false
   assert(a.tick(102) == "protectedLocal" && va.value == 0.6)
   va.value = 0.7; assert(a.tick(103) == "alreadyRestored")
   a.recording = false; _ = a.tick(104)
   assert(a.peerLedger.manualTakeover && va.value == 0.7)
   _ = a.end(at: 105); assert(va.value == 0.7)

   let b = Receiver(), vb = b.volume!
   b.request(revision: 1, at: 100); _ = b.tick(100)
   assert(b.end(at: 101) == "restoring")
   vb.value = 0.5
   // processPeerUpdate checks manual before accepting, when no request is yet active.
   b.request(revision: 2, at: 102)
   assert(b.direct(102) == "preservedManualOrRoute")
   assert(b.peerLedger.manualTakeover && vb.value == 0.5)
   _ = b.tick(103); assert(vb.value == 0.5)

   let c = Receiver(), vc = c.volume!
   vc.value = 0.1; c.request(revision: 1, at: 100)
   assert(c.tick(100) == "alreadyBelowTarget" && vc.writes == 0)
   vc.value = 0.5; _ = c.tick(101)
   assert(c.peerLedger.manualTakeover && vc.value == 0.5 && vc.writes == 0)

   let d = Receiver(), vd = d.volume!
   d.request(revision: 1, at: 100); _ = d.tick(100)
   d.recording = nil; assert(d.tick(101) == "unknown" && vd.value == 0.6)
   d.recording = false; assert(d.tick(102) == "applied" && vd.original == 0.6)
   vd.readFails = true; assert(d.end(at: 103) == "readFailed" && vd.hasSnapshot)
   vd.readFails = false; assert(d.tick(104) == "restoring")
   vd.finishRamp(); assert(abs(vd.value - 0.6) < 0.001 && !vd.hasSnapshot)

   let e = Receiver(), ve = e.volume!
   e.request(revision: 1, at: 100); _ = e.tick(100)
   assert(e.end(at: 101) == "restoring" && ve.isRestoring)
   assert(ve.restoreNow() == .restored)
   assert(!ve.isRestoring && !ve.hasSnapshot && ve.value == 0.6)
   let h = Receiver(), vh = h.volume!
   h.request(revision: 1, at: 100); _ = h.tick(100)
   assert(h.end(at: 101) == "restoring")
   let oldTimer = vh.timer!
   vh.step(oldTimer)
   assert(h.tick(102) == "alreadyRestored" && vh.timer === oldTimer)
   h.request(revision: 2, at: 103)
   assert(h.tick(103) == "applied" && !vh.isRestoring)
   assert(h.end(at: 104) == "restoring")
   let before = vh.writes
   vh.step(oldTimer)
   assert(vh.writes == before && vh.timer !== oldTimer)
   vh.finishRamp()
   assert(vh.writes == before + 8 && abs(vh.value - 0.6) < 0.001 && !vh.hasSnapshot)

   let j = VolumeCoordinator()
   assert(j.lower(to: 0.4) == .applied && j.original == 0.6)
   j.writeFails = true
   assert(j.lower(to: 0.2) == .setFailed && j.original == 0.6 && j.value == 0.4)
   j.writeFails = false
   assert(j.lower(to: 0.2) == .applied && j.original == 0.6)
   assert(j.restoreNow() == .restored && j.value == 0.6)
   assert(j.preferences.data(forKey: j.stateKey) == nil)
   j.value = 0.1
   assert(j.lower(to: 0.2) == .alreadyBelowTarget)
   _ = j.release(manual: false)
   j.value = 0.8
   assert(j.lower(to: 0.3) == .applied && j.original == 0.8)
   j.routeID = "headphones"
   assert(j.release(manual: false) == .preservedManualOrRoute && !j.hasSnapshot)
   let f = Receiver(), vf = f.volume!
   var routes = [PeerAudioKind]()
   let session = RemoteAudioSession(prepareCapture: { try f.prepare(100) }, changed: { routes.append($0) })
   let first = UUID(), second = UUID()
   let mic = try session.start(Capture(), for: first)
   assert((try? session.start(Playback(), for: second)) == nil)
   assert((try? session.start(Capture(), for: second)) == nil)
   session.stop(second)
   assert(session.client(for: .microphone) == first && mic.stops == 0)
   session.stop(first)
   vf.value = 0.7
   f.request(revision: 1, at: 100)
   assert(f.tick(100) == "applied" && vf.original == 0.7)
   let failed = Playback()
   failed.fail = true
   assert((try? session.start(failed, for: first)) == nil)
   assert(failed.stops == 1 && session.client(for: .speaker) == nil)
   let player = try session.start(Playback(), for: second)
   let writes = vf.writes
   assert((try? session.start(Capture(), for: first)) == nil)
   assert((try? session.start(Playback(), for: first)) == nil)
   session.stop(first)
   assert(vf.writes == writes && player.stops == 0 && session.client(for: .speaker) == second)
   session.stop(second)
   vf.writeFails = true
   assert((try? session.start(Capture(), for: first)) == nil && vf.hasSnapshot)
   vf.writeFails = false
   _ = try session.start(Capture(), for: first)
   assert(vf.value == 0.7 && !vf.hasSnapshot && player.stops == 1)
   session.stop(first)
   assert(routes == [.microphone, .microphone, .speaker, .speaker, .speaker, .microphone, .microphone])

   let g = Receiver(), vg = g.volume!
   g.request(revision: 1, at: 100); _ = g.tick(100)
   vg.value = 0.8
   try g.prepare(101)
   assert(g.peerLedger.manualTakeover && vg.value == 0.8)
   _ = g.tick(102)
   assert(vg.value == 0.8)
   print("通过：iPad 音频会话双向互斥、延迟释放、启动回滚、跨轮音量、采集前用户接管。")
   print("通过：iPad 暂停恢复失败重试、暂停期间手调、恢复中手调、新请求、低于目标基线、未知状态及到期恢复。")
 }
}
'''
with tempfile.TemporaryDirectory(prefix='shenglin-ipad-output-') as directory:
    target = Path(directory)
    swift = target / 'Check.swift'
    swift.write_text(source)
    subprocess.run([str(root / 'scripts/build-rust-core.sh'), 'macos'], check=True)
    subprocess.run(['swiftc', root / 'Shared/Localization.swift', '-I', str(root / 'local/rust-bindings/swift'),
                    str(root / 'local/rust-bindings/swift/ShenglinRust.swift'),
                    str(root / 'local/rust-target/aarch64-apple-darwin/release/libshenglin_core.a'), '-lc++', '-parse-as-library', str(root / 'Shared/Protocol.swift'),
                    str(root / 'Shared/PeerState.swift'), str(root / 'Shared/PairingProtocol.swift'),
                    str(root / 'Shared/AudioPacketBuffer.swift'), str(root / 'Shared/SpeakerOpus.swift'),
                    str(root / 'Shared/WiFiPeer.swift'),
                    str(root / 'Shared/PeerAudioConnection.swift'), str(root / 'iPad/RemoteAudioSession.swift'),
                    str(swift), '-o', str(target / 'check')], check=True)
    subprocess.run([str(target / 'check')], check=True)

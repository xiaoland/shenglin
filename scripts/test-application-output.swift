import AppKit
import CoreAudio
import Foundation

// Only the external observation/store dependencies are substituted. The relay buffer function,
// BrowserAdapter validation and Native Messaging parser compile from the shipping source files.
func sourceIdentities(pid: pid_t) -> Set<String> { [] }
func executablePath(pid: pid_t) -> String? { nil }
struct CaptureDiagnostics: Codable {}
enum PeerPlatform: String, Codable { case mac, ipad }
enum ExclusionStore {
    static let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shenglin-test/exclusions.json")
}

// Core Audio and the old settings live entirely in the fixture during recovery.
enum MacPreferences {
    static let defaults = UserDefaults(suiteName: "Shenglin.OutputChecks.\(UUID())")!
}
private var level: Float = 0.2
private var writable = true
private var writeStatus = noErr
func AudioObjectGetPropertyData(_ object: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>,
    _ qualifierSize: UInt32, _ qualifier: UnsafeRawPointer?, _ size: UnsafeMutablePointer<UInt32>,
    _ output: UnsafeMutableRawPointer) -> OSStatus {
    switch address.pointee.mSelector {
    case kAudioHardwarePropertyDefaultOutputDevice: output.storeBytes(of: 42, as: AudioObjectID.self)
    case kAudioDevicePropertyDeviceUID:
        output.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee = .passRetained("local" as CFString)
    case kAudioDevicePropertyVolumeScalar: output.storeBytes(of: level, as: Float.self)
    default: return -1
    }
    return noErr
}
func AudioObjectIsPropertySettable(_ object: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>,
    _ result: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
    result.pointee = DarwinBoolean(writable)
    return noErr
}
func AudioObjectSetPropertyData(_ object: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>,
    _ qualifierSize: UInt32, _ qualifier: UnsafeRawPointer?, _ size: UInt32, _ value: UnsafeRawPointer) -> OSStatus {
    assert(object == 42 && address.pointee.mSelector == kAudioDevicePropertyVolumeScalar)
    assert(address.pointee.mScope == kAudioDevicePropertyScopeOutput && size == 4)
    if writeStatus == noErr { level = value.load(as: Float.self) }
    return writeStatus
}

@main struct OutputCheck {
    @MainActor static func checkRecovery() throws {
        let defaults = MacPreferences.defaults, key = "ShenglinMacQuietSnapshot"
        func save(_ route: String = "local") throws {
            defaults.set(try JSONEncoder().encode(QuietSnapshot(original: 0.7, applied: 0.2, route: route)), forKey: key)
        }
        try save("other")
        assert(LegacyOutputRecovery.recover() == nil && level == 0.2 && defaults.data(forKey: key) == nil)
        writable = false
        try save()
        assert(LegacyOutputRecovery.recover() == nil && level == 0.2 && defaults.data(forKey: key) == nil)
        writable = true
        writeStatus = -1
        try save()
        assert(LegacyOutputRecovery.recover() != nil && level == 0.2 && defaults.data(forKey: key) != nil)
        writeStatus = noErr
        assert(LegacyOutputRecovery.recover() == nil && level == 0.7 && defaults.data(forKey: key) == nil)
        try save()
        level = 0.5
        assert(LegacyOutputRecovery.recover() == nil && level == 0.5 && defaults.data(forKey: key) == nil)
    }

    @MainActor static func main() throws {
        try checkRecovery()
        let decoder = JSONDecoder()
        let request = try decoder.decode(ControlRequest.self, from: Data(#"{"command":"microphone.remote.gain","value":"abc","gain":2}"#.utf8))
        precondition(request.command == .gain && request.value == "abc" && request.gain == 2)
        let unknown = try decoder.decode(ControlRequest.self, from: Data(#"{"command":"microphone.remote.new"}"#.utf8))
        precondition(unknown.command == .unknownMicrophone)
        let encoded = try JSONEncoder().encode(ControlRequest(command: .stopAgent))
        precondition(String(decoding: encoded, as: UTF8.self) == #"{"command":"microphone.agent.stop"}"#)
        let response = try decoder.decode(ControlResponse.self, from: JSONEncoder().encode(ControlResponse(message: "OK")))
        precondition(response.ok && response.message == "OK" && response.status == nil)

        let source: [Float] = [0.002, -0.002, 0.001, -0.001]
        var destination = [Float](repeating: 9, count: 4)
        source.withUnsafeBytes { input in
            destination.withUnsafeMutableBytes { output in
                var a = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: UnsafeMutableRawPointer(mutating: input.baseAddress)))
                var b = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: output.baseAddress))
                assert(applyOutputGain(&a, &b, gain: 0.2))
                assert(abs(output.load(as: Float.self) - 0.0004) < 1e-9)
                assert(applyOutputGain(&a, &b, gain: 0))
                assert(output.load(as: Float.self) == 0)
                assert(!applyOutputGain(&a, &b, gain: .nan))
                b.mBuffers.mNumberChannels = 1
                assert(!applyOutputGain(&a, &b, gain: 0.2))
                assert(output.load(as: Float.self) == 0)
            }
        }
        assert(source[0] == 0.002)
        assert(isBrowser(["bundle:net.imput.helium", "path:/helper"]))
        assert(isBrowser(["bundle:com.google.Chrome.beta"]))
        assert(!isBrowser(["bundle:com.openai.chat"]))
        let route = OutputRoute(id: 1, uid: "local", volume: 0.7)
        let speaker = OutputRoute(id: 2, uid: OutputRoute.remoteSpeakerPrefix + "peer", volume: nil)
        let changed = OutputRoute(id: 1, uid: "local", volume: 0.6)
        let relay = ApplicationOutput()
        @discardableResult func update(_ local: Float?, _ remote: Float?, manual: Bool = false,
                                       started: Bool = false, route: () throws -> OutputRoute) -> String {
            relay.update(local: local, remote: remote, manualOverride: manual, remoteStarted: started,
                         protected: [], inputKnown: false, readRoute: route)
        }
        assert(update(0.25, 0.2) { route } == "unknown")
        assert(relay.round == .automatic(0.2, route) && relay.browserGain == 0.2)
        assert(update(0.25, nil) { speaker } == "outputRouted")
        assert(relay.browserGain == 0.25)
        assert(update(0.25, nil) { changed } == "preservedManual")
        update(nil, 0.1) { route }
        assert(relay.round == .manual && relay.browserGain == 1)
        update(0.25, 0.1, started: true) { route }
        assert(relay.round == .manual, "本机需求跨过了远端空档")
        update(nil, 0.1, started: true) { changed }
        assert(relay.round == .automatic(0.1, changed), "不能把旧轮接管带到新请求")
        update(nil, nil) { fatalError("空闲时读取了输出") }
        assert(relay.round == .idle && relay.browserGain == 1)
        update(nil, 0.1, manual: true) { route }
        assert(relay.round == .manual && relay.browserGain == 1)
        update(nil, nil) { fatalError() }
        update(0.4, nil) { route }
        assert(relay.round == .automatic(0.4, route))
        update(0.4, nil) { OutputRoute(id: 3, uid: "headphones", volume: nil) }
        assert(relay.round == .manual && relay.browserGain == 1)
        let adapter = BrowserAdapter(), id = UUID().uuidString
        try adapter.accept(BrowserSnapshot(connection: id, pages: [BrowserPage(id: "doc-a", role: "conversation", input: "active", controllable: false)]))
        assert(adapter.needsQuiet && adapter.known)
        adapter.expire(at: ProcessInfo.processInfo.systemUptime + 6)
        assert(!adapter.needsQuiet && adapter.pages.isEmpty)
        try adapter.accept(BrowserSnapshot(connection: id, pages: [BrowserPage(id: "doc-a", role: "conversation", input: "idle", controllable: false)]))
        assert(!adapter.needsQuiet && adapter.known)
        try adapter.accept(BrowserSnapshot(connection: id, pages: [BrowserPage(id: "doc-a", role: "conversation", input: "unknown", controllable: false)]))
        assert(!adapter.needsQuiet && !adapter.known)
        let background = BrowserPage(id: "doc-b", role: "background", input: "idle", controllable: true)
        for invalid in [BrowserSnapshot(connection: "", pages: []),
                        BrowserSnapshot(connection: id, pages: [background, background]),
                        BrowserSnapshot(connection: id, pages: [BrowserPage(id: "doc-c", role: "background", input: "active", controllable: true)]),
                        BrowserSnapshot(connection: id, pages: (0...64).map { BrowserPage(id: String($0), role: "background", input: "idle", controllable: true) })] {
            do { try adapter.accept(invalid); assertionFailure("必须拒绝无效网页快照") } catch {}
        }
        try adapter.accept(BrowserSnapshot(connection: id, pages: []))
        assert(!adapter.needsQuiet && adapter.known)
        print("通过：正式缓冲增益、零增益、格式拒绝、浏览器分组、网页状态、文档更换和容量边界。")
    }
}

import AppKit
import CoreAudio
import Foundation

// Only the external observation/store dependencies are substituted. The relay buffer function,
// BrowserAdapter validation and Native Messaging parser compile from the shipping source files.
func audioProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? { nil }
func sourceIdentities(pid: pid_t) -> Set<String> { [] }
func executablePath(pid: pid_t) -> String? { nil }
struct CaptureDiagnostics: Codable {}
enum PeerPlatform: String, Codable { case mac, ipad }
enum ExclusionStore {
    static let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shenglin-test/exclusions.json")
}

@main struct OutputCheck {
    @MainActor static func main() throws {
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
        var round = OutputRound()
        let route = OutputRoute(id: 1, uid: "local", volume: 0.7)
        let speaker = OutputRoute(id: 2, uid: OutputRoute.remoteSpeakerPrefix + "peer", volume: nil)
        let changed = OutputRoute(id: 1, uid: "local", volume: 0.6)
        let relay = ApplicationOutput()
        let action = round.decide(local: 0.25, remote: 0.2, manualOverride: false) { route }
        guard case .adjust(_, let gain) = action else { fatalError("未生成本机增益") }
        assert(gain == 0.2 && round.browserGain == gain)
        assert(relay.update(action, protected: [], inputKnown: false) == "unknown")
        assert(round.browserGain == gain)
        let routed = round.decide(local: 0.25, remote: nil, manualOverride: false) { speaker }
        assert(relay.update(routed, protected: [], inputKnown: true) == "outputRouted")
        assert(round.browserGain == 0.25)
        let manual = round.decide(local: 0.25, remote: nil, manualOverride: false) { changed }
        assert(relay.update(manual, protected: [], inputKnown: true) == "preservedManual")
        _ = round.decide(local: nil, remote: 0.1, manualOverride: false) { route }
        assert(round.manual && round.browserGain == 1)
        _ = round.decide(local: nil, remote: nil, manualOverride: false) { fatalError("空闲时读取了输出") }
        assert(!round.manual && round.browserGain == 1)
        _ = round.decide(local: nil, remote: 0.1, manualOverride: true) { route }
        assert(round.manual && round.browserGain == 1)
        _ = round.decide(local: nil, remote: nil, manualOverride: false)
        _ = round.decide(local: 0.4, remote: nil, manualOverride: false) { route }
        assert(round.browserGain == 0.4 && !round.manual)
        _ = round.decide(local: 0.4, remote: nil, manualOverride: false) {
            OutputRoute(id: 3, uid: "headphones", volume: nil)
        }
        assert(round.manual && round.browserGain == 1)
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

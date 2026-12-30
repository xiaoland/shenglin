#!/usr/bin/env python3
"""用可插拔的输入清单跑 Mac 共享端的实际列表、请求准入与撤销逻辑。"""
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
protocol = (root / "Shared/Protocol.swift").read_text()
sharing = (root / "MacGUI/MicrophoneSharing.swift").read_text()
source = protocol[protocol.index("public struct SharedInputs"):protocol.index("public struct DedicatedMicrophone")]
source += sharing[:sharing.index("    private func accept(")] + r"""
    private func accept(_ connection: NWConnection, peer: PairedPeer, direct: Bool) {}
    func request(_ source: String) -> PeerAudioConnection? {
        let id = UUID(), wire = PeerAudioConnection()
        clients[id] = ("peer", wire)
        do { _ = try start(id, uid: source); return wire }
        catch { close(id); return nil }
    }
    func check() {
        let all = SharedInputs(nil), two = SharedInputs(["usb", "back"])
        func update(_ ids: [String], _ selection: SharedInputs, _ expected: [String]) {
            PhysicalInputSource.ids = ids
            refresh(enabled: true, selection: selection)
            precondition(sharedInputs().map(\.id) == expected)
            precondition(paired.isEmpty == expected.isEmpty)
        }
        update(["front"], all, ["front"])
        update(["front", "usb", "back"], all, ["front", "usb", "back"])
        let front = request("front")!, usb = request("usb")!, back = request("back")!
        update(["front", "usb", "back"], two, ["usb", "back"])
        precondition(front.closed && !usb.closed && !back.closed && request("front") == nil)
        update(["front", "other", "back"], two, ["back"])
        precondition(usb.closed && !back.closed && request("usb") == nil && request("other") == nil)
        update(["front", "other"], two, [])
        precondition(back.closed && request("front") == nil)
        update(["front", "usb", "other"], two, ["usb"])
        precondition(request("usb") != nil && request("other") == nil)
        refresh(enabled: false, selection: two)
        precondition(clients.isEmpty && streams.isEmpty)
    }
}

struct PhysicalInputSource {
    static var ids: [String] = []
    let id: String
    var name: String { id }
    static func available() -> [Self] { ids.map(Self.init) }
}
struct PairedPeer {}
enum PairingStore { static func peers() throws -> [PairedPeer] { [PairedPeer()] } }
enum MicrophoneProtocol { static func peerID(_ peer: PairedPeer) -> String { "peer" } }
func L(_ text: String) -> String { text }
func audioFailure(_ message: String) -> Error { NSError(domain: message, code: 1) }
struct AudioListeners {
    enum Kind { case microphone }
    struct Binding { let peerID: String; let port: Int? }
    init(_ kind: Kind) {}
    func update(_ peers: [String: PairedPeer], accept: (NWConnection, PairedPeer, Binding) -> Void, failure: (String) -> Void) {}
}
class PeerAudioConnection {
    var closed = false
    func cancel() { closed = true }
}
class AudioPacketBuffer { func close() {} }
struct VirtualMicrophone {
    enum Input { case physical(String, rate: Int, channels: Int) }
    init(_ input: Input, packets: AudioPacketBuffer) {}
    func startSharing() throws {}
    func suspend() {}
}
Task { @MainActor in
    MicrophoneSharing().check()
    print("Mac 共享端通过全选热插拔、多选列表、未授权请求拒绝、按输入断流和重新接入检查")
    exit(0)
}
dispatchMain()
"""
subprocess.run(["swift", "-"], input=source, text=True, check=True)

import Foundation
import Network

@MainActor final class MicrophoneSharing {
    private let listeners = AudioListeners(.microphone)
    private var selection = SharedInputs(nil)
    private var paired = Set<String>()
    private var clients = [UUID: (peer: String, wire: PeerAudioConnection)]()
    private var streams = [UUID: (source: String, capture: VirtualMicrophone, packets: AudioPacketBuffer)]()

    static func inputs() -> [PeerMicrophone] {
        PhysicalInputSource.available().map {
            PeerMicrophone(id: $0.id, name: $0.name, sampleRate: 48000, channels: 1)
        }
    }

    func refresh(enabled: Bool, selection: SharedInputs) {
        let available = enabled && Self.inputs().contains { selection.allows($0.id) }
        let peers = available ? (try? PairingStore.peers()) ?? [] : []
        let allowed = Dictionary(uniqueKeysWithValues: peers.map { (MicrophoneProtocol.peerID($0), $0) })
        for (id, client) in clients {
            if allowed[client.peer] == nil || streams[id].map({ !selection.allows($0.source) }) == true {
                close(id)
            }
        }
        self.selection = selection
        paired = Set(allowed.keys)
        listeners.update(allowed, accept: { [weak self] connection, peer, binding in
            guard let self, self.clients.count < 8, self.paired.contains(binding.peerID) else {
                connection.cancel()
                return
            }
            self.accept(connection, peer: peer, direct: binding.port != nil)
        }, failure: { NSLog("Shenglin microphone listener: %@", $0) })
    }

    private func close(_ id: UUID) {
        clients.removeValue(forKey: id)?.wire.cancel()
        if let stream = streams.removeValue(forKey: id) {
            stream.packets.close()
            stream.capture.suspend()
        }
    }

    private func start(_ id: UUID, uid: String) throws -> AudioPacketBuffer {
        guard let client = clients[id], selection.allows(uid),
              Self.inputs().contains(where: { $0.id == uid }),
              !streams.contains(where: { $0.value.source == uid && clients[$0.key]?.peer == client.peer }) else {
            throw audioFailure(L("Microphone unavailable or access denied"))
        }
        let packets = AudioPacketBuffer()
        let capture = VirtualMicrophone(.physical(uid, rate: 48000, channels: 1), packets: packets)
        try capture.startSharing()
        streams[id] = (uid, capture, packets)
        return packets
    }

    private func accept(_ connection: NWConnection, peer: PairedPeer, direct: Bool) {
        let id = UUID(), wire = PeerAudioConnection()
        clients[id] = (MicrophoneProtocol.peerID(peer), wire)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                wire.cancel()
                DispatchQueue.main.async { self?.close(id) }
            }
            do {
                try wire.accept(connection, peer: peer, direct: direct)
                switch try wire.readRequest().operation {
                case .probe: try wire.respond(["available": true])
                case .list:
                    let inputs = DispatchQueue.main.sync {
                        guard let self, self.clients[id] != nil else { return [PeerMicrophone]() }
                        return Self.inputs().filter { self.selection.allows($0.id) }
                    }
                    try wire.respond(["sources": inputs])
                case .stream(let source):
                    guard let samples = try DispatchQueue.main.sync(execute: { try self?.start(id, uid: source) }) else { return }
                    try wire.respond(MicrophoneFormat())
                    while true { try wire.send(Data([2]) + samples.next()) }
                default: return
                }
            } catch { return }
        }
    }
}

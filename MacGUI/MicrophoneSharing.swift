import Foundation
import Network

@MainActor final class MicrophoneSharing {
    private let listeners = AudioListeners(.microphone)
    private var selectedInput: String?
    private var paired = Set<String>()
    private var clients = [UUID: (peer: String, wire: PeerAudioConnection)]()
    private var streams = [UUID: (capture: VirtualMicrophone, packets: AudioPacketBuffer)]()

    static func inputs() -> [PeerMicrophone] {
        PhysicalInputSource.available().map {
            PeerMicrophone(id: $0.id, name: $0.name, sampleRate: 48000, channels: 1)
        }
    }

    func refresh(input: String?) {
        let peers = ((try? PairingStore.peers()) ?? []).filter { input != nil && $0.platform == .windows }
        let allowed = Dictionary(uniqueKeysWithValues: peers.map { (MicrophoneProtocol.peerID($0), $0) })
        for (id, client) in clients where selectedInput != input || allowed[client.peer] == nil { close(id) }
        selectedInput = input
        paired = Set(allowed.keys)
        listeners.update(allowed, accept: { [weak self] connection, peer, binding in
            guard let self, self.clients.count < 8, self.paired.contains(binding.peerID), let uid = self.selectedInput else {
                connection.cancel()
                return
            }
            self.accept(connection, peer: peer, uid: uid)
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
        guard let client = clients[id], selectedInput == uid,
              !streams.keys.contains(where: { clients[$0]?.peer == client.peer }) else {
            throw audioFailure(L("Microphone unavailable or access denied"))
        }
        let packets = AudioPacketBuffer()
        let capture = VirtualMicrophone(.physical(uid, rate: 48000, channels: 1), packets: packets)
        try capture.startSharing()
        streams[id] = (capture, packets)
        return packets
    }

    private func accept(_ connection: NWConnection, peer: PairedPeer, uid: String) {
        let id = UUID(), wire = PeerAudioConnection()
        clients[id] = (MicrophoneProtocol.peerID(peer), wire)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                wire.cancel()
                DispatchQueue.main.async { self?.close(id) }
            }
            do {
                try wire.accept(connection, peer: peer)
                switch try wire.readRequest().operation {
                case .probe: try wire.respond(["available": true])
                case .list:
                    let inputs = DispatchQueue.main.sync { Self.inputs().filter { $0.id == uid } }
                    try wire.respond(["sources": inputs])
                case .stream(let source) where source == uid:
                    guard let samples = try DispatchQueue.main.sync(execute: { try self?.start(id, uid: uid) }) else { return }
                    try wire.respond(MicrophoneFormat())
                    while true { try wire.send(Data([2]) + samples.next()) }
                default: return
                }
            } catch { return }
        }
    }
}

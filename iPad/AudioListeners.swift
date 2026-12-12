import Foundation
import Network

/// Keep Bonjour and explicitly permitted direct connections independent of one another.
@MainActor final class AudioListeners {
    struct Binding: Hashable {
        let peerID: String
        let port: UInt16?

        func allowed(by peers: [String: PairedPeer]) -> Bool {
            guard let peer = peers[peerID] else { return false }
            return port == nil || port == peer.directAudioPort
        }
    }

    private let kind: PeerAudioKind
    private var listeners = [Binding: NWListener]()
    init(_ kind: PeerAudioKind) { self.kind = kind }

    func update(_ peers: [String: PairedPeer],
                accept: @escaping (NWConnection, PairedPeer, Binding) -> Void,
                failure: @escaping (Error) -> Void) {
        for key in listeners.keys where !key.allowed(by: peers) {
            listeners.removeValue(forKey: key)?.cancel()
        }
        for (id, peer) in peers {
            var bindings = [Binding(peerID: id, port: nil)]
            if let port = peer.directAudioPort, peer.platform == .mac {
                bindings.append(Binding(peerID: id, port: port))
            }
            for key in bindings where listeners[key] == nil {
                do {
                    let listener = try makeListener(peer, port: key.port)
                    listener.newConnectionHandler = { [weak self, weak listener] connection in
                        DispatchQueue.main.async {
                            guard let self, let listener, self.listeners[key] === listener else {
                                connection.cancel(); return
                            }
                            accept(connection, peer, key)
                        }
                    }
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard case .failed(let error) = state else { return }
                        DispatchQueue.main.async {
                            guard let self, let listener, self.listeners[key] === listener else { return }
                            self.listeners.removeValue(forKey: key)?.cancel()
                            failure(error)
                        }
                    }
                    listeners[key] = listener
                    listener.start(queue: .main)
                } catch { failure(error) }
            }
        }
    }

    private func makeListener(_ peer: PairedPeer, port: UInt16?) throws -> NWListener {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        if let port {
            guard (DirectAudioAddress.firstPort...49150).contains(port), port.isMultiple(of: 2),
                  let value = NWEndpoint.Port(rawValue: kind == .speaker ? port + 1 : port) else {
                throw audioFailure(L("Invalid cross-network audio port"))
            }
            return try NWListener(using: parameters, on: value)
        }
        parameters.prohibitedInterfaceTypes = [.cellular, .other, .loopback]
        parameters.includePeerToPeer = false
        let listener = try NWListener(using: parameters)
        listener.service = .init(name: kind.instanceName(for: peer, role: peer.localRole), type: kind.service)
        return listener
    }
}

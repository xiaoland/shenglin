import Foundation
import Network

/// Bonjour and direct listeners use the same set of peers authorized for this feature.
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
    private var listeners = [Binding: PeerDiscovery]()
    init(_ kind: PeerAudioKind) { self.kind = kind }

    func update(_ peers: [String: PairedPeer],
                accept: @escaping (NWConnection, PairedPeer, Binding) -> Void,
                failure: @escaping (String) -> Void) {
        for key in listeners.keys where !key.allowed(by: peers) {
            listeners.removeValue(forKey: key)
        }
        for (id, peer) in peers {
            var bindings = [Binding(peerID: id, port: nil)]
            if let port = peer.directAudioPort, peer.platform == .mac {
                bindings.append(Binding(peerID: id, port: port))
            }
            for key in bindings where listeners[key] == nil {
                let service: NWListener.Service?
                let port: NWEndpoint.Port
                if let base = key.port {
                    guard (DirectAudioAddress.firstPort...49150).contains(base), base.isMultiple(of: 2),
                          let value = NWEndpoint.Port(rawValue: kind == .speaker ? base + 1 : base) else {
                        failure(L("Invalid cross-network audio port"))
                        continue
                    }
                    service = nil
                    port = value
                } else {
                    service = .init(name: kind.instanceName(for: peer, role: peer.localRole), type: kind.service)
                    port = .any
                }
                listeners[key] = PeerDiscovery(.listen(service, on: port) { connection in
                    accept(connection, peer, key)
                }, using: .audio(key.port == nil ? .shenglinLAN : .tcp), retryDelay: 2) { issue in
                    if let issue { failure(issue) }
                }.startOrRetry()
            }
        }
    }
}

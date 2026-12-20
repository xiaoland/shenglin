import Foundation
import Network

/// Main-queue service for iPadOS background downloads. No device names,
/// audio, pairing keys or playback authority travel on this connection.
@MainActor public final class SpeakerInvitationServer {
    private var listener: PeerListener?
    private var peers = Set<String>()
    private var tickets = [String: [SpeakerInvitation]]()
    private var waiting = [UUID: NWConnection]()
    private var incoming = [ObjectIdentifier: NWConnection]()

    public init() {}

    public func update(peers: Set<String>) {
        self.peers = peers
        for id in tickets.keys where !peers.contains(id) { remove(id) }
        guard !peers.isEmpty else {
            listener = nil
            incoming.values.forEach { $0.cancel() }
            incoming.removeAll()
            return
        }
        guard listener == nil else { return }
        listener = PeerListener(nil, on: .any, accept: { [weak self] connection in
            guard let self, self.incoming.count < 16 else {
                connection.cancel()
                return
            }
            self.incoming[ObjectIdentifier(connection)] = connection
            connection.start(queue: .main)
            self.readRequest(connection, buffer: Data())
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.incoming.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
            }
        }, using: .tcp).startOrRetry()
    }

    public func remove(_ peer: String) {
        for ticket in tickets.removeValue(forKey: peer) ?? [] {
            waiting.removeValue(forKey: ticket.id)?.cancel()
        }
    }

    public func invitations(for peer: String) -> [SpeakerInvitation] {
        guard peers.contains(peer), let port = listener?.port?.rawValue, port >= 1024 else { return [] }
        if let current = tickets[peer], current.first?.port == port { return current }
        remove(peer)
        let issued = SpeakerInvitation.slots.map { _ in SpeakerInvitation(port: port) }
        tickets[peer] = issued
        return issued
    }

    public func isWaiting(_ peer: String) -> Bool {
        tickets[peer]?.contains { waiting[$0.id] != nil } == true
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096 - buffer.count) {
            [weak self] data, _, complete, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.incoming[ObjectIdentifier(connection)] != nil else { return }
                guard let data, !complete, error == nil else {
                    self.incoming.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
                    return
                }
                let request = buffer + data
                if request.range(of: Data("\r\n\r\n".utf8)) == nil, request.count < 4096 {
                    self.readRequest(connection, buffer: request)
                    return
                }
                self.incoming.removeValue(forKey: ObjectIdentifier(connection))
                guard request.suffix(4) == Data("\r\n\r\n".utf8),
                      let ticket = self.tickets.values.joined().first(where: {
                          request.starts(with: Data("GET \($0.path) HTTP/1.1\r\n".utf8))
                      }), self.waiting[ticket.id] == nil else { connection.cancel(); return }
                self.waiting[ticket.id] = connection
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
                    DispatchQueue.main.async { [weak self, weak connection] in
                        guard let self, let connection, self.waiting[ticket.id] === connection else { return }
                        self.waiting.removeValue(forKey: ticket.id)?.cancel()
                    }
                }
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n" +
                    "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(headers.utf8), completion: .idempotent)
                self.keepOpen(connection, id: ticket.id)
            }
        }
    }

    // Idle HTTP transfers can time out after a minute. Leading JSON whitespace
    // keeps the transfer open without running the app or an audio session.
    private func keepOpen(_ connection: NWConnection, id: UUID) {
        guard waiting[id] === connection else { return }
        connection.send(content: Data("1\r\n \r\n".utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else { connection.cancel(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak connection] in
                if let connection { self?.keepOpen(connection, id: id) }
            }
        })
    }

    @discardableResult public func invite(_ peer: String) -> Bool {
        guard var issued = tickets[peer],
              let index = issued.firstIndex(where: { waiting[$0.id] != nil }) else { return false }
        let invitation = issued[index]
        guard let connection = waiting.removeValue(forKey: invitation.id) else { return false }
        issued[index] = SpeakerInvitation(port: invitation.port)
        tickets[peer] = issued
        let message = Data("\(String(invitation.body.count, radix: 16))\r\n".utf8) +
            invitation.body + Data("\r\n0\r\n\r\n".utf8)
        connection.send(content: message, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        return true
    }

    deinit {
        incoming.values.forEach { $0.cancel() }
        waiting.values.forEach { $0.cancel() }
    }
}

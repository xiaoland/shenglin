import Foundation
import Network

/// Only the recipient can request recording-demand updates. No audio or remote volume
/// setting is accepted on this channel. The pairing authenticates the encrypted frames.
struct CoordinationFrame: Codable {
    let acceptsRequests: Bool
    let request: PeerQuietUpdate?

    init(acceptsRequests: Bool, requestedByPeer: Bool, makeRequest: () -> PeerQuietUpdate?) {
        self.acceptsRequests = acceptsRequests
        request = requestedByPeer ? makeRequest() : nil
    }
}

@MainActor final class DirectCoordination {
    static func source(_ id: String) -> String { "direct." + id }

    private let peer: PairedPeer
    private let outgoing: (Bool) -> CoordinationFrame
    private let incoming: (PeerQuietUpdate?) -> Void
    private let state: (Bool, Bool) -> Void
    private var listener: NWListener?
    private var wire: PeerAudioConnection?
    private var retry: Task<Void, Never>?
    private var remoteAccepts = false
    private var connected = false

    init(peer: PairedPeer, outgoing: @escaping (Bool) -> CoordinationFrame,
         incoming: @escaping (PeerQuietUpdate?) -> Void, state: @escaping (Bool, Bool) -> Void) {
        self.peer = peer
        self.outgoing = outgoing
        self.incoming = incoming
        self.state = state
    }

    func start() {
        if peer.platform == .ipad, peer.audioAddress?.controlPort != nil {
            attach(nil)
        } else if peer.platform == .mac, let raw = peer.directControlPort,
                  raw > 0, let port = NWEndpoint.Port(rawValue: raw) {
            do {
                let server = try NWListener(using: .tcp, on: port)
                server.newConnectionHandler = { [weak self, weak server] candidate in
                    Task { @MainActor in
                        guard let self, let server, self.listener === server, self.wire == nil else {
                            candidate.cancel()
                            return
                        }
                        self.attach(candidate)
                    }
                }
                server.stateUpdateHandler = { [weak self, weak server] status in
                    guard case .failed = status else { return }
                    Task { @MainActor in
                        guard let self, let server, self.listener === server else { return }
                        self.listener = nil
                        server.cancel()
                        self.scheduleRetry()
                    }
                }
                listener = server
                server.start(queue: .main)
            } catch { scheduleRetry() }
        }
    }

    func stop() {
        retry?.cancel()
        listener?.cancel()
        listener = nil
        wire?.cancel()
        wire = nil
        update(connected: false, accepts: false)
    }

    private func scheduleRetry() {
        retry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            self?.start()
        }
    }

    private func attach(_ candidate: NWConnection?) {
        let channel = PeerAudioConnection()
        wire = channel
        // The media transport owns blocking operations. Only snapshots and validated
        // state transitions cross to the main actor, never the socket reads.
        DispatchQueue.global(qos: .utility).async { [weak self, peer] in
            defer {
                channel.cancel()
                Task { @MainActor [weak self] in self?.ended(channel) }
            }
            do {
                if let candidate { try channel.acceptControl(candidate, peer: peer) }
                else { try channel.connectControl(peer) }
                while let frame = DispatchQueue.main.sync(execute: { [weak self] () -> CoordinationFrame? in
                    guard let self, self.wire === channel else { return nil }
                    return self.outgoing(self.remoteAccepts)
                }) {
                    try channel.send(JSONEncoder().encode(frame))
                    let message = try JSONDecoder().decode(CoordinationFrame.self, from: channel.next(timeout: 6))
                    DispatchQueue.main.sync { [weak self] in
                        guard let self, self.wire === channel else { return }
                        self.update(connected: true, accepts: message.acceptsRequests)
                        if let request = message.request, request.targetMilli == nil,
                           request.valid(key: peer.key, expectedOrigin: peer.localRole.remote.rawValue,
                                         now: Int64(Date().timeIntervalSince1970)) {
                            self.incoming(request)
                        } else if message.request == nil {
                            self.incoming(nil)
                        }
                    }
                    Thread.sleep(forTimeInterval: 1)
                }
            } catch { return }
        }
    }

    private func update(connected: Bool, accepts: Bool) {
        guard connected != self.connected || accepts != remoteAccepts else { return }
        self.connected = connected
        remoteAccepts = accepts
        state(connected, accepts)
    }

    private func ended(_ channel: PeerAudioConnection) {
        guard wire === channel else { return }
        wire = nil
        update(connected: false, accepts: false)
        if peer.platform == .ipad { scheduleRetry() }
    }
}

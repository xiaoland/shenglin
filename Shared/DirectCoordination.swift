import Foundation
import Network
#if canImport(ShenglinRust)
import ShenglinRust
#endif

private extension DirectAudioAddress {
    func matches(_ endpoint: NWEndpoint?) -> Bool {
        guard case let .hostPort(host, port)? = endpoint else { return false }
        return host == .init(self.host) && port.rawValue == devicePort
    }
}

enum DirectStatus: Equatable {
    case unconfigured, offline, online(peerAccepts: Bool)

    var connected: Bool {
        if case .online = self { return true }
        return false
    }

    var peerAccepts: Bool { self == .online(peerAccepts: true) }

    func activity(receiving: Bool) -> String {
        switch (receiving, peerAccepts) {
        case (true, true): L("Both directions")
        case (true, false): L("Respond here")
        case (false, true): L("Peer responds")
        case (false, false): L("Nearby only")
        }
    }
}

@MainActor final class DirectCoordination {
    static func source(_ id: String) -> String { "direct." + id }

    private static let service = "_shenglin-link._tcp"
    private var peer: PairedPeer
    private let hosts: [String]
    private let routeChanged: (DeviceRoute) -> Void
    private var discovery: PeerDiscovery?
    private var services = [NWEndpoint]()
    private var previous: NWEndpoint?
    private var connectedEndpoint: NWEndpoint?
    private let audioPort: () -> UInt16?
    private let enabled: () -> Bool
    private let request: () -> PeerQuietUpdate?
    private let incoming: (PeerQuietUpdate?) -> Void
    private let changed: () -> Void
    private var wire: PeerAudioConnection?
    private(set) var status = DirectStatus.offline {
        didSet { if status != oldValue { changed() } }
    }
    var receiving: Bool {
        didSet { if !receiving { incoming(nil) } }
    }

    init(peer: PairedPeer, hosts: [String] = [], routeChanged: @escaping (DeviceRoute) -> Void = { _ in },
         audioPort: @escaping () -> UInt16? = { nil }, enabled: @escaping () -> Bool,
         request: @escaping () -> PeerQuietUpdate?, incoming: @escaping (PeerQuietUpdate?) -> Void,
         changed: @escaping () -> Void = {}) {
        self.peer = peer
        self.hosts = hosts
        self.routeChanged = routeChanged
        self.audioPort = audioPort
        self.enabled = enabled
        self.request = request
        self.incoming = incoming
        self.changed = changed
        receiving = peer.remoteDucking == true
        status = idleStatus
    }

    // A peer must opt in before we sample recording activity. Recheck our own
    // grant on receipt because the user can revoke it while a frame is in flight.
    private func outgoing() -> CoordinationFrame {
        let active = enabled()
        return CoordinationFrame(acceptsRequests: active && receiving,
                                 request: active && status.peerAccepts ? request() : nil, audioPort: audioPort())
    }

    private func receive(_ message: CoordinationFrame) {
        status = .online(peerAccepts: message.acceptsRequests)
        guard enabled(), receiving else { return }
        if let update = message.request {
            guard update.targetMilli == nil, update.valid(key: peer.key, expectedOrigin: peer.localRole.remote.rawValue,
                                                           now: Int64(Date().timeIntervalSince1970)) else { return }
        }
        incoming(message.request)
    }

    private var idleStatus: DirectStatus {
        peer.platform == .ipad && peer.audioAddress == nil && peer.discoveredRoute == nil ? .unconfigured : .offline
    }

    func start() {
        guard discovery == nil else { return }
        let name = MicrophoneProtocol.peerID(peer)
        if peer.platform == .ipad {
            discovery = PeerDiscovery(.browse(.bonjour(type: Self.service, domain: nil)) { [weak self] results in
                self?.services = results.compactMap { result in
                    guard case .service(name, _, _, _) = result.endpoint else { return nil }
                    return result.endpoint
                }
                self?.connectNext()
            }, using: .tcp).startOrRetry()
            connectNext()
        } else if peer.platform == .mac, let raw = peer.directControlPort, raw > 0,
                  let port = NWEndpoint.Port(rawValue: raw) {
            discovery = PeerDiscovery(.listen(.init(name: name, type: Self.service), on: port) { [weak self] candidate in
                guard let self, self.wire == nil else { candidate.cancel(); return }
                self.attach(.accepted(candidate))
            }, using: .tcp).startOrRetry()
        }
    }

    // Neither a DNS-SD record nor an address from a VPN inventory proves identity.
    // Rotate through distinct routes so a stale manual override cannot block discovery.
    static func candidates(manual: DirectAudioAddress?, services: [NWEndpoint],
                           learned: DeviceRoute?, hosts: [String]) -> [NWEndpoint] {
        var result = [NWEndpoint]()
        func append(_ host: String, _ raw: UInt16) {
            guard DirectAudioAddress.valid(host), raw > 0, let port = NWEndpoint.Port(rawValue: raw) else { return }
            let endpoint = NWEndpoint.hostPort(host: .init(host), port: port)
            if !result.contains(endpoint) { result.append(endpoint) }
        }
        if let manual { append(manual.host, manual.devicePort) }
        result += services
        if let learned { append(learned.host, learned.port) }
        for host in hosts { append(host, DirectAudioAddress.firstControlPort) }
        return result
    }

    private func connectNext() {
        guard wire == nil else { return }
        let options = Self.candidates(manual: peer.audioAddress, services: services, learned: peer.discoveredRoute, hosts: hosts)
        guard !options.isEmpty else { return }
        let index = previous.flatMap { options.firstIndex(of: $0) }.map { ($0 + 1) % options.count } ?? 0
        let endpoint = options[index]
        previous = endpoint
        attach(.outgoing(endpoint))
    }

    func isConnected(to address: DirectAudioAddress) -> Bool {
        address.matches(connectedEndpoint)
    }

    private func remember(_ endpoint: NWEndpoint?, port: UInt16?) {
        guard case let .hostPort(host, control)? = endpoint else { return }
        // Keep a manual port mapping separate from a learned route.
        guard peer.audioAddress?.matches(previous) != true else { return }
        let name = String(describing: host).split(separator: "%").first.map(String.init) ?? ""
        guard let route = DeviceRoute(host: name, port: control.rawValue, audioPort: port), route != peer.discoveredRoute else { return }
        peer.discoveredRoute = route
        routeChanged(route)
    }

    func stop() {
        discovery = nil
        services = []
        previous = nil
        wire?.cancel()
        disconnect()
    }

    private enum Route {
        case accepted(NWConnection), outgoing(NWEndpoint)
    }

    private func attach(_ route: Route) {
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
                let resolved: NWEndpoint?
                switch route {
                case .accepted(let candidate):
                    try channel.acceptControl(candidate, peer: peer)
                    resolved = nil
                case .outgoing(let endpoint):
                    resolved = try channel.connectControl(peer, to: endpoint)
                }
                while let frame = DispatchQueue.main.sync(execute: { [weak self] () -> CoordinationFrame? in
                    guard let self, self.wire === channel else { return nil }
                    return self.outgoing()
                }) {
                    try channel.send(Data(encodeCoordination(value: frame).utf8))
                    let message = try decodeCoordination(json: wireText(channel.next(timeout: 6)))
                    DispatchQueue.main.sync { [weak self] in
                        guard let self, self.wire === channel else { return }
                        self.connectedEndpoint = resolved
                        self.remember(resolved, port: message.audioPort)
                        self.receive(message)
                    }
                    Thread.sleep(forTimeInterval: 1)
                }
            } catch { return }
        }
    }

    private func ended(_ channel: PeerAudioConnection) {
        guard wire === channel else { return }
        disconnect()
        if peer.platform == .ipad, let discovery {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak discovery] in
                if discovery != nil { self?.connectNext() }
            }
        }
    }

    private func disconnect() {
        wire = nil
        connectedEndpoint = nil
        status = idleStatus
        incoming(nil)
    }
}

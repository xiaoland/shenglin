import Foundation
import Network
#if canImport(ShenglinRust)
import ShenglinRust
#endif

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
    private let peer: PairedPeer
    private let hosts: [String]
    private let routeChanged: (DeviceRoute) -> Void
    private var learned: DeviceRoute?
    private var browser: NWBrowser?
    private var services = [NWEndpoint]()
    private var previous: NWEndpoint?
    private var running = false
    private var connectedEndpoint: NWEndpoint?
    private let audioPort: () -> UInt16?
    private let enabled: () -> Bool
    private let request: () -> PeerQuietUpdate?
    private let incoming: (PeerQuietUpdate?) -> Void
    private let changed: () -> Void
    private var listener: NWListener?
    private var wire: PeerAudioConnection?
    private var retry: Task<Void, Never>?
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
        learned = peer.discoveredRoute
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
        peer.platform == .ipad && peer.audioAddress == nil && learned == nil ? .unconfigured : .offline
    }

    func start() {
        guard !running else { return }
        running = true
        resume()
    }

    private func resume() {
        guard running else { return }
        if peer.platform == .ipad {
            if browser == nil { browse() }
            connectNext()
        } else if peer.platform == .mac, listener == nil, let raw = peer.directControlPort,
                  raw > 0, let port = NWEndpoint.Port(rawValue: raw) {
            do {
                let server = try NWListener(using: .tcp, on: port)
                server.service = NWListener.Service(name: MicrophoneProtocol.peerID(peer), type: Self.service)
                server.newConnectionHandler = { [weak self, weak server] candidate in
                    Task { @MainActor in
                        guard let self, let server, self.listener === server, self.wire == nil else {
                            candidate.cancel()
                            return
                        }
                        self.attach(candidate: candidate)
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

    private func browse() {
        let browser = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                let id = MicrophoneProtocol.peerID(self.peer)
                self.services = results.compactMap { result in
                    guard case .service(let name, _, _, _) = result.endpoint, name == id else { return nil }
                    return result.endpoint
                }
                self.connectNext()
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.browser = nil
                self.services = []
                browser.cancel()
                self.scheduleRetry()
            }
        }
        browser.start(queue: .main)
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
        if let manual { append(manual.host, manual.controlPort ?? DirectAudioAddress.firstControlPort) }
        result += services
        if let learned { append(learned.host, learned.port) }
        for host in hosts { append(host, DirectAudioAddress.firstControlPort) }
        return result
    }

    private func connectNext() {
        guard running, wire == nil else { return }
        let options = Self.candidates(manual: peer.audioAddress, services: services, learned: learned, hosts: hosts)
        guard !options.isEmpty else { return }
        let index = previous.flatMap { options.firstIndex(of: $0) }.map { ($0 + 1) % options.count } ?? 0
        let endpoint = options[index]
        previous = endpoint
        attach(endpoint: endpoint)
    }

    func isConnected(to address: DirectAudioAddress) -> Bool {
        guard case let .hostPort(host, port)? = connectedEndpoint else { return false }
        return host == .init(address.host) && port.rawValue == address.controlPort
    }

    private func remember(_ endpoint: NWEndpoint?, port: UInt16?) {
        guard case let .hostPort(host, control)? = endpoint else { return }
        // Keep a manual port mapping separate from a learned route.
        if let manual = peer.audioAddress, case .hostPort = previous,
           host == NWEndpoint.Host(manual.host) { return }
        let name = String(describing: host).split(separator: "%").first.map(String.init) ?? ""
        guard let route = DeviceRoute(host: name, port: control.rawValue, audioPort: port), route != learned else { return }
        learned = route
        routeChanged(route)
    }

    func stop() {
        running = false
        retry?.cancel()
        browser?.cancel()
        browser = nil
        services = []
        listener?.cancel()
        listener = nil
        wire?.cancel()
        wire = nil
        connectedEndpoint = nil
        status = idleStatus
        incoming(nil)
    }

    private func scheduleRetry() {
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            self?.resume()
        }
    }

    private func attach(candidate: NWConnection? = nil, endpoint: NWEndpoint? = nil) {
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
                if let candidate {
                    try channel.acceptControl(candidate, peer: peer)
                    resolved = nil
                } else if let endpoint {
                    resolved = try channel.connectControl(peer, to: endpoint)
                } else { return }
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
        wire = nil
        connectedEndpoint = nil
        status = idleStatus
        incoming(nil)
        if peer.platform == .ipad { scheduleRetry() }
    }
}

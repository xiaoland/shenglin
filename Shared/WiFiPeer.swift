import Foundation
import Network
#if canImport(ShenglinRust)
import ShenglinRust
#endif

public extension NWParameters {
    static var shenglinLAN: NWParameters {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular, .other, .loopback]
        parameters.includePeerToPeer = false
        return parameters
    }
}

public extension NWBrowser.Result {
    var lanServices: [(name: String, endpoint: NWEndpoint)] {
        guard case .service(let name, let type, let domain, _) = endpoint else { return [] }
        return interfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet }.map {
            (name, .service(name: name, type: type, domain: domain, interface: $0))
        }
    }
}

private enum NetworkMedium: String {
    case wifi, ethernet
}

@MainActor final class LineSocket {
    let connection: NWConnection
    var onReady: () -> Void = {}
    var onLine: (Data) throws -> Void = { _ in }
    var onClose: () -> Void = {}
    private var buffer = Data()
    private var closed = false

    init(_ connection: NWConnection) { self.connection = connection }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                switch state {
                case .ready: self.onReady(); self.read()
                case .failed, .cancelled: self.close()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    func send(_ line: Data, onComplete: (() -> Void)? = nil) {
        guard !closed else { return }
        var data = line
        guard data.count <= 1024 else { close(); return }
        data.append(10)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                if error != nil { self?.close() }
                else { onComplete?() }
            }
        })
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                if let data { self.buffer.append(data) }
                while !self.closed, let end = self.buffer.firstIndex(of: 10) {
                    let line = self.buffer.prefix(upTo: end)
                    self.buffer.removeSubrange(...end)
                    guard line.count <= 1024 else { self.close(); return }
                    do { try self.onLine(line) } catch { self.close(); return }
                }
                if self.buffer.count > 1024 || complete || error != nil { self.close() }
                else if !self.closed { self.read() }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose()
    }
}

@MainActor final class WiFiPeer {
    private static let service = "_shenglin._tcp"
    private let role: PeerRole
    private let listens: Bool
    private let instanceName: String
    private let key: Data
    private let localUpdate: () -> PeerQuietUpdate
    private let localName: () -> String
    private let receiveName: (String) -> Void
    private let receiveUpdate: (PeerQuietUpdate) -> (String, Int64?)
    private let receiveAck: (PeerStateAck) -> Void
    private let verifiedChanged: (Bool) -> Void
    private var networkScope: NetworkScope
    private var localMedium: NetworkMedium?
    private let onIssue: (String?) -> Void
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var endpoints = [NWEndpoint]()
    private var nextEndpoint = 0
    private var socket: LineSocket?
    private var online: (session: StateSession, scope: NetworkScope)?
    var verified: Bool { online != nil }
    var wifiVerified: Bool { online?.scope == .wifi }
    var inScope: Bool { networkScope.allows(lanVerified: verified, wifiVerified: wifiVerified) }
    private var elapsed: Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }
    private var stopped = false

    init(role: PeerRole, listens: Bool, key: Data,
         localUpdate: @escaping () -> PeerQuietUpdate,
         localName: @escaping () -> String,
         receiveName: @escaping (String) -> Void,
         receiveUpdate: @escaping (PeerQuietUpdate) -> (String, Int64?),
         receiveAck: @escaping (PeerStateAck) -> Void = { _ in },
         verifiedChanged: @escaping (Bool) -> Void,
         networkScope: NetworkScope = .wifi,
         onIssue: @escaping (String?) -> Void = { _ in }) {
        self.role = role
        self.listens = listens
        self.key = key
        self.instanceName = serviceName(key: key)
        self.localUpdate = localUpdate
        self.localName = localName
        self.receiveName = receiveName
        self.receiveUpdate = receiveUpdate
        self.receiveAck = receiveAck
        self.verifiedChanged = verifiedChanged
        self.networkScope = networkScope
        self.onIssue = onIssue
    }

    func start() {
        stopped = false
        guard browser == nil, listener == nil else { return }
        let parameters = NWParameters.shenglinLAN
        if listens {
            do {
                let listener = try NWListener(using: parameters)
                listener.service = NWListener.Service(name: instanceName, type: Self.service)
                listener.newConnectionHandler = { [weak self, weak listener] candidate in
                    Task { @MainActor [weak self, weak listener] in
                        guard let self, let listener, self.listener === listener else { candidate.cancel(); return }
                        if self.socket != nil { candidate.cancel(); return }
                        self.attach(candidate)
                    }
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    Task { @MainActor [weak self, weak listener] in
                        guard let self, let listener, self.listener === listener else { return }
                        switch state {
                        case .ready: self.onIssue(nil)
                        case .waiting(let error): self.onIssue(error.localizedDescription)
                        case .failed(let error):
                            self.listener = nil
                            listener.cancel()
                            self.retryDiscovery(error)
                        default: break
                        }
                    }
                }
                self.listener = listener
                listener.start(queue: .main)
            } catch { retryDiscovery(error) }
        } else {
            let browser = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: parameters)
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                Task { @MainActor [weak self, weak browser] in
                    guard let self, let browser, self.browser === browser else { return }
                    self.endpoints = results.flatMap(\.lanServices).filter { $0.name == self.instanceName }.map { $0.endpoint }
                    self.preferWiFiEndpoints()
                    self.connectNext()
                }
            }
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                Task { @MainActor [weak self, weak browser] in
                    guard let self, let browser, self.browser === browser else { return }
                    switch state {
                    case .ready: self.onIssue(nil)
                    case .waiting(let error): self.onIssue(error.localizedDescription)
                    case .failed(let error):
                        self.browser = nil
                        browser.cancel()
                        self.endpoints.removeAll()
                        self.retryDiscovery(error)
                    default: break
                    }
                }
            }
            self.browser = browser
            browser.start(queue: .main)
        }
    }

    private func retryDiscovery(_ error: Error) {
        onIssue(error.localizedDescription)
        DispatchQueue.main.asyncAfter(deadline: .now() + PeerTiming.renewalSeconds) { [weak self] in
            guard let self, !self.stopped else { return }
            self.start()
        }
    }

    private func maintain(_ socket: LineSocket) {
        guard self.socket === socket, let online else { return }
        let delay: TimeInterval
        switch online.session.nextAction(elapsedMillis: elapsed) {
        case .disconnect: socket.close(); return
        case .renew: sendCurrentState(); delay = PeerTiming.renewalSeconds
        case .wait(let millis): delay = Double(millis) / 1000
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak socket] in
            if let socket { self?.maintain(socket) }
        }
    }

    func setNetworkScope(_ scope: NetworkScope) {
        networkScope = scope
        preferWiFiEndpoints()
        // Keep the authenticated LAN channel for identity and metadata even if it is outside the chosen space.
        if scope == .wifi, localMedium != .wifi,
           endpoints.contains(where: { interfaceType(of: $0) == .wifi }) { socket?.close() }
    }

    private func interfaceType(of endpoint: NWEndpoint) -> NWInterface.InterfaceType? {
        if case .service(_, _, _, let interface) = endpoint { return interface?.type }
        return nil
    }

    private func preferWiFiEndpoints() {
        guard networkScope == .wifi else { return }
        endpoints.sort { interfaceType(of: $0) == .wifi && interfaceType(of: $1) != .wifi }
        nextEndpoint = 0
    }

    private func medium(on connection: NWConnection) -> NetworkMedium? {
        guard let path = connection.currentPath else { return nil }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.wiredEthernet) { return .ethernet }
        return nil
    }

    func stop() {
        stopped = true
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        socket?.close()
    }

    func sendCurrentState() {
        guard let socket, let session = online?.session else { return }
        sendCurrentName(on: socket)
        do { socket.send(Data(try session.update(update: localUpdate(), elapsedMillis: elapsed).utf8)) }
        catch { socket.close() }
    }

    private func sendCurrentName(on socket: LineSocket) {
        if let line = online?.session.name(name: localName()) { socket.send(Data(line.utf8)) }
    }

    private func connectNext() {
        guard !stopped, !listens, socket == nil, !endpoints.isEmpty else { return }
        let endpoint = endpoints[nextEndpoint % endpoints.count]
        nextEndpoint += 1
        let parameters = NWParameters.shenglinLAN
        // Unscoped Bonjour resolution can follow the default VPN route despite excluded interface types.
        if case .service(_, _, _, let interface) = endpoint { parameters.requiredInterface = interface }
        attach(NWConnection(to: endpoint, using: parameters))
    }

    private func attach(_ connection: NWConnection) {
        let socket = LineSocket(connection)
        self.socket = socket
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak socket] in
            guard let self, !self.verified else { return }
            socket?.close()
        }
        socket.onReady = { [weak self, weak socket] in
            guard let self, let socket else { return }
            self.localMedium = self.medium(on: socket.connection)
            do {
                let session = try StateSession(key: self.key, local: self.role.rawValue,
                                               remote: self.role.remote.rawValue, medium: self.localMedium?.rawValue)
                socket.onLine = { [weak self, weak socket] data in
                    guard let self, let socket else { return }
                    let event = try session.receive(line: wireText(data), now: Int64(Date().timeIntervalSince1970), elapsedMillis: self.elapsed)
                    self.handle(event, on: socket, session: session)
                }
                // A signed medium cannot follow a connection onto a different route.
                socket.connection.pathUpdateHandler = { [weak self, weak socket] _ in
                    Task { @MainActor [weak self, weak socket] in
                        guard let self, let socket, self.socket === socket else { return }
                        if self.medium(on: socket.connection) != self.localMedium { socket.close() }
                    }
                }
                socket.send(Data(session.challenge().utf8))
            } catch { socket.close() }
        }
        socket.onClose = { [weak self] in self?.detach() }
        socket.start()
    }

    private func detach() {
        socket = nil
        localMedium = nil
        if verified {
            online = nil
            verifiedChanged(false)
        }
        if !listens && !stopped {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.connectNext() }
        }
    }

    private func handle(_ event: StateEvent, on socket: LineSocket, session: StateSession) {
        switch event {
        case .reply(let line):
            socket.send(Data(line.utf8))
        case .connected(let wifi):
            online = (session, wifi ? .wifi : .lan)
            verifiedChanged(true)
            maintain(socket)
        case .name(let name):
            receiveName(name)
        case .update(let update):
            let (result, targetMilli) = receiveUpdate(update)
            let ack = PeerStateAck(origin: role.rawValue, revision: update.revision, quiet: update.quiet,
                                   result: result, targetMilli: targetMilli, key: key)
            socket.send(Data(stateAck(ack: ack).utf8))
        case .ack(let ack):
            receiveAck(ack)
        }
    }
}

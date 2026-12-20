import Combine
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

extension NWBrowser.Result {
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
                guard let self, !self.closed else { return }
                if error != nil { self.close() }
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

/// Subscribers own the search. The last subscriber leaving cancels browsing and retries.
@MainActor public final class PeerBrowser {
    enum Scope {
        case lan, direct, pairing(exclude: (NWBrowser.Result.Metadata) -> Bool)
    }
    typealias Services = [String: [NWEndpoint]]
    let type: String
    private let scope: Scope
    private weak var active: Search?

    public convenience init(_ type: String) { self.init(type, scope: .lan) }

    init(_ type: String, scope: Scope) {
        self.type = type
        self.scope = scope
    }

    public func watch(issue: @escaping (String?) -> Void = { _ in },
                      update: @escaping ([String: NWEndpoint]) -> Void) -> Watch {
        observe(issue, select: { $0.compactMapValues(\.first) }, update: update)
    }

    func watch(_ name: String, issue: @escaping (String?) -> Void = { _ in },
               update: @escaping ([NWEndpoint]) -> Void) -> Watch {
        observe(issue, select: { $0[name] ?? [] }, update: update)
    }

    private func observe<Value: Equatable>(_ issue: @escaping (String?) -> Void,
                                           select: @escaping (Services) -> Value, update: @escaping (Value) -> Void) -> Watch {
        let search = active ?? Search(self)
        active = search
        return Watch(search, results: search.$services.map(select).removeDuplicates().sink(receiveValue: update),
                     status: search.$issue.removeDuplicates().sink(receiveValue: issue))
    }

    public final class Watch {
        let search: Search
        private let results, status: AnyCancellable

        fileprivate init(_ search: Search, results: AnyCancellable, status: AnyCancellable) {
            self.search = search
            self.results = results
            self.status = status
        }
    }

    @MainActor final class Search {
        @Published private(set) var services = Services()
        @Published private(set) var issue: String?
        private let service: PeerBrowser
        private var browser: NWBrowser?

        init(_ service: PeerBrowser) {
            self.service = service
            start()
        }

        deinit { browser?.cancel() }

        private func start() {
            let type = service.type
            let source: NWBrowser
            switch service.scope {
            case .direct: source = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            case .lan: source = NWBrowser(for: .bonjour(type: type, domain: nil), using: .shenglinLAN)
            case .pairing: source = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .shenglinLAN)
            }
            browser = source
            source.browseResultsChangedHandler = { [weak self, weak source] results, _ in
                DispatchQueue.main.async {
                    guard let self, let source, self.browser === source else { return }
                    var services = Services()
                    for result in results {
                        switch self.service.scope {
                        case .direct:
                            if case .service(let name, _, _, _) = result.endpoint {
                                services[name, default: []].append(result.endpoint)
                            }
                        case .pairing(let exclude) where exclude(result.metadata): continue
                        default:
                            for (name, endpoint) in result.lanServices { services[name, default: []].append(endpoint) }
                        }
                    }
                    self.services = services
                }
            }
            source.stateUpdateHandler = { [weak self, weak source] state in
                DispatchQueue.main.async {
                    guard let self, let source, self.browser === source else { return }
                    switch state {
                    case .ready: self.issue = nil
                    case .waiting(let error), .failed(let error):
                        self.services = [:]
                        self.issue = error.localizedDescription
                        if case .failed = state {
                            self.browser = nil
                            source.cancel()
                            DispatchQueue.main.asyncAfter(deadline: .now() + PeerTiming.renewalSeconds) { [weak self] in self?.start() }
                        }
                    default: break
                    }
                }
            }
            source.start(queue: .main)
        }
    }
}

enum PeerService {
    case listening(PeerListener), browsing(PeerBrowser.Watch)

    @MainActor func retry(after delay: TimeInterval, _ connect: @escaping () -> Void) {
        guard case .browsing(let watch) = self else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak watch] in
            if watch != nil { connect() }
        }
    }
}

@MainActor final class PeerListener {
    private let make: () throws -> NWListener
    private let accept: (NWConnection) -> Void
    private let retryDelay: TimeInterval
    private let issue: (String?) -> Void
    private var listener: NWListener?
    var port: NWEndpoint.Port? { listener?.port }

    init(_ service: NWListener.Service?, on port: NWEndpoint.Port, accept: @escaping (NWConnection) -> Void,
         using parameters: @escaping @autoclosure () -> NWParameters,
         retryDelay: TimeInterval = PeerTiming.renewalSeconds, issue: @escaping (String?) -> Void = { _ in }) {
        make = {
            let listener = try NWListener(using: parameters(), on: port)
            listener.service = service
            return listener
        }
        self.accept = accept
        self.retryDelay = retryDelay
        self.issue = issue
    }

    deinit { listener?.cancel() }

    @discardableResult func startOrRetry() -> Self {
        do { return try start() } catch { failed(error) }
        return self
    }

    func start() throws -> Self {
        let source = try make()
        listener = source
        source.newConnectionHandler = { [weak self, weak source] connection in
            DispatchQueue.main.async {
                guard let self, let source, self.listener === source else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        source.stateUpdateHandler = { [weak self, weak source] state in
            DispatchQueue.main.async {
                guard let self, let source, self.listener === source else { return }
                switch state {
                case .ready: self.issue(nil)
                case .waiting(let error): self.issue(error.localizedDescription)
                case .failed(let error): self.failed(error)
                default: break
                }
            }
        }
        source.start(queue: .main)
        return self
    }

    private func failed(_ error: Error) {
        listener?.cancel()
        listener = nil
        issue(error.localizedDescription)
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.startOrRetry() }
    }
}

@MainActor final class WiFiPeer {
    private static let service = PeerBrowser("_shenglin._tcp")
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
    private var discovery: PeerService?
    private var endpoints = [NWEndpoint]()
    private var nextEndpoint = 0
    private var socket: LineSocket?
    private var online: (session: StateSession, scope: NetworkScope)?
    var verified: Bool { online != nil }
    var wifiVerified: Bool { online?.scope == .wifi }
    var inScope: Bool { networkScope.allows(lanVerified: verified, wifiVerified: wifiVerified) }
    private var elapsed: Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }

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
        guard discovery == nil else { return }
        if listens {
            discovery = .listening(PeerListener(.init(name: instanceName, type: Self.service.type), on: .any, accept: { [weak self] candidate in
                guard let self, self.socket == nil else { candidate.cancel(); return }
                self.attach(candidate)
            }, using: .shenglinLAN, issue: onIssue).startOrRetry())
        } else {
            discovery = .browsing(Self.service.watch(instanceName, issue: onIssue) { [weak self] endpoints in
                guard let self else { return }
                self.endpoints = endpoints
                self.preferWiFiEndpoints()
                self.connectNext()
            })
        }
    }

    private func maintain(_ socket: LineSocket) {
        guard self.socket === socket, let online else { return }
        let delay: Int64
        switch online.session.nextAction(elapsedMillis: elapsed) {
        case .disconnect: socket.close(); return
        case .renew(let millis): sendCurrentState(); delay = millis
        case .wait(let millis): delay = millis
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(delay))) { [weak self, weak socket] in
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
        discovery = nil
        endpoints = []
        nextEndpoint = 0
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
        guard socket == nil, !endpoints.isEmpty else { return }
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
        discovery?.retry(after: 2) { [weak self] in self?.connectNext() }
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

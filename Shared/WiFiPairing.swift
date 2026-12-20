import Foundation
import Network

private let wifiPairService = "_shenglin-pair4._tcp"
// Discovery identity is local metadata only; pair authentication still uses SPAKE2.
private let localPairAdvertisementID: String = {
    let defaults = UserDefaults.standard
    let key = "shenglin.pairingAdvertisementID"
    if let saved = defaults.string(forKey: key) { return saved }
    let value = UUID().uuidString
    defaults.set(value, forKey: key)
    return value
}()

func isLocalPairAdvertisement(_ metadata: NWBrowser.Result.Metadata, localID: String) -> Bool {
    guard case .bonjour(let record) = metadata else { return false }
    return record.getEntry(for: "instance") == .string(localID)
}

public enum WiFiPairStatus: Equatable {
    case message(String), disconnected, expired

    public var text: String {
        switch self {
        case .message(let text): text
        case .disconnected: L("Pairing connection lost. Select a device again.")
        case .expired: L("Pairing timed out")
        }
    }
}

public struct NearbyPairingPeer: Identifiable, Equatable {
    public let id: String
    public let name: String
}

/// Only a live search has selectable results. Verified peers belong to the pairing store.
public enum PairingPhase: Equatable {
    case idle, searching([NearbyPairingPeer]), offering(String)
    case connecting(String), enteringCode(String), verifying(String), failed

    public var active: Bool { self != .idle && self != .failed }
    public var devices: [NearbyPairingPeer] { if case .searching(let peers) = self { peers } else { [] } }
    public var code: String? { if case .offering(let code) = self { code } else { nil } }
    public var awaitingCode: Bool { if case .enteringCode = self { true } else { false } }
}

@MainActor public final class WiFiPairing {
    private enum Mode {
        case offering(PeerDiscovery, code: String)
        case browsing(PeerDiscovery)
    }
    private enum Handshake {
        case waiting
        case initiating(PairingInitiator)
        case responding(PairingResponder, name: String)
    }

    private let localName: String
    private let platform: PeerPlatform
    private var phase = PairingPhase.idle { didSet { onPhase(phase) } }
    private let onPhase: (PairingPhase) -> Void
    private let onStatus: (WiFiPairStatus) -> Void
    private let onComplete: (PairedPeer) throws -> Void
    private var mode: Mode?
    private var handshake = Handshake.waiting
    private var socket: LineSocket?
    private var timer: Timer?
    private var attempts = 0
    private var endpoints = [String: NWEndpoint]()
    private var stopped: Bool { mode == nil }

    public init(localName: String, platform: PeerPlatform, onPhase: @escaping (PairingPhase) -> Void = { _ in },
                onStatus: @escaping (WiFiPairStatus) -> Void,
                onComplete: @escaping (PairedPeer) throws -> Void) {
        self.localName = localName
        self.platform = platform
        self.onPhase = onPhase
        self.onStatus = onStatus
        self.onComplete = onComplete
    }

    @discardableResult public func offer() throws -> String {
        guard timer == nil else { throw PairingError.wrongStep }
        let code = try PairingCode.generate()
        let service = NWListener.Service(
            name: PeerName.display(localName, fallback: platform.displayName), type: wifiPairService,
            txtRecord: NWTXTRecord(["instance": localPairAdvertisementID]))
        let listener = try PeerDiscovery(.listen(service, on: .any) { [weak self] connection in
            guard let self, self.socket == nil else { connection.cancel(); return }
            self.attach(connection)
        }, using: .shenglinLAN) { [weak self] issue in
            self?.onStatus(.message(issue.map { L("Pairing network unavailable: %@", $0) }
                ?? L("Waiting for the code on the other device")))
        }.start()
        start(.offering(listener, code: code))
        phase = .offering(code)
        return code
    }

    public func browse() {
        guard timer == nil else { return }
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: wifiPairService, domain: nil)
        let browser = PeerDiscovery(.browse(descriptor) { [weak self] results in
            guard let self else { return }
            self.endpoints.removeAll()
            for result in results where !isLocalPairAdvertisement(result.metadata, localID: localPairAdvertisementID) {
                if let service = result.lanServices.first { self.endpoints[service.name] = service.endpoint }
            }
            if self.socket == nil { self.showDevices() }
        }, using: .shenglinLAN) { [weak self] issue in
            self?.onStatus(.message(issue.map { L("Device discovery failed: %@", $0) }
                ?? L("Looking for nearby devices to pair")))
        }.startOrRetry()
        start(.browsing(browser))
        showDevices()
    }

    private func showDevices() {
        phase = .searching(endpoints.keys.sorted().map { NearbyPairingPeer(id: $0, name: $0) })
    }

    private func start(_ mode: Mode) {
        self.mode = mode
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.stop()
                self.onStatus(.expired)
            }
        }
    }

    public func choose(_ id: String) {
        guard case .browsing = mode, let endpoint = endpoints[id], socket == nil else { return }
        let parameters = NWParameters.shenglinLAN
        if case .service(_, _, _, let interface) = endpoint { parameters.requiredInterface = interface }
        phase = .connecting(id)
        attach(NWConnection(to: endpoint, using: parameters))
        onStatus(.message(L("Connecting to selected device %@", id)))
    }

    private func attach(_ connection: NWConnection) {
        let socket = LineSocket(connection)
        self.socket = socket
        if case .connecting(let name) = phase {
            socket.onReady = { [weak self] in
                self?.phase = .enteringCode(name)
                self?.onStatus(.message(L("Enter the code shown on the other device")))
            }
        }
        socket.onLine = { [weak self] data in try self?.receive(PairingFrame(wire: data)) }
        socket.onClose = { [weak self] in
            guard let self else { return }
            self.socket = nil
            self.handshake = .waiting
            if case .browsing = self.mode { self.showDevices(); self.onStatus(.disconnected) }
        }
        socket.start()
    }

    public func enterCode(_ code: String) throws {
        guard case .enteringCode(let name) = phase, let socket else { throw PairingError.wrongStep }
        let client = try PairingInitiator(code: code, initiatorName: localName, platform: platform)
        handshake = .initiating(client)
        phase = .verifying(name)
        socket.send(client.startFrame.wire)
        onStatus(.message(L("Verifying device pairing code")))
    }

    private func receive(_ frame: PairingFrame) {
        guard let socket, let mode else { return }
        do {
            switch (mode, handshake, frame.kind) {
            case (.offering(_, let code), .waiting, .start):
                guard attempts < 3 else { throw PairingError.wrongStep }
                attempts += 1
                let server = try PairingResponder(start: frame, code: code, responderName: localName,
                                                  fallbackName: platform.displayName, platform: platform)
                handshake = .responding(server, name: PeerName.display(frame.name, fallback: server.peerPlatform?.displayName ?? L("Devices")))
                socket.send(server.offerFrame.wire)
            case (.offering, .responding(let server, let name), .confirm):
                let finish = try server.receiveConfirm(frame)
                guard let key = server.confirmedKey, let platform = server.peerPlatform else { throw PairingError.invalidMessage }
                try complete(key, name, platform, .responder)
                socket.send(finish.wire) { [weak self] in self?.stop() }
            case (.browsing, .initiating(let client), .offer):
                socket.send(try client.receiveOffer(frame).wire)
            case (.browsing, .initiating(let client), .finish):
                let key = try client.receiveFinish(frame)
                guard let platform = client.peerPlatform else { throw PairingError.invalidMessage }
                try complete(key, client.peerName ?? platform.displayName, platform, .initiator)
                stop()
            case (.browsing, .initiating, .reject): throw PairingError.wrongCode
            case (.browsing, .waiting, _): return
            default: throw PairingError.wrongStep
            }
        } catch {
            onStatus(.message(L("Device pairing failed: %@", error.localizedDescription)))
            if case .offering = mode {
                socket.send(PairingFrame(kind: .reject, session: frame.session, version: 4).wire)
                socket.close()
            } else { finish(.failed) }
        }
    }

    private func complete(_ key: Data, _ name: String, _ platform: PeerPlatform, _ role: PeerRole) throws {
        try onComplete(PairedPeer(key: key, name: name, platform: platform, localRole: role, transport: .wifiDirect))
        onStatus(.message(L("Code verified. Waiting for connection.")))
    }

    public func stop() { finish(.idle) }

    private func finish(_ terminal: PairingPhase) {
        guard !stopped else { return }
        mode = nil
        timer?.invalidate()
        socket?.close()
        endpoints.removeAll()
        phase = terminal
    }
}

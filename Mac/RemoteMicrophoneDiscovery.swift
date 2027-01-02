import Foundation
import Network
#if canImport(ShenglinCore)
import ShenglinCore
#endif

/// Only an authenticated list response can add an input. Discovery never opens a stream.
@MainActor final class RemoteMicrophoneDiscovery {
    private var browser: PeerBrowser.Watch?
    private var advertised = [String: NWEndpoint]()
    private var checking = false
    private var nextCheck: TimeInterval = 0

    private var peers: [PairedPeer]?
    private var pairingObserver: NSObjectProtocol?
    private var revision = 0

    init() {
        pairingObserver = DistributedNotificationCenter.default().addObserver(
            forName: PairingStore.peersChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.invalidatePeers() }
        }
        browser = PeerBrowser(MicrophoneProtocol.service).watch { [weak self] services in
            self?.advertised = services
            self?.nextCheck = 0
        }
    }

    deinit {
        if let pairingObserver { DistributedNotificationCenter.default().removeObserver(pairingObserver) }
    }

    private func invalidatePeers() {
        revision += 1
        peers = nil
        nextCheck = 0
    }

    func poll() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !checking, now >= nextCheck else { return }
        nextCheck = now + 10
        guard VirtualMicrophone.pluginID != nil else { return }
        checking = true
        let services = advertised
        Task {
            defer { checking = false }
            await discover(services)
        }
    }

    // Keychain access and slow or unreachable peers must not stall audio demand polling.
    private func discover(_ services: [String: NWEndpoint]) async {
        if peers == nil {
            let requested = revision
            let loaded = await Task.detached(priority: .utility) { try? PairingStore.peers() }.value
            guard requested == revision else { return }
            peers = loaded
        }
        guard let peers else { return }
        await Self.probe(services, peers: peers)
    }

    private nonisolated static func probe(_ services: [String: NWEndpoint], peers: [PairedPeer]) async {
        guard let settings = try? MicrophoneStore.load(), settings.hasRoomForMicrophones else { return }
        await withTaskGroup(of: Void.self) { group in
            for peer in peers {
                let id = MicrophoneProtocol.peerID(peer)
                let service = PeerAudioKind.microphone.instanceName(for: peer, role: peer.localRole.remote)
                let endpoint = services[service]
                guard endpoint != nil || peer.effectiveAudioAddress != nil else { continue }

                group.addTask(priority: .utility) {
                    guard let sources = try? MicrophoneProtocol.sources(peer: peer, discoveredEndpoint: endpoint),
                          !sources.isEmpty else { return }
                    do {
                        try MicrophoneStore.mountDiscovered(peerID: id, microphones: sources)
                    } catch {
                        NSLog("Shenglin microphone discovery: %@", error.localizedDescription)
                    }
                }
            }
        }
    }
}

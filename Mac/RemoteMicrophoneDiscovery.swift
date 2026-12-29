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

    init() {
        browser = PeerBrowser(MicrophoneProtocol.service).watch { [weak self] services in
            self?.advertised = services
            self?.nextCheck = 0
        }
    }

    func poll() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !checking, now >= nextCheck else { return }
        nextCheck = now + 10
        guard VirtualMicrophone.pluginID != nil else { return }
        checking = true
        let services = advertised
        Task {
            await Self.discover(services)
            checking = false
        }
    }

    // Keychain access and slow or unreachable peers must not stall audio demand polling.
    private nonisolated static func discover(_ services: [String: NWEndpoint]) async {
        guard let peers = try? PairingStore.audioPeers(), let settings = try? MicrophoneStore.load() else { return }
        await withTaskGroup(of: Void.self) { group in
            for peer in peers {
                let id = MicrophoneProtocol.peerID(peer)
                let service = PeerAudioKind.microphone.instanceName(for: peer, role: peer.localRole.remote)
                let endpoint = services[service]
                guard endpoint != nil || peer.effectiveAudioAddress != nil,
                      settings.needsMicrophoneDiscovery(peerID: id, multipleInputs: peer.platform == .windows)
                else { continue }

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

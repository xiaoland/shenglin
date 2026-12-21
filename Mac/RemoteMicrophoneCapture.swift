import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

final class RemoteMicrophoneCapture {
    private let lock = NSLock()
    private var stopped = false
    private var connection: PeerAudioConnection?
    private var problem: String?
    var error: String? { lock.lock(); defer { lock.unlock() }; return problem }

    init(source: RemoteMicrophoneSource, receive: @escaping (Data) throws -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            while true {
                lock.lock(); let done = stopped; lock.unlock()
                if done { return }
                let stream = PeerAudioConnection()
                lock.lock(); connection = stream; let cancelled = stopped; lock.unlock()
                if cancelled { stream.cancel(); return }
                do {
                    guard let peer = try PairingStore.audioPeers().first(where: { MicrophoneProtocol.peerID($0) == source.peerID }) else {
                        throw MicrophoneProtocol.failure(L("Device unpaired. Remove the remote microphone."))
                    }
                    try stream.connect(peer: peer)
                    try stream.request(.stream(source: source.sourceID))
                    guard try stream.response(MicrophoneFormat.self) == MicrophoneFormat() else {
                        throw MicrophoneProtocol.failure(L("Unsupported remote microphone format"))
                    }
                    var lastAuthorization = Date()
                    while true {
                        let pcm = try PeerAudioKind.microphone.pcm(from: stream.next())
                        if Date().timeIntervalSince(lastAuthorization) > 1 {
                            guard try PairingStore.audioPeers().contains(where: { $0.key == peer.key && $0.effectiveAudioAddress == peer.effectiveAudioAddress }) else { throw MicrophoneProtocol.failure(L("Pairing or audio address changed")) }
                            lastAuthorization = Date()
                        }
                        try receive(pcm)
                        lock.lock(); problem = nil; lock.unlock()
                    }
                } catch {
                    lock.lock(); problem = error.localizedDescription; lock.unlock()
                }
                stream.cancel()
                // A fresh authenticated session prevents old TCP backlog from surviving reconnect.
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }
    func stop() {
        lock.lock(); stopped = true; let stream = connection; lock.unlock()
        stream?.cancel()
    }
    deinit { stop() }
}

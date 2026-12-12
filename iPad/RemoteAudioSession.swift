import Foundation

@MainActor protocol RemoteAudioStream: AnyObject {
    static var kind: PeerAudioKind { get }
    func start() throws
    func stop()
}

/// Only the admitted stream may configure or release the iPad's shared audio session.
@MainActor final class RemoteAudioSession {
    private var owner: (id: UUID, stream: RemoteAudioStream)?
    private let prepareCapture: () throws -> Void
    private let changed: (PeerAudioKind) -> Void

    init(prepareCapture: @escaping () throws -> Void, changed: @escaping (PeerAudioKind) -> Void) {
        self.prepareCapture = prepareCapture
        self.changed = changed
    }

    func client(for kind: PeerAudioKind) -> UUID? {
        guard let owner, type(of: owner.stream).kind == kind else { return nil }
        return owner.id
    }

    func stream<S: RemoteAudioStream>(_ type: S.Type) -> S? { owner?.stream as? S }

    // Construct the engine only after admission. A failed start may already own the route.
    func start<S: RemoteAudioStream>(_ make: @autoclosure () -> S, for id: UUID) throws -> S {
        if let owner {
            switch (type(of: owner.stream).kind, S.kind) {
            case (.microphone, .microphone): throw audioFailure(L("Another device is using the built-in microphone"))
            case (.microphone, .speaker): throw audioFailure(L("Stop using the iPad as a remote microphone first"))
            case (.speaker, .microphone): throw audioFailure(L("Stop remote playback on the iPad first"))
            case (.speaker, .speaker): throw audioFailure(L("Another Mac is streaming audio"))
            }
        }
        if S.kind == .microphone { try prepareCapture() }
        let stream = make()
        owner = (id, stream)
        do { try stream.start() }
        catch { stop(id); throw error }
        changed(S.kind)
        return stream
    }

    func stop(_ id: UUID) {
        guard let owner, owner.id == id else { return }
        owner.stream.stop()
        self.owner = nil
        changed(type(of: owner.stream).kind)
    }
}

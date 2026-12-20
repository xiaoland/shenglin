import Foundation
import Network
import UIKit

/// The system can complete a pending download while our process is suspended.
/// The system coalesces completion events within each session. The next
/// invitation must not postpone delivery of the one the user just selected.
@MainActor final class SpeakerInvitations: NSObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared = SpeakerInvitations()
    private var sessions = [String: URLSession]()
    private var pending = [String: URLSessionDownloadTask]()
    private var completions = [String: () -> Void]()
    var onInvitation: (() -> Void)?

    private func session(for id: String) -> URLSession {
        if let session = sessions[id] { return session }
        let configuration = URLSessionConfiguration.background(withIdentifier: id)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 86400
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        sessions[id] = session
        return session
    }

    private func identifier(_ peer: String, _ slot: String) -> String {
        "local.shenglin.pad.speaker." + peer + "." + slot
    }

    func listen(_ request: [String: String], from endpoint: NWEndpoint, peer: String) {
        for slot in SpeakerInvitation.slots {
            guard let invitation = SpeakerInvitation(request: request, slot: slot),
                  let url = invitation.url(from: endpoint) else { continue }
            start(url, id: identifier(peer, slot))
        }
    }

    private func start(_ url: URL, id: String) {
        guard pending[id]?.originalRequest?.url != url else { return }
        pending[id]?.cancel()
        let task = session(for: id).downloadTask(with: URLRequest(url: url, timeoutInterval: 180))
        task.priority = URLSessionTask.highPriority
        pending[id] = task
        task.resume()
    }

    func retainOnly(_ peers: Set<String>) {
        let allowed = Set(peers.flatMap { peer in SpeakerInvitation.slots.map { identifier(peer, $0) } })
        for id in sessions.keys where !allowed.contains(id) {
            pending.removeValue(forKey: id)?.cancel()
            sessions.removeValue(forKey: id)?.invalidateAndCancel()
        }
    }

    func resume(_ id: String, completion: @escaping () -> Void) {
        completions[id] = completion
        _ = session(for: id)
    }

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = session.configuration.identifier, pending[id] === task,
              let response = task.response as? HTTPURLResponse, response.statusCode == 200,
              response.url == task.originalRequest?.url,
              let url = response.url, let uuid = UUID(uuidString: url.lastPathComponent),
              let port = url.port.flatMap(UInt16.init(exactly:)),
              let file = try? FileHandle(forReadingFrom: location) else { return }
        defer { try? file.close() }
        let invitation = SpeakerInvitation(port: port, id: uuid)
        guard let data = try? file.read(upToCount: 4096),
              Data(data.drop(while: { $0 == 32 })) == invitation.body else { return }
        onInvitation?()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = session.configuration.identifier, pending[id] === task else { return }
        pending[id] = nil
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let id = session.configuration.identifier else { return }
        completions.removeValue(forKey: id)?()
    }
}

final class SpeakerAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        SpeakerInvitations.shared.resume(identifier, completion: completionHandler)
    }
}

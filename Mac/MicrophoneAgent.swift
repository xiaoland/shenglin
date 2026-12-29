import Darwin
import Foundation
import ServiceManagement
#if canImport(ShenglinCore)
import ShenglinCore
#endif

struct MicrophoneAgentStatus: Codable {
    let pid: pid_t
    let updatedAt: Date
    let error: String?
    let diagnostics: CaptureDiagnostics
    let speaker: String?
    let forensics: [String: ForensicStatus]

    static let plistName = "local.shenglin.microphone.plist"
    static let service = SMAppService.agent(plistName: plistName)
    static let url = MicrophoneStore.url.deletingLastPathComponent()
        .appendingPathComponent("microphone-agent.json")

    static func current() -> Self? {
        guard let data = try? Data(contentsOf: url),
              let status = try? JSONDecoder().decode(Self.self, from: data),
              abs(status.updatedAt.timeIntervalSinceNow) < 2 else { return nil }
        return status
    }
}

enum MicrophoneAgent {
    @MainActor static func run() -> Never {
        let directory = MicrophoneStore.url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.appendingPathComponent("microphone-agent.lock").path,
                              O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { exit(1) }
        let activity = MicrophoneCapture()
        let speaker = RemoteSpeaker()
        let discovery = RemoteMicrophoneDiscovery()
        var lastPublished: MicrophoneAgentStatus?
        var forensics = [String: ForensicStatus]()
        var lastForensicCheck = Date.distantPast
        var forensicCheckPending = false
        let poll: @MainActor @Sendable () -> Void = {
            activity.poll()
            speaker.poll()
            discovery.poll()
            if !forensicCheckPending && Date().timeIntervalSince(lastForensicCheck) >= 1 {
                forensicCheckPending = true
                lastForensicCheck = Date()
                // 诊断队列可能正在扫描磁盘，录音需求检测不能等待它。
                let selectors = activity.selectors
                DispatchQueue.global(qos: .utility).async {
                    let snapshot = Dictionary(uniqueKeysWithValues: selectors.map { ($0, AudioForensics.shared.status(for: $0)) })
                    DispatchQueue.main.async {
                        forensics = snapshot
                        forensicCheckPending = false
                    }
                }
            }
            let now = Date()
            let error = activity.error
            let diagnostics = activity.captureDiagnostics
            if let previous = lastPublished, previous.error == error, previous.diagnostics == diagnostics,
               previous.speaker == speaker.status, previous.forensics == forensics, now.timeIntervalSince(previous.updatedAt) < 1 { return }
            if error != lastPublished?.error, let error { NSLog("Shenglin microphone agent: %@", error) }
            let status = MicrophoneAgentStatus(pid: getpid(), updatedAt: now,
                error: error, diagnostics: diagnostics, speaker: speaker.status, forensics: forensics)
            if let data = try? JSONEncoder().encode(status),
               (try? data.write(to: MicrophoneAgentStatus.url, options: .atomic)) != nil {
                lastPublished = status
            }
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            DispatchQueue.main.async(execute: poll)
        }
        activity.poll()
        RunLoop.current.add(timer, forMode: .common)
        RunLoop.current.run()
        exit(0)
    }
}

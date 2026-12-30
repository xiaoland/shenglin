import Darwin
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

struct ControlRequest: Codable, Sendable {
    enum Command: String, Codable, Sendable {
        case status, driver = "driver.install", stopAgent = "microphone.agent.stop", browser = "browser.state"
        case start = "pair.start", cancel = "pair.cancel", choose = "pair.choose", code = "pair.code"
        case enable = "enabled.on", disable = "enabled.off", target = "target.set"
        case exclude = "exclude.add", include = "exclude.remove", mute = "mute.add", unmute = "mute.remove"
        case add = "microphone.add", remove = "microphone.remove"
        case inputs = "microphone.remote.inputs", share = "microphone.remote.share", unshare = "microphone.remote.unshare"
        case peers = "microphone.remote.peers", mounts = "microphone.remote.mounts", sources = "microphone.remote.sources"
        case mount = "microphone.remote.mount", unmount = "microphone.remote.unmount", gain = "microphone.remote.gain"
        case unknown, unknownMicrophone

        init(from decoder: Decoder) throws {
            let name = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: name) ?? (name.hasPrefix("microphone.remote.") ? .unknownMicrophone : .unknown)
        }
    }

    let command: Command
    var value: String?
    var browser: BrowserSnapshot?
    var sourceID: String?
    var sourceIDs: [String]?
    var gain: Float?
}

struct ControlStatus: Codable {
    struct Device: Codable { let id: UUID; let name: String }
    struct Peer: Codable {
        let id: String
        let name: String
        let platform: PeerPlatform
        let bluetoothVerified: Bool
        let wifiVerified: Bool
        let directVerified: Bool?
        let spaceAllowed: Bool
        let target: Double?
    }
    struct Source: Codable { let selector: String; let name: String; let excluded: Bool; let muted: Bool; let active: Bool; let microphone: String?; let microphoneInUse: Bool; let usageUnknown: Bool? }
    let connection: String
    let paired: Bool
    let enabled: Bool
    let inputCount: Int
    let captureDiagnostics: CaptureDiagnostics?
    let peers: [Peer]
    let driverInstalling: Bool
    let driverInstallStatus: String
    let inputError: String?
    let lastAction: String
    let lastAckSequence: UInt64?
    let loginEnabled: Bool
    let pairingActive: Bool
    let pairingStatus: String
    let pairingAwaitingCode: Bool
    let pairingPadName: String
    let pairingPendingActivation: Bool
    let nearbyPads: [Device]
    let sources: [Source]
    let error: String
}

struct ControlMicrophonePeer: Codable { let id: String; let name: String; let platform: PeerPlatform; var sharedInputUIDs: [String] }

struct ControlResponse: Codable, Sendable {
    var ok = true
    var message: String?
    var status: ControlStatus?
    var browser: BrowserReply?
    var microphonePeers: [ControlMicrophonePeer]?
    var microphones: [PeerMicrophone]?
    var mounts: [DedicatedMicrophone]?
}

enum ControlIPC {
    static let path = ExclusionStore.url.deletingLastPathComponent().appendingPathComponent("control.sock").path

    static func address() throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw NSError(domain: "ShenglinIPC", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("Local control path too long")])
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        return address
    }

    static func exchange(_ request: ControlRequest) throws -> ControlResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw systemError(L("Could not create local connection")) }
        defer { close(fd) }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: request.command.rawValue.hasPrefix("microphone.remote.") ? 25 : 3, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw systemError(L("Could not set local control timeout"))
        }
        var address = try address()
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw systemError(L("Menu bar app is not running or local control is unavailable")) }
        let payload = try JSONEncoder().encode(request) + Data([10])
        try writeAll(payload, to: fd)
        shutdown(fd, SHUT_WR)
        let response = try readLine(from: fd)
        return try JSONDecoder().decode(ControlResponse.self, from: response)
    }

    static func readLine(from fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 65_536 {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 { throw systemError(L("Could not read local control message")) }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
            if let newline = data.firstIndex(of: 10) { return data[..<newline] }
        }
        throw error(L("Incomplete or oversized local control message"))
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = write(fd, base.advanced(by: sent), bytes.count - sent)
                guard count > 0 else { throw systemError(L("Could not send local control message")) }
                sent += count
            }
        }
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "ShenglinIPC", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func systemError(_ message: String) -> NSError {
        let code = errno
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                       userInfo: [NSLocalizedDescriptionKey: "\(message): \(String(cString: strerror(code)))"])
    }
}

final class ControlServer {
    private let fd: Int32
    private let source: DispatchSourceRead
    private let handler: @MainActor @Sendable (ControlRequest) async -> ControlResponse

    init(handler: @escaping @MainActor @Sendable (ControlRequest) async -> ControlResponse) throws {
        self.handler = handler
        let directory = URL(fileURLWithPath: ControlIPC.path).deletingLastPathComponent().path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        guard chmod(directory, 0o700) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = try ControlIPC.address()
        let listening = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listening >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        unlink(ControlIPC.path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listening, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(ControlIPC.path, 0o600) == 0, listen(listening, 8) == 0 else {
            let problem = errno
            close(listening)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(problem))
        }
        fd = listening
        source = DispatchSource.makeReadSource(fileDescriptor: listening, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        source.resume()
    }

    deinit {
        source.cancel()
        close(fd)
        unlink(ControlIPC.path)
    }

    private func acceptConnection() {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        DispatchQueue.global(qos: .utility).async { [handler] in
            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            guard let data = try? ControlIPC.readLine(from: client),
                  let request = try? JSONDecoder().decode(ControlRequest.self, from: data) else {
                close(client)
                return
            }
            Task { @MainActor in
                let response = await handler(request)
                DispatchQueue.global(qos: .utility).async {
                    defer { close(client) }
                    if let data = try? JSONEncoder().encode(response) {
                        try? ControlIPC.writeAll(data + Data([10]), to: client)
                    }
                }
            }
        }
    }
}

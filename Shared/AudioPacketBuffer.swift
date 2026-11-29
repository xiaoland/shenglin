import Foundation

/// The tap never waits for the network; a receiver that falls behind must reconnect.
final class AudioPacketBuffer {
    private let packetBytes: Int
    private let subject: String
    private let condition = NSCondition()
    private var bytes = Data()
    private var failure: Error?
    init(packetBytes: Int = 960 * 4, subject: String = "麦克风") {
        self.packetBytes = packetBytes
        self.subject = subject
    }

    func append(_ data: Data) {
        condition.lock(); defer { condition.unlock() }
        guard failure == nil else { return }
        if bytes.count + data.count > packetBytes * 10 { failure = audioFailure("接收设备未及时读取音频") }
        else { bytes.append(data) }
        condition.signal()
    }
    func close(_ error: Error? = nil) {
        condition.lock(); failure = error ?? audioFailure("\(subject)采集已停止"); bytes.removeAll(); condition.broadcast(); condition.unlock()
    }
    func next() throws -> Data {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(2)
        while bytes.count < packetBytes && failure == nil {
            if !condition.wait(until: deadline) { failure = audioFailure("\(subject)没有返回音频") }
        }
        if let failure { throw failure }
        let result = Data(bytes.prefix(packetBytes)); bytes.removeFirst(packetBytes)
        return result
    }
}

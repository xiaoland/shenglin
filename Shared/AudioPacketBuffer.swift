import Foundation

/// The tap never waits for the network; a receiver that falls behind must reconnect.
public final class AudioPacketBuffer {
    private let packetBytes: Int
    private let subject: String
    private let condition = NSCondition()
    private var bytes = Data()
    private var failure: Error?
    public init(packetBytes: Int = 960 * 4, subject: String = L("Microphone")) {
        self.packetBytes = packetBytes
        self.subject = subject
    }

    public func append(_ data: Data) {
        condition.lock(); defer { condition.unlock() }
        guard failure == nil else { return }
        if bytes.count + data.count > packetBytes * 10 { failure = audioFailure(L("The receiving device did not read audio in time")) }
        else { bytes.append(data) }
        condition.signal()
    }
    public func close(_ error: Error? = nil) {
        condition.lock(); failure = error ?? audioFailure(L("%@ capture stopped", subject)); bytes.removeAll(); condition.broadcast(); condition.unlock()
    }
    func next() throws -> Data {
        guard let packet = try read(until: Date().addingTimeInterval(2)) else {
            throw audioFailure(L("%@ did not return audio", subject))
        }
        return packet
    }

    public func read(until deadline: Date) throws -> Data? {
        condition.lock(); defer { condition.unlock() }
        while bytes.count < packetBytes && failure == nil {
            if !condition.wait(until: deadline) { break }
        }
        if let failure { throw failure }
        guard bytes.count >= packetBytes else { return nil }
        let result = Data(bytes.prefix(packetBytes)); bytes.removeFirst(packetBytes)
        return result
    }
}

import Foundation

/// The tap never waits for the network. Live playback can skip stale audio.
public final class AudioPacketBuffer {
    public enum Overflow { case fail, dropOldest }
    private let overflow: Overflow
    private let packetBytes: Int
    private let subject: String
    private let condition = NSCondition()
    private var bytes = Data()
    private var failure: Error?
    public init(packetBytes: Int = 960 * 4, subject: String = L("Microphone"), overflow: Overflow = .fail) {
        precondition(packetBytes > 0)
        self.overflow = overflow
        self.packetBytes = packetBytes
        self.subject = subject
    }

    public func append(_ data: Data) {
        condition.lock(); defer { condition.unlock() }
        guard failure == nil else { return }
        let excess = bytes.count + data.count - packetBytes * 10
        if excess <= 0 {
            bytes.append(data)
        } else if overflow == .dropOldest {
            // Discard whole packets even if a tap callback straddles a packet boundary.
            let skip = ((excess - 1) / packetBytes + 1) * packetBytes
            if skip >= bytes.count {
                bytes = Data(data.dropFirst(skip - bytes.count))
            } else {
                bytes.removeFirst(skip)
                bytes.append(data)
            }
        } else {
            failure = audioFailure(L("The receiving device did not read audio in time"))
        }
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

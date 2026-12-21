import Foundation

/// The tap never waits for the network. Live playback can skip stale audio.
public final class AudioPacketBuffer {
    public enum Overflow { case fail, dropOldest }
    private let overflow: Overflow
    private let packetBytes: Int
    private let subject: String
    private let condition = NSCondition()
    // Data.removeFirst advances a slice without reclaiming its prefix. Keep
    // storage fixed for the entire stream, including partial tap callbacks.
    private var storage: Data
    private var head = 0
    private var count = 0
    private var failure: Error?

    public init(packetBytes: Int = 960 * 4, subject: String = L("Microphone"), overflow: Overflow = .fail) {
        precondition(packetBytes > 0)
        self.overflow = overflow
        self.packetBytes = packetBytes
        self.subject = subject
        storage = Data(count: packetBytes * 10)
    }

    public func append(_ data: Data) {
        data.withUnsafeBytes { append(contentsOf: $0) }
    }

    public func append(contentsOf input: UnsafeRawBufferPointer) {
        guard let source = input.baseAddress, !input.isEmpty else { return }
        condition.lock(); defer { condition.unlock() }
        guard failure == nil else { return }
        let capacity = storage.count
        let excess = count + input.count - capacity
        var offset = 0
        if excess > 0 {
            guard overflow == .dropOldest else {
                failure = audioFailure(L("The receiving device did not read audio in time"))
                condition.signal()
                return
            }
            // Skip only complete packets, even when the skipped range spans
            // the queue and the beginning of a large incoming callback.
            let skip = ((excess - 1) / packetBytes + 1) * packetBytes
            offset = max(0, skip - count)
            head = (head + skip) % capacity
            count = max(0, count - skip)
        }
        let tail = (head + count) % capacity
        let length = input.count - offset
        let first = min(length, capacity - tail)
        storage.withUnsafeMutableBytes { bytes in
            let target = bytes.baseAddress!
            target.advanced(by: tail).copyMemory(from: source.advanced(by: offset), byteCount: first)
            if first < length {
                target.copyMemory(from: source.advanced(by: offset + first), byteCount: length - first)
            }
        }
        count += length
        if count >= packetBytes { condition.signal() }
    }

    public func close(_ error: Error? = nil) {
        condition.lock()
        failure = error ?? audioFailure(L("%@ capture stopped", subject))
        count = 0
        condition.broadcast()
        condition.unlock()
    }

    func next() throws -> Data {
        guard let packet = try read(until: Date().addingTimeInterval(2)) else {
            throw audioFailure(L("%@ did not return audio", subject))
        }
        return packet
    }

    public func read(until deadline: Date) throws -> Data? {
        var result = Data(count: packetBytes)
        condition.lock(); defer { condition.unlock() }
        while count < packetBytes && failure == nil {
            if !condition.wait(until: deadline) { break }
        }
        if let failure { throw failure }
        guard count >= packetBytes else { return nil }
        // Capacity and head are packet aligned, so reads never straddle the end.
        _ = result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            storage.copyBytes(to: output, from: head..<(head + packetBytes))
        }
        head = (head + packetBytes) % storage.count
        count -= packetBytes
        return result
    }
}

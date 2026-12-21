import Foundation
import ShenglinRust
@testable import ShenglinCore
import XCTest

final class AudioPacketBufferTests: XCTestCase {
    func testAudioRequestsRespectServiceAndPreserveLegacyFields() throws {
        let stream = PeerAudioRequest.stream(source: "ipad.builtin")
        let frame = encodeAudioRequest(request: stream)
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: frame.dropFirst()),
                       ["operation": "stream", "sourceID": "ipad.builtin"])
        XCTAssertEqual(try decodeAudioRequest(kind: .microphone, frame: frame), stream)
        XCTAssertThrowsError(try decodeAudioRequest(kind: .speaker, frame: frame))
        for (kind, request) in [(PeerAudioKind.microphone, PeerAudioRequest.list), (.speaker, .play)] {
            let frame = encodeAudioRequest(request: request)
            XCTAssertEqual(try decodeAudioRequest(kind: kind, frame: frame), request)
            XCTAssertThrowsError(try decodeAudioRequest(kind: kind == .microphone ? .speaker : .microphone, frame: frame))
            XCTAssertEqual(try decodeAudioRequest(kind: kind, frame: encodeAudioRequest(request: .probe)), .probe)
        }
    }

    func testMonoAndStereoPacketsAreNotInterchangeable() throws {
        let legacy = Data(#"{"sampleRate":48000,"packetFrames":960,"channels":1,"encoding":"f32le"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(MicrophoneFormat.self, from: legacy), MicrophoneFormat())
        let mono = Data([2]) + Data(count: 3840)
        XCTAssertEqual(try PeerAudioKind.microphone.pcm(from: mono), Data(count: 3840))
        XCTAssertThrowsError(try PeerAudioKind.speaker.pcm(from: mono))
        XCTAssertThrowsError(try PeerAudioKind.microphone.pcm(from: Data([2]) + Data(count: 7680)))
        let invalid = Data([2]) + [Float.nan].withUnsafeBytes { Data($0) } + Data(count: 3836)
        XCTAssertThrowsError(try PeerAudioKind.microphone.pcm(from: invalid))
    }

    func testPacketBoundariesPreserveSamples() throws {
        let samples = AudioPacketBuffer()
        let first = Data(repeating: 7, count: 960 * 4)
        let second = Data(repeating: 9, count: 960 * 4)
        samples.append(first.prefix(100))
        samples.append(first.dropFirst(100) + second)
        XCTAssertEqual(try samples.next(), first)
        XCTAssertEqual(try samples.next(), second)
    }

    func testSpeakerCanWaitThroughSilenceWithoutDiscardingPartialAudio() throws {
        let packet = Data(repeating: 7, count: SpeakerProtocol.packetBytes)
        let samples = AudioPacketBuffer(packetBytes: packet.count)
        samples.append(packet.prefix(100))
        XCTAssertNil(try samples.read(until: .distantPast))
        samples.append(packet.dropFirst(100))
        XCTAssertEqual(try samples.read(until: .distantPast), packet)
    }

    func testOnlyACompletePacketReleasesTheWaitingReaderAfterAnIdleTimeout() throws {
        let samples = AudioPacketBuffer(packetBytes: 4, overflow: .dropOldest)
        samples.append(Data([1]))
        XCTAssertNil(try samples.read(until: Date().addingTimeInterval(0.01)))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
            samples.append(Data([2]))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
                samples.append(Data([3, 4, 5]))
            }
        }
        XCTAssertEqual(try samples.read(until: Date().addingTimeInterval(1)), Data([1, 2, 3, 4]))
        samples.append(Data([6, 7, 8]))
        XCTAssertEqual(try samples.read(until: .distantPast), Data([5, 6, 7, 8]))
    }

    func testStereoPacketUsesDistinctChannelsAndRejectsInvalidSamples() throws {
        var input = Data([2])
        let stereo: [Float] = [0.75, -0.25]
        for _ in 0..<960 { input.append(stereo.withUnsafeBytes { Data($0) }) }
        let pcm = try PeerAudioKind.speaker.pcm(from: input)
        XCTAssertEqual(pcm.count, 7680)
        XCTAssertEqual(Array(pcm.prefix(8)), stereo.withUnsafeBytes { Array($0) })
        XCTAssertThrowsError(try PeerAudioKind.speaker.pcm(from: input.dropLast()))
        input.replaceSubrange(1..<5, with: withUnsafeBytes(of: Float.nan) { Data($0) })
        XCTAssertThrowsError(try PeerAudioKind.speaker.pcm(from: input))
    }

    func testSpeakerOverrunSkipsOldPacketsAndKeepsPartialFramesAligned() throws {
        let samples = AudioPacketBuffer(packetBytes: 4, overflow: .dropOldest)
        samples.append(Data(0..<40))
        samples.append(Data([40]))
        XCTAssertEqual(try samples.next(), Data(4..<8))
        samples.append(Data(41..<44))
        for offset in stride(from: 8, to: 44, by: 4) {
            XCTAssertEqual(try samples.next(), Data(UInt8(offset)..<UInt8(offset + 4)))
        }
        XCTAssertNil(try samples.read(until: .distantPast))
        samples.append(Data(0..<3))
        samples.append(Data(3..<80))
        XCTAssertEqual(try samples.next(), Data(40..<44))
        samples.close()
        samples.append(Data(0..<80))
        XCTAssertThrowsError(try samples.next())
    }

    func testContinuousTapWrapsWithoutChangingPacketsOrReusingReturnedData() throws {
        let packetSize = SpeakerProtocol.packetBytes
        let samples = AudioPacketBuffer(packetBytes: packetSize, overflow: .dropOldest)
        var retained = Data()
        let pattern = Data((0..<251).map(UInt8.init))
        let stream = Data((0..<64).flatMap { _ in pattern })
        var written = 0, read = 0
        for i in 0..<2_000 {
            // 512-frame callbacks do not line up with 960-frame packets.
            let length = (i.isMultiple(of: 7) ? 511 : 512) * 8
            let offset = written % pattern.count
            stream.withUnsafeBytes {
                samples.append(contentsOf: UnsafeRawBufferPointer(rebasing: $0[offset..<(offset + length)]))
            }
            written += length
            if written - read >= packetSize {
                let packet = try XCTUnwrap(samples.read(until: .distantPast))
                let start = read % pattern.count
                XCTAssertEqual(packet, stream[start..<(start + packetSize)])
                if read == 0 { retained = packet }
                read += packetSize
            }
            XCTAssertNil(try samples.read(until: .distantPast))
        }
        samples.append(Data(repeating: 0, count: packetSize * 10))
        XCTAssertEqual(retained, stream.prefix(packetSize))
    }

    func testWrappedOverflowPreservesTheNextCompletePacket() throws {
        let samples = AudioPacketBuffer(packetBytes: 4, overflow: .dropOldest)
        samples.append(Data(0..<38))
        for _ in 0..<8 { _ = try samples.next() }
        samples.append(Data(38..<75))
        for offset in stride(from: 36, to: 72, by: 4) {
            XCTAssertEqual(try samples.next(), Data(UInt8(offset)..<UInt8(offset + 4)))
        }
        samples.append(Data([75]))
        XCTAssertEqual(try samples.next(), Data(72..<76))
    }

    func testSlowReceiverCannotAccumulateUnboundedAudio() {
        let samples = AudioPacketBuffer()
        samples.append(Data(count: 960 * 4 * 10))
        samples.append(Data([0]))
        XCTAssertThrowsError(try samples.next())
    }

    func testRevocationDiscardsBufferedAudioAndWakesReader() {
        let samples = AudioPacketBuffer()
        samples.append(Data(count: 100))
        let stopped = expectation(description: "blocked reader released")
        DispatchQueue.global().async {
            do { _ = try samples.next(); XCTFail("closed reader returned audio") } catch { }
            stopped.fulfill()
        }
        samples.close()
        samples.append(Data(count: 960 * 4))
        wait(for: [stopped], timeout: 0.5)
        XCTAssertThrowsError(try samples.next())
    }
}

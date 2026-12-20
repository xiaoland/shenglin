import AVFAudio
import Foundation
import XCTest
@testable import ShenglinCore

final class SpeakerOpusTests: XCTestCase {
    func testStereoRoundTripKeepsCadenceChannelsAndBoundedRate() throws {
        let encoder = try XCTUnwrap(SpeakerOpusEncoder())
        let decoder = try XCTUnwrap(SpeakerOpusDecoder())
        var totalBytes = 0, decodedFrames = 0, crossings = [0, 0]
        for packet in 0..<50 {
            var samples = [Float]()
            for i in 0..<SpeakerProtocol.packetFrames {
                let index = packet * SpeakerProtocol.packetFrames + i
                let phase = 2 * Double.pi * Double(index) / 48_000
                samples.append(Float(sin(phase * 440)) * 0.2)
                samples.append(Float(sin(phase * 880)) * 0.2)
            }
            let frame = try encoder.encode(samples.withUnsafeBytes { Data($0) })
            totalBytes += frame.count
            XCTAssertEqual(frame.first, 5)
            XCTAssertThrowsError(try PeerAudioKind.speaker.pcm(from: frame))
            let pcm = try decoder.decode(frame)
            if packet > 0 { XCTAssertEqual(Int(pcm.frameLength), SpeakerProtocol.packetFrames) }
            decodedFrames += Int(pcm.frameLength)
            let channels = try XCTUnwrap(pcm.floatChannelData)
            for channel in 0..<2 {
                let data = UnsafeBufferPointer(start: channels[channel], count: Int(pcm.frameLength))
                XCTAssertTrue(data.allSatisfy(\.isFinite))
                if packet > 0 {
                    for i in 1..<data.count where data[i - 1] < 0 && data[i] >= 0 { crossings[channel] += 1 }
                }
            }
        }
        XCTAssertLessThan(totalBytes, 40_000)
        XCTAssertTrue((47_040...48_000).contains(decodedFrames))
        XCTAssertEqual(Double(crossings[0]), 431, accuracy: 12)
        XCTAssertEqual(Double(crossings[1]), 862, accuracy: 16)
    }

    func testRejectsWrongFormatTruncationAndOversize() throws {
        let decoder = try XCTUnwrap(SpeakerOpusDecoder())
        let encoder = try XCTUnwrap(SpeakerOpusEncoder())
        XCTAssertThrowsError(try encoder.encode(Data(count: SpeakerProtocol.packetBytes - 1)))
        XCTAssertThrowsError(try decoder.decode(Data([2, 0, 0])))
        XCTAssertThrowsError(try decoder.decode(Data([5])))
        XCTAssertThrowsError(try decoder.decode(Data([5]) + Data(count: 1276)))
    }
}

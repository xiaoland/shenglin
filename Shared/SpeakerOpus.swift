import AVFAudio
import Foundation

/// One encrypted record carries one 20 ms stereo Opus packet. Converters keep
/// their prediction state for the duration of a single authenticated stream.
private enum OpusPacket {
    static let type: UInt8 = 5
    static let maxBytes = 1275
    static let frames = AVAudioFrameCount(SpeakerProtocol.packetFrames)
    static func format() -> AVAudioFormat? {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(SpeakerProtocol.sampleRate), mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: frames, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(SpeakerProtocol.channels), mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)
    }

    static func convert(_ converter: AVAudioConverter, from input: AVAudioBuffer, to output: AVAudioBuffer) throws {
        var supplied = false, error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            guard !supplied else { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard supplied, status == .haveData || status == .inputRanDry else {
            throw error ?? audioFailure(L("Invalid speaker audio packet format"))
        }
    }
}

public final class SpeakerOpusEncoder {
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let encoded: AVAudioCompressedBuffer

    public init?() {
        guard let format = OpusPacket.format(),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                      channels: format.channelCount, interleaved: true),
              let converter = AVAudioConverter(from: pcm, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: OpusPacket.frames) else { return nil }
        converter.bitRate = 160_000
        self.converter = converter
        self.input = input
        encoded = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: converter.maximumOutputPacketSize)
    }

    func encode(_ pcm: Data) throws -> Data {
        guard pcm.count == SpeakerProtocol.packetBytes, let samples = input.floatChannelData?[0] else {
            throw audioFailure(L("Invalid speaker audio packet format"))
        }
        input.frameLength = OpusPacket.frames
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
        encoded.packetCount = 0
        try OpusPacket.convert(converter, from: input, to: encoded)
        guard encoded.packetCount == 1, (1...OpusPacket.maxBytes).contains(Int(encoded.byteLength)) else {
            throw audioFailure(L("Invalid speaker audio packet format"))
        }
        return Data([OpusPacket.type]) + Data(bytes: encoded.data, count: Int(encoded.byteLength))
    }
}

final class SpeakerOpusDecoder {
    private let converter: AVAudioConverter
    private let packet: AVAudioCompressedBuffer

    init?() {
        guard let format = OpusPacket.format(),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: format.channelCount),
              let converter = AVAudioConverter(from: format, to: pcm) else { return nil }
        self.converter = converter
        packet = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: OpusPacket.maxBytes)
    }

    func decode(_ frame: Data) throws -> AVAudioPCMBuffer {
        let length = frame.count - 1
        guard frame.first == OpusPacket.type, (1...OpusPacket.maxBytes).contains(length),
              let descriptors = packet.packetDescriptions,
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: OpusPacket.frames) else {
            throw audioFailure(L("Invalid speaker audio packet format"))
        }
        packet.packetCount = 1
        packet.byteLength = UInt32(length)
        frame.dropFirst().copyBytes(to: UnsafeMutableRawBufferPointer(start: packet.data, count: length))
        descriptors[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: OpusPacket.frames,
                                                       mDataByteSize: UInt32(length))
        try OpusPacket.convert(converter, from: packet, to: output)
        // The system decoder trims its priming samples from the first packet.
        guard output.frameLength > 0 else { throw audioFailure(L("Invalid speaker audio packet format")) }
        return output
    }
}

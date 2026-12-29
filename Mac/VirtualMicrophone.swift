import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

struct CaptureDiagnostics: Codable, Equatable {
    let sourceSampleRate: Double?
    let sourceChannels: Int?
    let directFormat: Bool
    let tappedFrames: Int64
    let busyDroppedFrames: Int64
    let conversionDroppedFrames: Int64
    let pushFailedFrames: Int64
    let pushedFrames: Int64
}

final class VirtualMicrophone {
    private enum Counter { static let tapped = 0, busy = 1, conversion = 2, pushFailed = 3, pushed = 4, queued = 5 }
    private static let audioPush: AudioObjectPropertySelector = 0x4e414d50 // NAMP
    private static let deviceMute: AudioObjectPropertySelector = 0x4e414d44 // NAMD
    private static let deviceList: AudioObjectPropertySelector = 0x4e414453 // NADS
    private var inputUnit: AudioUnit?
    private var inputBuffer: AVAudioPCMBuffer?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private let queue = DispatchQueue(label: "Shenglin.VirtualMicrophone")
    // Preserve the three 100 ms tap buffers' backlog budget when AUHAL uses smaller callbacks.
    private var pendingFrameLimit: Int64 = 0
    private let statusLock = NSLock()
    private var pushFailure: OSStatus?
    private var running = false
    private var inactiveSince: TimeInterval?
    private var permissionRequested = false
    private var sourceDeviceID: AudioObjectID?
    private var sourceSampleRate: Double?
    private var sourceChannels: Int?
    private var directFormat = false
    struct Destination {
        let selector: String
        let gain: Float
        let device: AudioObjectID
    }
    // Every local sibling keeps source history. Only active, unmuted devices receive HAL writes.
    private var history = [String]()
    private var destinations = [Destination]()
    private struct PublishedDevice: Encodable, Equatable {
        let bundle, name: String
        let sampleRate, channels: Int
        let remote: Bool
    }
    private static var configured: [PublishedDevice]?
    private static var configuredPlugin: AudioObjectID?
    private static var appliedMute = [AudioObjectID: Bool]()
    enum Input: Hashable {
        case systemDefault(rate: Int, channels: Int)
        case physical(String, rate: Int, channels: Int)
        case remote(RemoteMicrophoneSource)

        init(_ device: DedicatedMicrophone) {
            if let remote = device.remoteSource { self = .remote(remote) }
            else if let uid = device.sourceUID { self = .physical(uid, rate: device.outputSampleRate, channels: device.outputChannels) }
            else { self = .systemDefault(rate: device.outputSampleRate, channels: device.outputChannels) }
        }
    }
    private let input: Input
    private let packets: AudioPacketBuffer?

    func startSharing() throws {
        guard packets != nil, !running else { throw PairingError.invalidMessage }
        try start(device: physicalInputDevice())
    }
    private var remoteCapture: RemoteMicrophoneCapture?
    private var generation = 0
    var remoteError: String? { remoteCapture?.error }
    private let outputSampleRate: Int
    private let outputChannels: Int
    private let counters = UnsafeMutablePointer<Int64>.allocate(capacity: 6)

    init(_ input: Input, packets: AudioPacketBuffer? = nil) {
        self.packets = packets
        self.input = input
        switch input {
        case .systemDefault(let rate, let channels), .physical(_, let rate, let channels):
            outputSampleRate = rate
            outputChannels = channels
        case .remote:
            outputSampleRate = 48000
            outputChannels = 1
        }
        counters.initialize(repeating: 0, count: 6)
    }
    deinit { remoteCapture?.stop(); releaseInput(); counters.deinitialize(count: 6); counters.deallocate() }

    private func add(_ value: Int64, to index: Int) {
        OSAtomicAdd64Barrier(value, counters.advanced(by: index))
    }

    func diagnostics() -> CaptureDiagnostics {
        CaptureDiagnostics(sourceSampleRate: sourceSampleRate, sourceChannels: sourceChannels,
                           directFormat: directFormat,
                           tappedFrames: OSAtomicAdd64Barrier(0, counters.advanced(by: Counter.tapped)),
                           busyDroppedFrames: OSAtomicAdd64Barrier(0, counters.advanced(by: Counter.busy)),
                           conversionDroppedFrames: OSAtomicAdd64Barrier(0, counters.advanced(by: Counter.conversion)),
                           pushFailedFrames: OSAtomicAdd64Barrier(0, counters.advanced(by: Counter.pushFailed)),
                           pushedFrames: OSAtomicAdd64Barrier(0, counters.advanced(by: Counter.pushed)))
    }

    private static func objectID(_ selector: AudioObjectPropertySelector, uid: String) -> AudioObjectID? {
        var address = audioAddress(selector)
        var value: CFString = uid as CFString
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), pointer, &size, &object)
        }
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func deviceID(uid: String) -> AudioObjectID? {
        objectID(kAudioHardwarePropertyTranslateUIDToDevice, uid: uid)
    }
    static var pluginID: AudioObjectID? {
        guard let plugin = objectID(kAudioHardwarePropertyTranslateBundleIDToPlugIn, uid: "local.shenglin.driver") else { return nil }
        var address = audioAddress(deviceList)
        return AudioObjectHasProperty(plugin, &address) ? plugin : nil
    }

    static func observeHALRestart() {
        var address = audioAddress(kAudioHardwarePropertyServiceRestarted)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
            configured = nil
            appliedMute.removeAll()
            observeHALRestart()
        }
    }

    static func prepare(_ devices: [DedicatedMicrophone], muted: Set<String>) throws -> [String: AudioObjectID] {
        guard let plugin = Self.pluginID else {
            configured = nil
            appliedMute.removeAll()
            if devices.isEmpty { return [:] }
            throw NSError(domain: "Shenglin", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("Install a Shenglin driver that supports dedicated microphones")])
        }
        func resolveIDs() -> [String: AudioObjectID] {
            Dictionary(uniqueKeysWithValues: devices.compactMap { device in
                Self.deviceID(uid: device.uid).map { (device.selector, $0) }
            })
        }
        var ids = resolveIDs()
        let specs = devices.map {
            PublishedDevice(bundle: $0.bundle, name: $0.name, sampleRate: $0.outputSampleRate,
                            channels: $0.outputChannels, remote: $0.remoteSource != nil)
        }
        if configured != specs || configuredPlugin != plugin || ids.count != specs.count {
            let data = try PropertyListEncoder().encode(specs)
            try Self.check(setAudioData(plugin, Self.deviceList, data: data as CFData), L("Could not update the dedicated microphone list"))
            configured = specs
            configuredPlugin = plugin
            appliedMute.removeAll()
            ids = resolveIDs()
        }
        let currentIDs = Set(ids.values)
        appliedMute = appliedMute.filter { currentIDs.contains($0.key) }
        for device in devices {
            guard let id = ids[device.selector] else {
                throw NSError(domain: "Shenglin", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: L("Publishing %@. Please wait.", device.deviceName)])
            }
            let isMuted = muted.contains(device.selector)
            guard appliedMute[id] != isMuted else { continue }
            var value: UInt32 = isMuted ? 1 : 0
            let data = withUnsafeBytes(of: &value) { Data($0) }
            try Self.check(setAudioData(id, Self.deviceMute, data: data as CFData), L("Could not mute %@", device.deviceName))
            appliedMute[id] = isMuted
        }
        return ids
    }

    func update(_ outputs: [Destination], history: [String]) throws {
        statusLock.lock()
        let failure = pushFailure
        pushFailure = nil
        statusLock.unlock()
        if let failure {
            suspend()
            try Self.check(failure, L("Could not route the physical microphone to the dedicated device"))
        }
        queue.sync {
            destinations = outputs
            self.history = history
        }
        guard !outputs.isEmpty else {
            guard running else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let first = inactiveSince ?? now
            inactiveSince = first
            if now - first >= 1 { suspend() }
            return
        }
        inactiveSince = nil
        switch input {
        case .remote(let source):
            guard !running else { return }
            try Self.check(primeDestinations(), L("Could not prime remote microphone"))
            let epoch = queue.sync { generation += 1; return generation }
            remoteCapture = RemoteMicrophoneCapture(source: source) { [weak self] pcm in
                try self?.receiveRemotePCM(pcm, epoch: epoch)
            }
            running = true
            sourceSampleRate = 48000; sourceChannels = 1; directFormat = true
            for selector in history {
                AudioForensics.shared.event(selector, "capture-started", ["remotePeer": source.peerID,
                    "remoteInput": source.sourceID, "sourceSampleRate": 48000, "sourceChannels": 1])
            }
        case .systemDefault, .physical:
            let device = try physicalInputDevice()
            if running && (!isCapturing || sourceDeviceID != device) { stop() }
            if !running { try start(device: device) }
        }
    }

    private func receiveRemotePCM(_ pcm: Data, epoch: Int) throws {
        try queue.sync {
            guard generation == epoch, !destinations.isEmpty else { return }
            let frames = Int64(pcm.count / MemoryLayout<Float>.size)
            let hostTime = mach_absolute_time()
            add(frames, to: Counter.tapped)
            for output in destinations {
                let data = MicrophoneGain.apply(pcm, gain: output.gain)
                record(data, for: output.selector, hostTime: hostTime, sampleTime: -1)
                let status = setAudioData(output.device, Self.audioPush, data: data as CFData)
                if status != noErr { add(frames, to: Counter.pushFailed) }
                try Self.check(status, L("Could not write to remote microphone"))
            }
            add(frames, to: Counter.pushed)
        }
    }

    private func record(_ pcm: Data, for selector: String, hostTime: UInt64, sampleTime: Int64) {
        AudioForensics.shared.recordSource(selector, sampleRate: outputSampleRate, channels: outputChannels,
                                           hostTime: hostTime, sampleTime: sampleTime, pcm: pcm)
    }

    func suspend() {
        inactiveSince = nil
        if running { stop() }
    }

    private func physicalInputDevice() throws -> AudioObjectID {
        if case .physical(let sourceUID, _, _) = input {
            guard let selected = Self.deviceID(uid: sourceUID), !isNearbyDevice(selected) else {
                throw NSError(domain: "Shenglin", code: 5,
                    userInfo: [NSLocalizedDescriptionKey: L("Physical microphone unavailable: %@", sourceUID)])
            }
            return selected
        }
        guard let defaultDevice = audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
              defaultDevice != kAudioObjectUnknown,
              !isNearbyDevice(defaultDevice) else {
            throw NSError(domain: "Shenglin", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("Set a physical microphone as the default input. Select the dedicated Shenglin input only in the target app.")])
        }
        return defaultDevice
    }

    private func isNearbyDevice(_ device: AudioObjectID) -> Bool {
        guard let uid = try? audioString(device, kAudioDevicePropertyDeviceUID) else { return true }
        return uid.hasPrefix("local.shenglin.virtual-microphone")
    }

    private func start(device: AudioObjectID) throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            if !permissionRequested {
                permissionRequested = true
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
            throw NSError(domain: "Shenglin", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: L("Allow Shenglin to use the microphone in the system prompt")])
        default:
            throw NSError(domain: "Shenglin", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: L("Allow Shenglin in System Settings → Privacy & Security → Microphone")])
        }
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw NSError(domain: "Shenglin", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: L("Could not create physical microphone input")])
        }
        var created: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &created), L("Could not create physical microphone input"))
        guard let unit = created else {
            throw NSError(domain: "Shenglin", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: L("Physical microphone input missing")])
        }
        inputUnit = unit
        do {
            // An input-only AUHAL keeps each selected source independent of the system output route.
            var enabled: UInt32 = 1, disabled: UInt32 = 0
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input, 1, &enabled, UInt32(MemoryLayout<UInt32>.size)), L("Could not enable physical microphone"))
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output, 0, &disabled, UInt32(MemoryLayout<UInt32>.size)), L("Could not disable microphone output"))
            var selected = device
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global, 0, &selected, UInt32(MemoryLayout<AudioObjectID>.size)), L("Could not select physical microphone"))
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input, 1, &hardware, &size), L("Could not read physical microphone format"))
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let source = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                      sampleRate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame, interleaved: false),
                  let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                      sampleRate: Double(outputSampleRate), channels: source.channelCount, interleaved: false) else {
                throw NSError(domain: "Shenglin", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: L("Physical microphone format unavailable")])
            }
            // AUHAL can change PCM layout, but sample-rate conversion belongs after capture.
            var format = source.streamDescription.pointee
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output, 1, &format, size), L("Could not set physical microphone format"))
            let direct = source.sampleRate == Double(outputSampleRate)
            converter = direct ? nil : AVAudioConverter(from: source, to: target)
            guard direct || converter != nil else {
                throw NSError(domain: "Shenglin", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: L("Could not convert physical microphone format")])
            }
            targetFormat = target
            var callback = AURenderCallbackStruct(inputProc: { context, flags, time, _, frames, _ in
                Unmanaged<VirtualMicrophone>.fromOpaque(context).takeUnretainedValue()
                    .capture(flags: flags, time: time, frames: frames)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback,
                kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), L("Could not set microphone callback"))
            try Self.check(AudioUnitInitialize(unit), L("Could not initialize physical microphone"))
            var maximumFrames: UInt32 = 0
            size = UInt32(MemoryLayout<UInt32>.size)
            try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global, 0, &maximumFrames, &size), L("Could not read microphone buffer size"))
            guard maximumFrames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: maximumFrames) else {
                throw NSError(domain: "Shenglin", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: L("Could not allocate microphone buffer")])
            }
            inputBuffer = buffer
            pendingFrameLimit = Int64(source.sampleRate * 0.3)
            statusLock.lock()
            pushFailure = nil
            statusLock.unlock()
            try Self.check(primeDestinations(), L("Could not prime dedicated microphone"))
            try Self.check(AudioOutputUnitStart(unit), L("Could not start physical microphone"))
            running = true
            sourceDeviceID = device
            sourceSampleRate = source.sampleRate
            sourceChannels = Int(source.channelCount)
            directFormat = direct
            let uid: String
            if case .physical(let id, _, _) = input { uid = id } else { uid = "system-default" }
            for selector in history {
                AudioForensics.shared.event(selector, "capture-started", ["sourceUID": uid,
                    "sourceSampleRate": source.sampleRate, "sourceChannels": source.channelCount,
                    "outputSampleRate": outputSampleRate, "outputChannels": outputChannels])
            }
        } catch {
            releaseInput()
            queue.sync {}
            pendingFrameLimit = 0
            throw error
        }
    }

    private var isCapturing: Bool {
        guard let unit = inputUnit else { return false }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
            kAudioUnitScope_Global, 0, &value, &size) == noErr && value != 0
    }

    private func capture(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                         time: UnsafePointer<AudioTimeStamp>, frames: UInt32) -> OSStatus {
        guard let unit = inputUnit, let buffer = inputBuffer, let target = targetFormat else {
            return kAudioUnitErr_Uninitialized
        }
        let status: OSStatus
        if frames > buffer.frameCapacity { status = kAudioUnitErr_TooManyFramesToProcess }
        else {
            buffer.frameLength = frames
            status = AudioUnitRender(unit, flags, time, 1, frames, buffer.mutableAudioBufferList)
        }
        guard status == noErr else {
            statusLock.lock()
            pushFailure = status
            statusLock.unlock()
            return status
        }
        forward(buffer, when: AVAudioTime(audioTimeStamp: time, sampleRate: buffer.format.sampleRate),
                converter: converter, target: target)
        return noErr
    }

    private func releaseInput() {
        if let unit = inputUnit {
            // Stop callbacks before releasing their unretained owner or reusable PCM buffer.
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        inputUnit = nil
        inputBuffer = nil
        converter = nil
        targetFormat = nil
    }

    private func stop() {
        remoteCapture?.stop()
        remoteCapture = nil
        queue.sync { generation += 1 }
        for selector in history {
            AudioForensics.shared.event(selector, "capture-stopped")
        }
        releaseInput()
        queue.sync {}
        pendingFrameLimit = 0
        running = false
        sourceDeviceID = nil
        sourceSampleRate = nil
        sourceChannels = nil
        directFormat = false
    }

    private func primeDestinations() -> OSStatus {
        let silence = Data(count: 2048 * outputChannels * MemoryLayout<Float>.size) as CFData
        return queue.sync {
            for destination in destinations {
                for _ in 0..<2 {
                    let status = setAudioData(destination.device, Self.audioPush, data: silence)
                    if status != noErr { return status }
                }
            }
            return noErr
        }
    }

    // AUHAL reuses its planar Float32 buffer as soon as the callback returns.
    // Copy only the valid frames into storage owned by the asynchronous push.
    private func interleavedSamples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channels = buffer.floatChannelData else { return nil }
        let mono = buffer.audioBufferList.pointee.mNumberBuffers == 1
        let left = channels[0]
        if outputChannels == 1 {
            if mono { return Array(UnsafeBufferPointer(start: left, count: frames)) }
            let right = channels[1]
            return (0..<frames).map { (left[$0] + right[$0]) * 0.5 }
        }
        let right = channels[mono ? 0 : 1]
        return Array(unsafeUninitializedCapacity: frames * 2) { stereo, count in
            for frame in 0..<frames {
                stereo[frame * 2] = left[frame]
                stereo[frame * 2 + 1] = right[frame]
            }
            count = stereo.count
        }
    }

    private func forward(_ input: AVAudioPCMBuffer, when: AVAudioTime,
                         converter: AVAudioConverter?, target: AVAudioFormat) {
        let sourceFrames = Int64(input.frameLength)
        add(sourceFrames, to: Counter.tapped)
        let queued = OSAtomicAdd64Barrier(sourceFrames, counters.advanced(by: Counter.queued))
        guard queued <= pendingFrameLimit else {
            add(-sourceFrames, to: Counter.queued)
            add(sourceFrames, to: Counter.busy)
            return
        }
        func converted() -> AVAudioPCMBuffer? {
            guard let converter else { return input }
            let capacity = AVAudioFrameCount((Double(input.frameLength) * Double(outputSampleRate) /
                input.format.sampleRate).rounded(.up) + 64)
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
            var supplied = false
            let result = converter.convert(to: output, error: nil) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return input
            }
            return result == .error ? nil : output
        }
        guard let output = converted(), let samples = interleavedSamples(from: output) else {
            add(sourceFrames, to: Counter.conversion)
            add(-sourceFrames, to: Counter.queued)
            return
        }
        let frames = Int(output.frameLength)
        queue.async { [weak self] in
            defer { self?.add(-sourceFrames, to: Counter.queued) }
            guard let self else { return }
            // Bridge once for all sinks, away from the real-time input callback.
            let pcm = samples.withUnsafeBytes { Data($0) }
            if let packets = self.packets { packets.append(pcm); return }
            let hostTime = when.isHostTimeValid ? when.hostTime : mach_absolute_time()
            let sampleTime = when.isSampleTimeValid ? when.sampleTime : -1
            for selector in self.history {
                self.record(pcm, for: selector, hostTime: hostTime, sampleTime: sampleTime)
            }
            guard !self.destinations.isEmpty else { return }
            let strideBytes = self.outputChannels * MemoryLayout<Float>.size
            for frame in stride(from: 0, to: frames, by: 2048) {
                let end = min(frame + 2048, frames)
                let data = pcm[(frame * strideBytes)..<(end * strideBytes)] as CFData
                for output in self.destinations {
                    let status = setAudioData(output.device, Self.audioPush, data: data)
                    if status != noErr {
                        self.add(Int64(frames - frame), to: Counter.pushFailed)
                        self.statusLock.lock()
                        self.pushFailure = status
                        self.statusLock.unlock()
                        return
                    }
                }
            }
            self.add(Int64(frames), to: Counter.pushed)
        }
    }

    private static func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "\(message) (\(status))"])
        }
    }
}

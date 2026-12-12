import AppKit
import CoreAudio
import Darwin
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

func isBrowser(_ identities: Set<String>) -> Bool {
    // WebKit helpers may be shared by several hosts; never treat their mix as one native app.
    let fixed: Set<String> = ["com.apple.Safari", "com.apple.WebKit.WebContent", "com.apple.WebKit.GPU",
        "com.google.Chrome", "org.chromium.Chromium", "net.imput.helium", "org.mozilla.firefox",
        "com.microsoft.edgemac", "com.brave.Browser", "com.operasoftware.Opera", "company.thebrowser.Browser"]
    return identities.contains { identity in
        identity.hasPrefix("bundle:") && fixed.contains { browser in
            String(identity.dropFirst(7)) == browser || String(identity.dropFirst(7)).hasPrefix(browser + ".")
        }
    }
        || identities.contains { $0.contains("/Safari.app/") || $0.contains("/Helium.app/") }
}

func outputAddress(_ selector: AudioObjectPropertySelector,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

struct OutputRoute {
    static let remoteSpeakerPrefix = "local.shenglin.remote-speaker."
    let id: AudioObjectID
    let uid: String
    let volume: Float?
    var isRemoteSpeaker: Bool { uid.hasPrefix(Self.remoteSpeakerPrefix) }

    static func current() throws -> Self {
        guard let id = audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice), id != 0 else {
            throw outputError(L("Default output unavailable"))
        }
        var address = outputAddress(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try outputCheck(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid), L("Read output device ID"))
        guard let uid = uid?.takeRetainedValue() as String? else { throw outputError(L("Output device ID unavailable")) }
        address = outputAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput)
        var volume: Float = -1
        size = UInt32(MemoryLayout<Float>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &volume)
        return Self(id: id, uid: uid, volume: status == noErr && volume.isFinite && (0...1).contains(volume) ? volume : nil)
    }
}

private func outputError(_ message: String) -> NSError {
    NSError(domain: "ShenglinOutput", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
func outputCheck(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw outputError(L("%@ failed (%@)", operation, status)) }
}

private struct OutputProcess: Hashable {
    let object: AudioObjectID
    let pid: pid_t
    let startedSeconds: UInt64
    let startedMicroseconds: UInt64
    let identities: Set<String>

    static func read(_ object: AudioObjectID) -> Self? {
        guard let rawPID = audioProperty(object, kAudioProcessPropertyPID), rawPID > 0 else { return nil }
        let pid = pid_t(rawPID)
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size else { return nil }
        return Self(object: object, pid: pid, startedSeconds: info.pbi_start_tvsec,
                    startedMicroseconds: info.pbi_start_tvusec, identities: sourceIdentities(pid: pid))
    }

    static func active(on device: AudioObjectID) throws -> [Self] {
        var address = outputAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        try outputCheck(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size), L("Read playback process"))
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        if objects.isEmpty { return [] }
        try objects.withUnsafeMutableBufferPointer {
            try outputCheck(AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!), L("Read playback process"))
        }
        return objects.compactMap { object in
            guard audioProperty(object, kAudioProcessPropertyIsRunningOutput) == 1 else { return nil }
            var devicesAddress = outputAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            var devicesSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(object, &devicesAddress, 0, nil, &devicesSize) == noErr,
                  devicesSize == MemoryLayout<AudioObjectID>.size else { return nil }
            var onlyDevice = AudioObjectID(0)
            guard AudioObjectGetPropertyData(object, &devicesAddress, 0, nil, &devicesSize, &onlyDevice) == noErr,
                  onlyDevice == device else { return nil }
            return read(object)
        }
    }
}

func applyOutputGain(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>,
                     gain: Float) -> Bool {
    let outputs = UnsafeMutableAudioBufferListPointer(output)
    for buffer in outputs { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
    let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard gain.isFinite, (0...1).contains(gain), inputs.count == 1, outputs.count == 1,
          inputs[0].mNumberChannels == 2, outputs[0].mNumberChannels == 2,
          inputs[0].mDataByteSize == outputs[0].mDataByteSize, inputs[0].mDataByteSize % 8 == 0,
          let source = inputs[0].mData?.assumingMemoryBound(to: Float.self),
          let destination = outputs[0].mData?.assumingMemoryBound(to: Float.self) else { return false }
    for index in 0..<Int(inputs[0].mDataByteSize) / MemoryLayout<Float>.size {
        destination[index] = source[index] * gain
    }
    return true
}

@available(macOS 14.2, *)
private final class NativeOutputRelay {
    private var tap: AudioObjectID = 0
    private var aggregate: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var running = false
    private let faults = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private let callbacks = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var lastCallbacks: Int64 = 0
    var healthy: Bool {
        let count = OSAtomicAdd64Barrier(0, callbacks)
        if count != lastCallbacks {
            lastCallbacks = count
            lastProgress = ProcessInfo.processInfo.systemUptime
        }
        return OSAtomicAdd64Barrier(0, faults) == 0 && ProcessInfo.processInfo.systemUptime - lastProgress < 2
    }

    init(processes: [OutputProcess], route: OutputRoute, gain: Float) throws {
        faults.initialize(to: 0)
        callbacks.initialize(to: 0)
        do {
            guard gain.isFinite, (0...1).contains(gain), !processes.isEmpty,
                  processes.allSatisfy({ OutputProcess.read($0.object) == $0 }) else {
                throw outputError(L("Playback process changed. Output left unchanged."))
            }
            // First release accepts only the measured output-only, single stereo-stream path.
            // ponytail: duplex/multistream routes need an explicitly verified channel map before capture.
            var address = outputAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var size: UInt32 = 0
            try outputCheck(AudioObjectGetPropertyDataSize(route.id, &address, 0, nil, &size), L("Check output device"))
            guard size == 0 else { throw outputError(L("App volume control unavailable for outputs with input streams")) }
            address = outputAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            try outputCheck(AudioObjectGetPropertyDataSize(route.id, &address, 0, nil, &size), L("Check output stream"))
            guard size == MemoryLayout<AudioObjectID>.size else { throw outputError(L("Devices with multiple output streams are unsupported")) }
            let description = CATapDescription(processes: processes.map(\.object), deviceUID: route.uid, stream: 0)
            description.name = L("Shenglin Other Apps")
            description.isPrivate = true
            description.muteBehavior = .mutedWhenTapped
            try outputCheck(AudioHardwareCreateProcessTap(description, &tap), L("Create app audio tap (check system audio recording access)"))
            address = outputAddress(kAudioTapPropertyFormat)
            var format = AudioStreamBasicDescription()
            size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try outputCheck(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), L("Read output format"))
            guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                  format.mBitsPerChannel == 32, format.mChannelsPerFrame == 2,
                  format.mBytesPerFrame == 8, format.mSampleRate.isFinite, (8000...192000).contains(format.mSampleRate) else {
                throw outputError(L("Unsupported output audio format"))
            }
            let composition: [String: Any] = [kAudioAggregateDeviceNameKey: L("Shenglin App Volume (temporary)"),
                kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceMainSubDeviceKey: route.uid,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: route.uid]],
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                  kAudioSubTapDriftCompensationKey: true]]]
            try outputCheck(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), L("Create app playback device"))
            let faultCount = faults, callbackCount = callbacks
            try outputCheck(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil) { _, input, _, output, _ in
                guard applyOutputGain(input, output, gain: gain) else {
                    OSAtomicAdd64Barrier(1, faultCount)
                    return
                }
                OSAtomicAdd64Barrier(1, callbackCount)
            }, L("Create app playback callback"))
            try outputCheck(AudioDeviceStart(aggregate, io), L("Start app playback"))
            running = true
        } catch {
            stop()
            throw error
        }
    }
    deinit {
        stop()
        faults.deinitialize(count: 1); faults.deallocate()
        callbacks.deinitialize(count: 1); callbacks.deallocate()
    }
    private func stop() {
        if running { AudioDeviceStop(aggregate, io) }
        if let io { AudioDeviceDestroyIOProcID(aggregate, io) }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        io = nil; aggregate = 0; tap = 0; running = false
    }
}

/// Resolve the round once, before the native relay and browser apply their own output rules.
struct OutputRound {
    enum NativeAction {
        case restore, routed, preserve, unavailable(String)
        case adjust(OutputRoute, Float)
    }

    private var baseline: OutputRoute?
    private(set) var manual = false
    private(set) var target: Float?
    var browserGain: Float { manual ? 1 : target ?? 1 }

    mutating func decide(local: Float?, remote: Float?, manualOverride: Bool,
                         readRoute: () throws -> OutputRoute = OutputRoute.current) -> NativeAction {
        guard let gain = VolumePolicy.quietTarget(local: local, remote: remote) else {
            self = OutputRound()
            return .restore
        }
        target = gain
        if remote != nil && manualOverride { manual = true }
        let route: OutputRoute
        do { route = try readRoute() }
        catch { return .unavailable(error.localizedDescription) }
        if route.isRemoteSpeaker { return .routed }
        if let baseline {
            if route.uid != baseline.uid { manual = true }
            if let volume = route.volume, let initial = baseline.volume, abs(volume - initial) > 0.005 {
                manual = true
            }
        } else { baseline = route }
        return manual ? .preserve : .adjust(route, gain)
    }
}

@MainActor final class ApplicationOutput {
    private var relay: AnyObject?
    private var selected = Set<OutputProcess>()
    private var gain: Float?
    private var failed = false
    private(set) var status = L("App volume unchanged")

    func update(_ action: OutputRound.NativeAction, protected: Set<String>, inputKnown: Bool) -> String {
        let route: OutputRoute, requested: Float
        switch action {
        case .restore:
            let hadRelay = relay != nil
            relay = nil; selected = []; gain = nil; failed = false
            status = L("App volume unchanged")
            return hadRelay ? "restored" : "alreadyRestored"
        case .routed:
            relay = nil; selected = []; gain = nil
            status = L("App volume adjustments paused while streaming to a remote speaker")
            return "outputRouted"
        case .preserve:
            relay = nil; status = L("Kept your volume or output selection for this session")
            return "preservedManual"
        case .unavailable(let message):
            relay = nil; selected = []; failed = true; status = message
            return "outputUnsupported"
        case .adjust(let output, let target):
            route = output; requested = target
        }
        do {
            guard inputKnown else { relay = nil; selected = []; status = L("Input state unknown. App volume unchanged."); return "unknown" }
            guard #available(macOS 14.2, *) else { status = L("App volume control requires macOS 14.2 or later"); return "outputUnsupported" }
            if let relay = relay as? NativeOutputRelay, !relay.healthy {
                failed = true; self.relay = nil
                status = L("App playback interrupted. Native app volume restored for this session.")
            }
            guard !failed else { return "outputUnsupported" }
            // The GUI and the audio agent run the same executable, even before status is written.
            let ownIdentities = sourceIdentities(pid: getpid())
            let processes = try OutputProcess.active(on: route.id).filter {
                $0.pid != getpid() && $0.identities.isDisjoint(with: ownIdentities) &&
                VolumePolicy.outputGain(identities: $0.identities, protected: protected,
                                        browser: isBrowser($0.identities), requested: requested) < 1
            }
            let next = Set(processes)
            if next != selected || gain != requested {
                relay = nil
                selected = next; gain = requested
                if !processes.isEmpty { relay = try NativeOutputRelay(processes: processes, route: route, gain: requested) }
            }
            let names = Set(processes.compactMap { process in
                NSWorkspace.shared.runningApplications.first { app in
                    app.activationPolicy == .regular && app.bundleIdentifier.map { process.identities.contains("bundle:\($0)") } == true
                }?.localizedName ?? NSRunningApplication(processIdentifier: process.pid)?.localizedName
                    ?? executablePath(pid: process.pid).map { URL(fileURLWithPath: $0).lastPathComponent }
            }).sorted()
            status = processes.isEmpty ? L("Input apps unchanged. No other native apps to turn down.") : L("Lowered volume: %@", names.joined(separator: ", "))
            return processes.isEmpty ? "alreadyQuiet" : "selectiveApplied"
        } catch {
            relay = nil; selected = []; failed = true
            status = error.localizedDescription
            return "outputUnsupported"
        }
    }
}

// Bounded hardware validation uses this exact relay implementation and a single disposable afplay source.
// It doesn't start coordination, register the microphone service, or change system volume.
enum ApplicationOutputValidation {
    static func run() -> Never {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--output-validation"), arguments.count == index + 4,
              let pid = pid_t(arguments[index + 1]), pid > 0,
              let seconds = Int(arguments[index + 2]), (1...60).contains(seconds),
              let gain = Float(arguments[index + 3]), gain.isFinite, (0...1).contains(gain),
              executablePath(pid: pid) == "/usr/bin/afplay", #available(macOS 14.2, *) else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.global(qos: .userInitiated).async {
            var relay: NativeOutputRelay?
            do {
                var target = pid
                var object = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
                var address = outputAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
                try outputCheck(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                    UInt32(MemoryLayout<pid_t>.size), &target, &size, &object), L("Read test audio source"))
                guard let process = OutputProcess.read(object), process.pid == pid else { throw outputError(L("Test audio source exited")) }
                let route = try OutputRoute.current()
                relay = try NativeOutputRelay(processes: [process], route: route, gain: gain)
                print("OUTPUT_VALIDATION_READY target=\(pid) gain=\(gain) device=\(route.uid)"); fflush(stdout)
                for _ in 0..<(seconds * 20) {
                    guard relay?.healthy == true, try OutputRoute.current().uid == route.uid,
                          OutputProcess.read(object) == process else { throw outputError(L("Test audio source, route or playback status changed")) }
                    usleep(50_000)
                }
                relay = nil
                print("OUTPUT_VALIDATION_RELEASED"); fflush(stdout)
                exit(0)
            } catch {
                relay = nil
                fputs(L("Output verification failed: %@\n", error.localizedDescription), stderr)
                exit(1)
            }
        }
        app.run()
        exit(1)
    }
}

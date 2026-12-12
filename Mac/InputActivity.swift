import CoreAudio
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

func audioProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
    var address = AudioObjectPropertyAddress(mSelector: selector,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var result: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr ? result : nil
}

func activeInputDevices(ignoringPIDs: Set<pid_t> = []) -> [pid_t: Set<AudioObjectID>]? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard !objects.isEmpty else { return [:] }
    let status = objects.withUnsafeMutableBufferPointer { buffer in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, buffer.baseAddress!)
    }
    guard status == noErr else { return nil }
    var running = [pid_t: Set<AudioObjectID>]()
    let ownPID = getpid()
    let ownExecutable = executablePath(pid: ownPID)
    for object in objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
        guard let active = audioProperty(object, kAudioProcessPropertyIsRunningInput) else { return nil }
        guard active == 1 else { continue }
        guard let rawPID = audioProperty(object, kAudioProcessPropertyPID) else { return nil }
        let pid = pid_t(rawPID)
        // Our output tap reports running input with no input devices. Ignore internal audio I/O
        // before querying those devices, including the GUI when this observer runs in its agent.
        if pid == ownPID || ignoringPIDs.contains(pid) ||
            (ownExecutable.map { executablePath(pid: pid) == $0 } ?? false) { continue }
        do {
            var devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices,
                                                            mScope: kAudioObjectPropertyScopeInput,
                                                            mElement: kAudioObjectPropertyElementMain)
            var devicesSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(object, &devicesAddress, 0, nil, &devicesSize) == noErr else { return nil }
            var devices = [AudioObjectID](repeating: 0, count: Int(devicesSize) / MemoryLayout<AudioObjectID>.size)
            // Tap-only processes can report input activity with no input device association.
            guard !devices.isEmpty else { continue }
            let devicesStatus = devices.withUnsafeMutableBufferPointer { buffer in
                AudioObjectGetPropertyData(object, &devicesAddress, 0, nil, &devicesSize, buffer.baseAddress!)
            }
            guard devicesStatus == noErr else { return nil }
            let actual = devices.prefix(Int(devicesSize) / MemoryLayout<AudioObjectID>.size)
            guard !actual.isEmpty else { continue }
            running[pid, default: []].formUnion(actual)
        }
    }
    return running
}

func activeInputPIDs(on device: AudioObjectID? = nil) -> Set<pid_t>? {
    guard let inputs = activeInputDevices() else { return nil }
    return Set(inputs.compactMap { pid, devices in device.map { devices.contains($0) } ?? true ? pid : nil })
}

enum InputObservation {
    case active(Int, Bool)
    case unavailable(String)

    var count: Int {
        if case .active(let count, _) = self { return count }
        return 0
    }

    var localRecording: Bool {
        if case .active(_, let recording) = self { return recording }
        return false
    }

    var error: String? {
        if case .unavailable(let message) = self { return message }
        return nil
    }

    var needsQuiet: Bool { count > 0 }
}

final class InputActivity {
    private var previous: Set<pid_t>?
    private var previousLocalRecording = false
    private var lastError: String?
    private let changed: (InputObservation) -> Void
    private(set) var lastObservation = InputObservation.active(0, false)
    // Excluding a source from remote requests must not remove its output protection.
    private(set) var protectedPIDs = Set<pid_t>()
    private(set) var protectedIdentities = Set<String>()
    private(set) var participatingPIDs = Set<pid_t>()
    private(set) var localDemandPIDs = Set<pid_t>()

    init(changed: @escaping (InputObservation) -> Void) {
        self.changed = changed
    }

    private func unavailable(_ message: String) {
        protectedPIDs = []
        protectedIdentities = []
        participatingPIDs = []
        localDemandPIDs = []
        guard lastError != message else { return }
        print(message)
        lastError = message
        previous = nil
        previousLocalRecording = false
        // Unknown input state must not keep a stale request to lower iPad volume.
        lastObservation = .unavailable(message)
        changed(lastObservation)
    }

    func poll() {
        guard let inputs = activeInputDevices() else {
            unavailable(L("Core Audio input query failed"))
            return
        }
        let current = Set(inputs.keys)
        let excluded: Set<String>
        let muted: Set<String>
        let microphones: [DedicatedMicrophone]
        do {
            excluded = try ExclusionStore.load()
            muted = try MuteStore.load()
            microphones = try MicrophoneStore.load()
        } catch {
            unavailable(L("Could not read app settings: %@", error))
            return
        }
        let identities = Dictionary(uniqueKeysWithValues: current.map { ($0, sourceIdentities(pid: $0)) })
        var considered = InputExclusionPolicy.activePIDs(identities, excluded: excluded)
        protectedPIDs = current
        protectedIdentities = identities.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        let mutedIDs = Set(microphones.filter { muted.contains($0.selector) }
            .compactMap { VirtualMicrophone.deviceID(uid: $0.uid) })
        let mutedPIDs = DedicatedInputPolicy.mutedPIDs(inputs, mutedDevices: mutedIDs)
        considered.subtract(mutedPIDs)
        participatingPIDs = considered
        localDemandPIDs = current.subtracting(mutedPIDs)
        let localRecording = !localDemandPIDs.isEmpty
        guard considered != previous || localRecording != previousLocalRecording || lastError != nil else { return }
        previous = considered
        previousLocalRecording = localRecording
        lastError = nil
        lastObservation = .active(considered.count, localRecording)
        changed(lastObservation)
    }
}

/// Feeds only this driver's input-only devices. Process identity and audio coordination
/// belong to InputActivity in the GUI.
final class MicrophoneCapture {
    private struct Group: Hashable {
        let sourceUID: String?
        let sampleRate: Int
        let channels: Int
        let remoteSource: RemoteMicrophoneSource?
        init(_ device: DedicatedMicrophone) {
            sourceUID = device.sourceUID
            sampleRate = device.outputSampleRate
            channels = device.outputChannels
            remoteSource = device.remoteSource
        }
    }
    private var captures = [Group: VirtualMicrophone]()
    private(set) var error: String?

    init() { VirtualMicrophone.observeHALRestart() }

    var captureDiagnostics: CaptureDiagnostics {
        let values = captures.values.map { $0.diagnostics() }
        return CaptureDiagnostics(sourceSampleRate: values.count == 1 ? values[0].sourceSampleRate : nil,
            sourceChannels: values.count == 1 ? values[0].sourceChannels : nil,
            directFormat: values.count == 1 && values[0].directFormat,
            tappedFrames: values.reduce(0) { $0 + $1.tappedFrames },
            busyDroppedFrames: values.reduce(0) { $0 + $1.busyDroppedFrames },
            conversionDroppedFrames: values.reduce(0) { $0 + $1.conversionDroppedFrames },
            pushFailedFrames: values.reduce(0) { $0 + $1.pushFailedFrames },
            pushedFrames: values.reduce(0) { $0 + $1.pushedFrames })
    }

    func poll() {
        do {
            let microphones = try MicrophoneStore.load()
            let muted = try MuteStore.load()
            let ids = try VirtualMicrophone.prepare(microphones, muted: muted)
            let groups = Dictionary(grouping: microphones, by: Group.init)
            for key in Array(captures.keys) where groups[key] == nil { captures.removeValue(forKey: key)?.suspend() }
            var problems = [String]()
            for (key, devices) in groups {
                let capture = captures[key] ?? VirtualMicrophone(sourceUID: key.sourceUID,
                    sampleRate: key.sampleRate, channels: key.channels, remoteSource: key.remoteSource)
                captures[key] = capture
                do {
                    let activeDevices = try devices.compactMap { device -> AudioObjectID? in
                        guard let id = ids[device.selector], !muted.contains(device.selector) else { return nil }
                        guard let running = audioProperty(id, kAudioDevicePropertyDeviceIsRunningSomewhere) else {
                            throw MicrophoneProtocol.failure(L("Could not determine whether %@ is in use", device.deviceName))
                        }
                        return running != 0 ? id : nil
                    }
                    try capture.update(activeDevices: activeDevices, group: devices, ids: ids)
                    if let error = capture.remoteError {
                        problems.append("\(devices.map(\.name).joined(separator: ", ")): \(error)")
                    }
                } catch {
                    capture.suspend()
                    problems.append("\(devices.map(\.name).joined(separator: ", ")): \(error.localizedDescription)")
                }
                AudioForensics.shared.performance(devices, capture: capture.diagnostics())
            }
            AudioForensics.shared.poll(microphones, ids: ids)
            let problem = problems.isEmpty ? nil : L("Dedicated microphone unavailable: %@", problems.joined(separator: " · "))
            if problem != error {
                for device in microphones {
                    AudioForensics.shared.event(device.selector, problem == nil ? "capture-recovered" : "capture-error",
                        problem.map { ["error": $0] } ?? [:])
                }
            }
            error = problem
        } catch {
            for capture in captures.values { capture.suspend() }
            self.error = error.localizedDescription
        }
    }
}

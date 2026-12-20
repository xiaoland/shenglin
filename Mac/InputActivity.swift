import CoreAudio
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

func activeInputDevices() -> [pid_t: Set<AudioObjectID>]? {
    guard let objects = try? audioObjects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return nil }
    var running = [pid_t: Set<AudioObjectID>]()
    let ownPID = getpid()
    let ownExecutable = executablePath(pid: ownPID)
    for object in objects {
        guard let active = audioProperty(object, kAudioProcessPropertyIsRunningInput) else { return nil }
        guard active == 1 else { continue }
        guard let rawPID = audioProperty(object, kAudioProcessPropertyPID) else { return nil }
        let pid = pid_t(rawPID)
        // Our output tap reports running input with no input devices. Ignore internal audio I/O
        // before querying those devices, including the GUI when this observer runs in its agent.
        if pid == ownPID ||
            (ownExecutable.map { executablePath(pid: pid) == $0 } ?? false) { continue }
        guard let devices = try? audioObjects(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) else { return nil }
        // An output tap can report input activity without any input devices.
        if !devices.isEmpty { running[pid, default: []].formUnion(devices) }
    }
    return running
}

func inputDevicesIdle(_ ids: Set<AudioObjectID>) -> Bool {
    ids.isEmpty || activeInputDevices()?.values.allSatisfy { ids.isDisjoint(with: $0) } == true
}

struct InputSnapshot: Equatable {
    let excluded: Set<String>
    let settings: MicrophoneStore
    let activeMicrophones: Set<String>?
    let identities: [pid_t: Set<String>]
    let protectedIdentities: Set<String>
    let native: [pid_t: Set<String>]
    let localRecording: Bool
    let localDemand: Bool
    let count: Int?

    var outputKnown: Bool { activeMicrophones != nil && identities.values.allSatisfy { !$0.isEmpty } }

    init() throws {
        excluded = try ExclusionStore.load()
        settings = try MicrophoneStore.load()
        let scan = activeInputDevices()
        let inputs = scan ?? [:]
        let active = Set(inputs.values.joined())
        var used = Set<String>(), silent = Set<AudioObjectID>()
        for mic in settings.devices where !active.isEmpty {
            guard let id = VirtualMicrophone.deviceID(uid: mic.uid), active.contains(id) else { continue }
            used.insert(mic.selector)
            if settings.muted.contains(mic.selector) { silent.insert(id) }
        }
        activeMicrophones = scan == nil ? nil : used

        // Even muted and excluded inputs protect their process from output attenuation.
        let ids = Dictionary(uniqueKeysWithValues: inputs.keys.map { ($0, sourceIdentities(pid: $0)) })
        identities = ids
        protectedIdentities = Set(ids.values.joined())
        native = ids.filter { !$0.value.isEmpty && !isBrowser($0.value) }
        let audible = Set(inputs.keys).subtracting(DedicatedInputPolicy.mutedPIDs(inputs, mutedDevices: silent))
        localRecording = !audible.isEmpty
        localDemand = !audible.isDisjoint(with: native.keys)
        let participants = audible.intersection(InputExclusionPolicy.activePIDs(ids, excluded: excluded))
        let known = participants.intersection(native.keys).count
        // An unidentified participant cannot prove silence, but a known recording wins.
        count = known > 0 || (scan != nil && participants.allSatisfy { ids[$0]?.isEmpty == false }) ? known : nil
    }
}

/// Feeds only this driver's input-only devices. Process identity and audio coordination
/// belong to InputSnapshot in the GUI.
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

    private(set) var selectors = [String]()

    func poll() {
        do {
            let settings = try MicrophoneStore.load()
            let microphones = settings.devices
            let muted = settings.muted
            selectors = microphones.map(\.selector)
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

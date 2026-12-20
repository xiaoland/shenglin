import AVFAudio
import Foundation
import ObjectiveC.runtime
import Darwin

enum VolumeResult: String {
    case applied, alreadyQuiet, alreadyBelowTarget, restored, restoring, alreadyRestored
    case preservedManualOrRoute, protectedLocal, unknown, unsupported
    case readFailed, readFailedAfterSet, setFailed, restoreFailed

    var failedToRestore: Bool { self == .restoreFailed || self == .readFailed || self == .readFailedAfterSet }
}

@MainActor final class VolumeCoordinator {
    private typealias Get = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<Float>, NSString) -> Bool
    private typealias Set = @convention(c) (AnyObject, Selector, Float, NSString) -> Bool
    private let stateKey = "ShenglinQuietSnapshot"
    private let controller: AnyObject
    private let getter: Get
    private let setter: Set
    private let category: NSString = "Audio/Video"
    private var snapshot: QuietSnapshot? {
        didSet {
            UserDefaults.standard.set(snapshot.flatMap { try? JSONEncoder().encode($0) }, forKey: stateKey)
            UserDefaults.standard.synchronize()
        }
    }
    private var restoreTimer: Timer?
    private var restoreStepCount = 0
    private var restoreStart: Float = 0
    private var roundBaseline: QuietSnapshot?
    var hasSnapshot: Bool { snapshot != nil }

    init?() {
        _ = dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_LAZY | RTLD_LOCAL)
        // Private Objective-C ABI: reject changed signatures before casting IMPs to C functions.
        guard let cls = NSClassFromString("AVSystemController"),
              let shared = class_getClassMethod(cls, NSSelectorFromString("sharedAVSystemController")),
              let get = class_getInstanceMethod(cls, NSSelectorFromString("getVolume:forCategory:")),
              let set = class_getInstanceMethod(cls, NSSelectorFromString("setVolumeTo:forCategory:")),
              method_getTypeEncoding(shared).map({ String(cString: $0) }) == "@16@0:8",
              method_getTypeEncoding(get).map({ String(cString: $0) }) == "B32@0:8^f16@24",
              method_getTypeEncoding(set).map({ String(cString: $0) }) == "B28@0:8f16@20" else { return nil }
        typealias Shared = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>
        controller = unsafeBitCast(method_getImplementation(shared), to: Shared.self)(cls, NSSelectorFromString("sharedAVSystemController")).takeUnretainedValue()
        getter = unsafeBitCast(method_getImplementation(get), to: Get.self)
        setter = unsafeBitCast(method_getImplementation(set), to: Set.self)
        if let data = UserDefaults.standard.data(forKey: stateKey) {
            snapshot = try? JSONDecoder().decode(QuietSnapshot.self, from: data)
        }
    }

    private func route() -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.map { "\($0.portType.rawValue):\($0.uid)" }.joined(separator: "|")
    }

    func current() -> Float? {
        var value: Float = -1
        return getter(controller, NSSelectorFromString("getVolume:forCategory:"), &value, category) && value.isFinite && (0...1).contains(value) ? value : nil
    }

    private func write(_ value: Float) -> Bool {
        setter(controller, NSSelectorFromString("setVolumeTo:forCategory:"), value, category)
    }

    func setSpeakerVolume(_ value: Float) -> Bool {
        guard (0...1).contains(value), write(value) else { return false }
        // A deliberate edit also supersedes any pending automatic volume restoration.
        _ = release(manual: true)
        return true
    }

    func manualOrRouteChanged() -> Bool {
        guard let saved = snapshot ?? roundBaseline, let now = current() else { return false }
        return VolumePolicy.restore(current: now, route: route(), snapshot: saved) == nil
    }

    // Only a remote demand owns a baseline. Repeated input checks must not replace it.
    func pauseForLocalInput() -> VolumeResult {
        guard roundBaseline == nil else { return .alreadyRestored }
        let result = restoreNow()
        if !result.failedToRestore, let now = current() {
            roundBaseline = QuietSnapshot(original: now, applied: now, route: route())
        }
        return result
    }

    // Our input session may reroute output; a real volume change still counts as user takeover.
    func inputSessionRouteChanged() {
        guard let baseline = roundBaseline, let now = current(), abs(now - baseline.applied) <= 0.005 else { return }
        roundBaseline = QuietSnapshot(original: baseline.original, applied: baseline.applied, route: route())
    }

    private func stopRamp() {
        restoreTimer?.invalidate()
        restoreTimer = nil
    }

    func release(manual: Bool) -> VolumeResult {
        roundBaseline = nil
        guard let saved = snapshot else { return .alreadyRestored }
        if manual {
            stopRamp()
            snapshot = nil
            return .preservedManualOrRoute
        }
        guard restoreTimer == nil else { return .alreadyRestored }
        guard let now = current() else { return .readFailed }
        guard let original = VolumePolicy.restore(current: now, route: route(), snapshot: saved) else {
            snapshot = nil
            return .preservedManualOrRoute
        }
        guard abs(original - now) > 0.005 else {
            snapshot = nil
            return .alreadyRestored
        }
        restoreStart = now
        restoreStepCount = 0
        restoreTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in self?.restoreStep(timer) }
        }
        return .restoring
    }

    private func restoreStep(_ timer: Timer) {
        guard timer === restoreTimer, let saved = snapshot else { return }
        guard let now = current() else { return stopRamp() }
        guard let original = VolumePolicy.restore(current: now, route: route(), snapshot: saved) else {
            snapshot = nil
            return stopRamp()
        }
        restoreStepCount += 1
        let next = restoreStart + (original - restoreStart) * Float(restoreStepCount) / 8
        guard write(next) else { return stopRamp() }
        snapshot = QuietSnapshot(original: original, applied: next, route: saved.route)
        guard let actual = current() else { return stopRamp() }
        if restoreStepCount == 8 {
            stopRamp()
            snapshot = nil
        } else {
            snapshot = QuietSnapshot(original: original, applied: actual, route: saved.route)
        }
    }

    func lower(to target: Float) -> VolumeResult {
        stopRamp()
        guard let now = current() else { return .readFailed }
        let route = route()
        let previous = snapshot
        let baseline = previous ?? roundBaseline
        roundBaseline = nil
        if let baseline, VolumePolicy.restore(current: now, route: route, snapshot: baseline) == nil {
            if previous != nil { snapshot = nil }
            return .preservedManualOrRoute
        }
        guard let wanted = VolumePolicy.target(current: now, configured: target) else {
            if previous != nil { return .alreadyQuiet }
            roundBaseline = QuietSnapshot(original: now, applied: now, route: route)
            return .alreadyBelowTarget
        }
        let original = previous?.original ?? now
        // Persist the original before the first write and keep it across target changes.
        snapshot = QuietSnapshot(original: original, applied: wanted, route: route)
        guard write(wanted) else {
            snapshot = previous
            return .setFailed
        }
        guard let actual = current() else { return .readFailedAfterSet }
        snapshot = QuietSnapshot(original: original, applied: actual, route: route)
        return .applied
    }

    func restoreNow() -> VolumeResult {
        stopRamp()
        guard let now = current() else { return .readFailed }
        guard let saved = snapshot else { return .alreadyRestored }
        guard let original = VolumePolicy.restore(current: now, route: route(), snapshot: saved) else {
            snapshot = nil
            return .preservedManualOrRoute
        }
        guard write(original) else { return .restoreFailed }
        snapshot = QuietSnapshot(original: original, applied: original, route: saved.route)
        guard current() != nil else { return .readFailedAfterSet }
        snapshot = nil
        return .restored
    }
}

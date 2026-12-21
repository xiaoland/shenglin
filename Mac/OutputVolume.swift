import CoreAudio
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

// Only migrates a volume change owned by the previous whole-device implementation.
// New coordination must use ApplicationOutput and must never create this snapshot.
@MainActor enum LegacyOutputRecovery {
    static func recover() -> String? {
        let preferences = MacPreferences.defaults
        let key = "ShenglinMacQuietSnapshot"
        guard let data = preferences.data(forKey: key) else { return nil }
        var address = audioAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput)
        var settable = DarwinBoolean(false)
        guard let snapshot = try? JSONDecoder().decode(QuietSnapshot.self, from: data),
              let output = try? OutputRoute.current(), let volume = output.volume,
              AudioObjectIsPropertySettable(output.id, &address, &settable) == noErr, settable.boolValue,
              var original = VolumePolicy.restore(current: volume, route: output.uid, snapshot: snapshot) else {
            preferences.removeObject(forKey: key)
            return nil
        }
        guard AudioObjectSetPropertyData(output.id, &address, 0, nil, UInt32(MemoryLayout<Float>.size), &original) == noErr else {
            return L("The previous version of Shenglin did not restore volume. Check your system volume.")
        }
        preferences.removeObject(forKey: key)
        preferences.synchronize()
        return nil
    }
}

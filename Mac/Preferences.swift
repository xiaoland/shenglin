import Foundation

enum MacPreferences {
    static let defaults = UserDefaults(suiteName: "local.shenglin.preferences")!

    static func nextSequence() -> UInt64 {
        // The sequence is not secret; only the pairing key belongs in Keychain.
        let preferences = defaults
        let saved = preferences.string(forKey: "peerSequenceV3").flatMap(UInt64.init) ?? 0
        let clock = UInt64(Date().timeIntervalSince1970 * 1000)
        let next = max(clock, saved + 1)
        preferences.set(String(next), forKey: "peerSequenceV3")
        preferences.synchronize()
        return next
    }
}

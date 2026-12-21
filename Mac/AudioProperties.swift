import CoreAudio
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

func audioAddress(_ selector: AudioObjectPropertySelector,
                  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func setAudioData(_ deviceID: AudioObjectID, _ selector: AudioObjectPropertySelector, data: CFData) -> OSStatus {
    var address = audioAddress(selector)
    var value = data
    return withUnsafePointer(to: &value) { pointer in
        AudioObjectSetPropertyData(deviceID, &address, 0, nil,
                                   UInt32(MemoryLayout<CFData>.size), pointer)
    }
}

func audioProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
    var address = audioAddress(selector, scope: scope)
    var result: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr ? result : nil
}

func audioCheck(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                      userInfo: [NSLocalizedDescriptionKey: L("%@ failed (%@)", operation, status)])
    }
}

func audioString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, operation: String = #function) throws -> String? {
    var address = audioAddress(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    try audioCheck(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), operation)
    return value?.takeRetainedValue() as String?
}

// Core Audio can return a shorter list than the size query, including no objects at all.
func audioObjects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                  operation: String = #function) throws -> ArraySlice<AudioObjectID> {
    var address = audioAddress(selector, scope: scope)
    var size: UInt32 = 0
    try audioCheck(AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size), operation)
    let stride = MemoryLayout<AudioObjectID>.stride
    guard size > 0 else { return [] }
    func count(_ bytes: UInt32) throws -> Int {
        guard Int(bytes).isMultiple(of: stride) else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadPropertySizeError)) }
        return Int(bytes) / stride
    }
    var ids = [AudioObjectID](repeating: 0, count: try count(size))
    try ids.withUnsafeMutableBufferPointer { buffer in
        try audioCheck(AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer.baseAddress!), operation)
    }
    return ids.prefix(try count(size))
}

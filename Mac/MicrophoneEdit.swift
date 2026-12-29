import Foundation
import CryptoKit
#if canImport(ShenglinCore)
import ShenglinCore
#endif

extension MicrophoneStore {
    static func peer(_ id: String) throws -> PairedPeer {
        guard let peer = try PairingStore.audioPeers().first(where: { MicrophoneProtocol.peerID($0) == id }) else {
            throw MicrophoneProtocol.failure(L("Paired device not found"))
        }
        return peer
    }

    private static func remoteDevice(peerID: String, name: String, microphone: PeerMicrophone) throws -> DedicatedMicrophone {
        let source = RemoteMicrophoneSource(peerID: peerID, sourceID: microphone.id)
        guard source.valid, microphone.sampleRate == 48000, microphone.channels == 1 else {
            throw MicrophoneProtocol.failure(L("Invalid remote microphone configuration"))
        }
        let digest = SHA256.hash(data: Data("\(peerID)\0\(microphone.id)".utf8)).map { String(format: "%02x", $0) }.joined()
        return DedicatedMicrophone(bundle: "remote.\(digest)", name: String("\(name) · \(microphone.name)".prefix(36)),
            sampleRate: 48000, channels: 1, remoteSource: source)
    }

    static func mount(peerID: String, microphone: PeerMicrophone) throws -> DedicatedMicrophone {
        let peer = try peer(peerID)
        guard VirtualMicrophone.pluginID != nil else { throw MicrophoneProtocol.failure(L("Install the Shenglin microphone driver first")) }
        let device = try remoteDevice(peerID: peerID, name: peer.name, microphone: microphone)
        return try update { settings in
            if let source = device.remoteSource { settings.removedRemoteInputs?.remove(source) }
            if let existing = settings.devices.first(where: { $0.remoteSource == device.remoteSource }) { return existing }
            settings.devices.append(device)
            return device
        }
    }

    func needsMicrophoneDiscovery(peerID: String, multipleInputs: Bool) -> Bool {
        guard devices.count < Self.maxDevices else { return false }
        // Phones and tablets expose a single built-in input. Once accounted for,
        // it needs no periodic network requests, including during recording.
        return multipleInputs || (!devices.contains { $0.remoteSource?.peerID == peerID } &&
            removedRemoteInputs?.contains { $0.peerID == peerID } != true)
    }

    static func mountDiscovered(peerID: String, microphones: [PeerMicrophone]) throws {
        // Recheck the pairing after the network round trip. Merge with the latest
        // edits under the same lock used by manual mount and removal.
        let peer = try peer(peerID)
        try update { settings in
            for microphone in microphones {
                let source = RemoteMicrophoneSource(peerID: peerID, sourceID: microphone.id)
                guard settings.removedRemoteInputs?.contains(source) != true,
                      !settings.devices.contains(where: { $0.remoteSource == source }) else { continue }
                guard settings.devices.count < Self.maxDevices else { break }
                let device = try remoteDevice(peerID: peerID, name: peer.name, microphone: microphone)
                settings.devices.append(device)
            }
        }
    }

    enum Removal { case any, remoteOnly }
    enum Edit {
        case addDefault(name: String)
        case select(name: String, source: PhysicalInputSource)
        case gain(Float)
        case mute(Bool), toggleMute
        case remove(Removal)
    }

    enum Effect: Equatable { case configured, removed, muted(Bool) }

    @discardableResult static func apply(_ edit: Edit, to selector: String) throws -> Effect {
        try update { try $0.apply(edit, to: selector) }
    }

    private mutating func apply(_ edit: Edit, to selector: String) throws -> Effect {
        let index = devices.firstIndex { $0.selector == selector }
        let current = index.map { devices[$0] }
        func requireIdle(_ message: String) throws {
            if let current, let id = VirtualMicrophone.deviceID(uid: current.uid), !inputDevicesIdle([id]) {
                throw MicrophoneProtocol.failure(message)
            }
        }
        func local(_ name: String, _ source: PhysicalInputSource) -> DedicatedMicrophone {
            DedicatedMicrophone(bundle: String(selector.dropFirst(7)), name: name, sourceUID: source.id,
                                sampleRate: source.sampleRate, channels: source.channels)
        }
        switch edit {
        case .addDefault(let name):
            try Self.requireDriver(selector)
            guard current == nil else { return .configured }
            guard let source = PhysicalInputSource.available().first(where: \.isDefault) else {
                throw MicrophoneProtocol.failure(L("Connect and select a physical microphone first"))
            }
            devices.append(local(name, source))
        case .select(let name, let source):
            try Self.requireDriver(selector)
            guard current?.remoteSource == nil else { throw MicrophoneProtocol.failure(L("Invalid remote microphone configuration")) }
            try requireIdle(L("Stop using this dedicated microphone before changing sources"))
            if let index { devices[index] = local(name, source) } else { devices.append(local(name, source)) }
        case .gain(let gain):
            guard let index, current?.remoteSource != nil else { throw MicrophoneProtocol.failure(L("Remote microphone not found")) }
            devices[index].gain = gain == 1 ? nil : gain
        case .mute, .toggleMute:
            guard current != nil else { throw MicrophoneProtocol.failure(L("Add a dedicated microphone for this app first")) }
            let value: Bool
            if case .mute(let requested) = edit { value = requested } else { value = !muted.contains(selector) }
            setMuted(selector, value)
            return .muted(value)
        case .remove(let scope):
            switch scope {
            case .any:
                try Self.requireDriver(selector)
                try requireIdle(L("Stop using this dedicated microphone before removing it"))
            case .remoteOnly:
                guard current?.remoteSource != nil else { throw MicrophoneProtocol.failure(L("Remote microphone not found")) }
                try requireIdle(L("Stop using the remote microphone before unmounting it"))
            }
            if let source = current?.remoteSource {
                var removed = removedRemoteInputs ?? []
                removed.insert(source)
                removedRemoteInputs = removed
            }
            if let index { devices.remove(at: index) }
            muted.remove(selector)
            return .removed
        }
        return .configured
    }

    private static func requireDriver(_ selector: String) throws {
        guard selector.hasPrefix("bundle:"), VirtualMicrophone.pluginID != nil else {
            throw MicrophoneProtocol.failure(L("A newer driver and a valid app bundle ID are required"))
        }
    }
}

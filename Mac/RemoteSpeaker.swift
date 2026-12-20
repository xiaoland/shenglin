import CoreAudio
import Foundation
import Network
#if canImport(ShenglinCore)
import ShenglinCore
#endif

/// Only touch this session's virtual device while it is the selected output.
private struct SpeakerControls {
    let uid: String

    private var route: OutputRoute? {
        guard let route = try? OutputRoute.current(), route.uid == uid, route.isRemoteSpeaker else { return nil }
        return route
    }

    func read() -> SpeakerVolumeSync.Controls? {
        guard let route, let scalar = route.volume, let level = SpeakerLevel(scalar) else { return nil }
        var mute = outputAddress(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(route.id, &mute, 0, nil, &size, &value) == noErr else { return nil }
        return .init(level: level, muted: value != 0)
    }

    func write(_ controls: SpeakerVolumeSync.Controls) -> SpeakerVolumeSync.Controls? {
        guard let route else { return nil }
        var volume = outputAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput)
        var mute = outputAddress(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        var scalar = controls.level.scalar
        var muted: UInt32 = controls.muted ? 1 : 0
        guard AudioObjectSetPropertyData(route.id, &volume, 0, nil, UInt32(MemoryLayout.size(ofValue: scalar)), &scalar) == noErr,
              AudioObjectSetPropertyData(route.id, &mute, 0, nil, UInt32(MemoryLayout.size(ofValue: muted)), &muted) == noErr else { return nil }
        return read()
    }
}

/// The background agent owns discovery, HAL devices and playback on its main queue.
final class RemoteSpeaker {
    private static let list = AudioObjectPropertySelector(0x4e415353) // NASS

    private static let volumeList = AudioObjectPropertySelector(0x4e415356) // NASV

    static var supportsVolume: Bool {
        guard let driver else { return false }
        var address = outputAddress(volumeList)
        return AudioObjectHasProperty(driver, &address)
    }

    private static var driver: AudioObjectID? {
        guard let plugin = VirtualMicrophone.pluginID else { return nil }
        var address = outputAddress(list)
        return AudioObjectHasProperty(plugin, &address) ? plugin : nil
    }

    private var browser: NWBrowser?
    private var paired = [String: PairedPeer]()
    private var advertised = [String: NWEndpoint]()
    private var directOnline = Set<String>()
    private let invitations = SpeakerInvitationServer()
    private var probes = [String: PeerAudioConnection]()
    private var nextProbe = [String: TimeInterval]()
    private struct SpeakerSpec: Encodable, Equatable {
        let name: String
        let volume: Bool
    }
    private var capabilities = [String: PeerAudioConnection.Capabilities]()
    private var published = [String: SpeakerSpec]()
    private var plugin: AudioObjectID?
    private var localOutputUID: String?
    private var localSystemOutputID: AudioObjectID?
    private var selectedUID: String?
    private var wire: PeerAudioConnection?
    private var capture: AnyObject?
    private var pairingObserver: NSObjectProtocol?
    private var failedSelection: String?
    private var lastFailure: (id: String, message: String)?
    private(set) var status = L("Waiting for an authorized receiver")

    init() {
        guard #available(macOS 14.2, *) else { return }
        pairingObserver = DistributedNotificationCenter.default().addObserver(
            forName: MacCredentials.peersChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.refreshPeers() }
        refreshPeers()
    }

    private func refreshPeers() {
        let previous = paired
        paired = Dictionary(((try? MacCredentials.peers()) ?? []).compactMap { peer -> (String, PairedPeer)? in
            switch peer.platform {
            case .android, .ipad, .windows:
                return (PeerAudioKind.speaker.instanceName(for: peer, role: peer.localRole.remote), peer)
            default: return nil
            }
        }, uniquingKeysWith: { first, _ in first })
        let receivers = Set(paired.compactMap { id, peer in
            peer.platform == .ipad && peer.effectiveAudioAddress != nil ? id : nil
        })
        for id in receivers where paired[id]?.effectiveAudioAddress != previous[id]?.effectiveAudioAddress {
            invitations.remove(id)
        }
        invitations.update(peers: receivers)
        capabilities = capabilities.filter { paired[$0.key] != nil }
        for wire in probes.values { wire.cancel() }
        probes.removeAll()
        nextProbe.removeAll()
        for id in directOnline where paired[id]?.effectiveAudioAddress != previous[id]?.effectiveAudioAddress {
            directOnline.remove(id)
            if selectedUID == OutputRoute.remoteSpeakerPrefix + id {
                let uid = selectedUID
                stop()
                if let route = try? OutputRoute.current(), route.uid == uid { restoreOutput(route) }
            }
        }
        if paired.isEmpty {
            browser?.cancel()
            browser = nil
            advertised.removeAll()
        } else if browser == nil {
            let parameters = NWParameters.tcp
            parameters.prohibitedInterfaceTypes = [.cellular, .other, .loopback]
            let browser = NWBrowser(for: .bonjour(type: PeerAudioKind.speaker.service, domain: nil), using: parameters)
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                guard let self, self.browser === browser else { return }
                self.advertised = Dictionary(results.compactMap { result in
                    guard case .service(let name, _, _, _) = result.endpoint,
                          let endpoint = PeerAudioConnection.lanEndpoint(for: result) else { return nil }
                    return (name, endpoint)
                }, uniquingKeysWith: { first, _ in first })
                self.poll()
            }
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                guard let self, self.browser === browser else { return }
                switch state {
                case .waiting, .failed:
                    self.advertised.removeAll()
                    self.poll()
                default: break
                }
            }
            self.browser = browser
            browser.start(queue: .main)
        }
        poll()
    }

    private func probeSpeakers() {
        let now = ProcessInfo.processInfo.systemUptime
        for (id, peer) in paired where probes[id] == nil &&
            selectedUID != OutputRoute.remoteSpeakerPrefix + id && now >= nextProbe[id, default: 0] {
            if invitations.isWaiting(id) && !directOnline.contains(id) { continue }
            // Probe a newly advertised iPad on LAN first, then resume direct standby probes.
            let endpoint = peer.platform == .ipad && (peer.effectiveAudioAddress == nil || nextProbe[id] == nil && capabilities[id] == nil)
                ? advertised[id] : nil
            guard endpoint != nil || peer.effectiveAudioAddress != nil else { continue }
            let probe = PeerAudioConnection(kind: .speaker)
            let tickets = invitations.invitations(for: id)
            probes[id] = probe
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = try? probe.probe(peer: peer, invitations: tickets, discoveredEndpoint: endpoint)
                DispatchQueue.main.async {
                    guard let self, self.probes[id] === probe else { return }
                    self.probes[id] = nil
                    let starting = (endpoint != nil && peer.effectiveAudioAddress != nil) ||
                        (tickets.isEmpty && !self.invitations.invitations(for: id).isEmpty)
                    self.nextProbe[id] = ProcessInfo.processInfo.systemUptime + (starting ? 0 : 10)
                    guard self.selectedUID != OutputRoute.remoteSpeakerPrefix + id else { return }
                    if let result { self.capabilities[id] = result }
                    if endpoint == nil {
                        if result != nil { self.directOnline.insert(id) }
                        else { self.directOnline.remove(id) }
                    }
                    self.poll()
                }
            }
        }
    }

    func poll() {
        guard #available(macOS 14.2, *) else {
            status = L("Remote Speaker requires macOS 14.2 or later")
            return
        }
        let driver = Self.driver
        if driver != nil { probeSpeakers() }
        let onlineIDs = paired.keys.filter { id in
            if directOnline.contains(id) || invitations.isWaiting(id) { return true }
            // Avoid replacing a newly selected LAN device when its first probe completes.
            if paired[id]?.platform == .ipad && capabilities[id] == nil && nextProbe[id] == nil { return false }
            return advertised[id] != nil
        }.sorted().prefix(32)
        let online = Dictionary(uniqueKeysWithValues: onlineIDs.compactMap { id in paired[id].map { (id, $0) } })
        let volumeDriver = driver != nil && Self.supportsVolume
        var specs = [String: SpeakerSpec]()
        for (id, peer) in online {
            let clean = peer.name.replacingOccurrences(of: "\0", with: "")
            let label = PeerName.display(clean, fallback: peer.platform.displayName)
            specs[id] = SpeakerSpec(name: String(decoding: label.utf8.prefix(156), as: UTF8.self),
                                    volume: volumeDriver && peer.platform == .ipad && capabilities[id]?.volume == true)
        }
        let route = try? OutputRoute.current()
        let system = AudioObjectID(kAudioObjectSystemObject)
        let systemOutput = audioProperty(system, kAudioHardwarePropertyDefaultSystemOutputDevice)
        let isRemote = route?.isRemoteSpeaker == true
        if !isRemote, let route { localOutputUID = route.uid }
        if let systemOutput, systemOutput != route?.id || !isRemote { localSystemOutputID = systemOutput }

        let peerID = route.map { String($0.uid.dropFirst(OutputRoute.remoteSpeakerPrefix.count)) } ?? ""
        if let route, isRemote, driver == nil || online[peerID] == nil {
            stop()
            restoreOutput(route)
            lastFailure = (peerID, L("Receiver offline or access revoked"))
        }
        if let driver, plugin != driver || specs != published ||
            specs.keys.contains(where: { VirtualMicrophone.deviceID(uid: OutputRoute.remoteSpeakerPrefix + $0) == nil }) {
            do {
                let encoder = PropertyListEncoder()
                let data = try volumeDriver ? encoder.encode(specs) : encoder.encode(specs.mapValues(\.name))
                var value = data as CFData
                var address = outputAddress(volumeDriver ? Self.volumeList : Self.list)
                let result = withUnsafePointer(to: &value) {
                    AudioObjectSetPropertyData(driver, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), $0)
                }
                try outputCheck(result, L("Update system sound outputs"))
                if let failure = lastFailure, published[failure.id] == nil, specs[failure.id] != nil {
                    lastFailure = nil
                }
                published = specs
                plugin = driver
            } catch {
                status = error.localizedDescription
                return
            }
        }
        guard driver != nil else {
            stop()
            plugin = nil
            published.removeAll()
            status = L("Update the Shenglin driver")
            return
        }
        guard let route, isRemote, let peer = online[peerID] else {
            stop()
            failedSelection = nil
            status = lastFailure?.message ?? (specs.isEmpty ? L("Waiting for an authorized receiver") : L("Select a device in Sound Output"))
            return
        }
        guard selectedUID != route.uid, failedSelection != route.uid else { return }
        stop()
        failedSelection = nil
        lastFailure = nil
        let useDirect = directOnline.contains(peerID) || invitations.isWaiting(peerID)
        start(peer: peer, endpoint: useDirect ? nil : advertised[peerID], uid: route.uid)
    }

    private func restoreOutput(_ route: OutputRoute) {
        // A failure from the previous session must not undo a user's more recent selection.
        let system = AudioObjectID(kAudioObjectSystemObject)
        let current = audioProperty(system, kAudioHardwarePropertyDefaultOutputDevice)
        if current == route.id, let localOutputUID,
           var local = VirtualMicrophone.deviceID(uid: localOutputUID) {
            var address = outputAddress(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &local)
        }
        let systemOutput = audioProperty(system, kAudioHardwarePropertyDefaultSystemOutputDevice)
        if systemOutput == route.id, var local = localSystemOutputID {
            var address = outputAddress(kAudioHardwarePropertyDefaultSystemOutputDevice)
            AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &local)
        }
    }

    @available(macOS 14.2, *)
    private func start(peer: PairedPeer, endpoint: NWEndpoint?, uid: String) {
        let wire = PeerAudioConnection(kind: .speaker)
        self.wire = wire
        selectedUID = uid
        status = L("Connecting to %@…", peer.name)
        let id = String(uid.dropFirst(OutputRoute.remoteSpeakerPrefix.count))
        let controls = published[id]?.volume == true ? SpeakerControls(uid: uid) : nil
        // Prefer an already-awake receiver. When a recent probe is stale,
        // deliver exactly one invitation if the handshake doesn't finish.
        let wake = DispatchWorkItem { [weak self] in
            guard let self, self.wire === wire else { return }
            self.invitations.invite(id)
        }
        let wakingReceiver = invitations.isWaiting(id)
        if wakingReceiver {
            if directOnline.contains(id) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: wake)
            } else {
                directOnline.insert(id)
                wake.perform()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                // Give iPadOS time to deliver the background invitation before
                // the first challenge. Keep subsequent authentication deadlines short.
                try wire.connect(peer: peer, discoveredEndpoint: endpoint, waitingForWake: wakingReceiver)
                let encoder = peer.platform == .ipad ? SpeakerOpusEncoder() : nil
                let request: [String: String] = try DispatchQueue.main.sync {
                    wake.cancel()
                    guard let self, self.wire === wire else { throw audioFailure(L("System audio output changed")) }
                    var fields = SpeakerInvitation.fields(self.invitations.invitations(for: id))
                    fields["operation"] = "play"
                    if controls != nil { fields["volume"] = "1" }
                    if encoder != nil { fields["codec"] = "opus" }
                    return fields
                }
                try wire.request(request)
                struct Ready: Decodable {
                    let ready: Bool
                    let volume: Int?
                    let codec: String?
                }
                let response = try JSONDecoder().decode(Ready.self, from: wire.response())
                guard response.ready else { throw audioFailure(L("The other device did not confirm playback")) }
                var volume: SpeakerVolumeSync?
                if let controls, let value = response.volume, let initial = SpeakerLevel(value: value) {
                    volume = SpeakerVolumeSync(initial: initial, read: controls.read, write: controls.write)
                }
                let packets = try DispatchQueue.main.sync {
                    guard let self, self.wire === wire, (try? OutputRoute.current().uid) == uid else {
                        throw audioFailure(L("System audio output changed"))
                    }
                    let tap = try SpeakerCapture(uid: uid)
                    try tap.start()
                    self.capture = tap
                    return tap.packets
                }
                let negotiated = response.codec == "opus" ? encoder : nil
                try SpeakerProtocol.play(over: wire, packets: packets, volume: volume, encoder: negotiated,
                                         timing: negotiated != nil && endpoint == nil ? .directOpus : .standard) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.wire === wire else { return }
                        self.status = L("Playing on %@", peer.name)
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.wire === wire else { return }
                    self.stop()
                    let id = String(uid.dropFirst(OutputRoute.remoteSpeakerPrefix.count))
                    if endpoint == nil {
                        self.directOnline.remove(id)
                        self.nextProbe[id] = nil
                    }
                    self.failedSelection = uid
                    if let route = try? OutputRoute.current(), route.uid == uid { self.restoreOutput(route) }
                    let message = L("Remote playback ended. %@", error.localizedDescription)
                    self.lastFailure = (id, message)
                    self.status = message
                    NSLog("Shenglin remote speaker: %@", message)
                }
            }
        }
    }

    private func stop() {
        if let selectedUID {
            nextProbe[String(selectedUID.dropFirst(OutputRoute.remoteSpeakerPrefix.count))] = nil
        }
        wire?.cancel()
        wire = nil
        selectedUID = nil
        if #available(macOS 14.2, *), let capture = capture as? SpeakerCapture { capture.stop() }
        capture = nil
    }
}

@available(macOS 14.2, *)
final class SpeakerCapture {
    let packets = AudioPacketBuffer(packetBytes: SpeakerProtocol.packetBytes, subject: L("System audio"), overflow: .dropOldest)
    private var tap: AudioObjectID = 0
    private var aggregate: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var running = false

    init(uid: String) throws {
        let description = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
        description.name = L("Shenglin Remote Speaker")
        description.isPrivate = true

        var id = AudioObjectID(0)
        try outputCheck(AudioHardwareCreateProcessTap(description, &id), L("Create system audio tap (check system audio recording access)"))
        do {
            var stream = AudioStreamBasicDescription()
            var address = outputAddress(kAudioTapPropertyFormat)
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try outputCheck(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &stream), L("Read system audio format"))
            guard stream.mSampleRate == Double(SpeakerProtocol.sampleRate),
                  stream.mFormatID == kAudioFormatLinearPCM,
                  stream.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  stream.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
                  stream.mChannelsPerFrame == 2, stream.mBitsPerChannel == 32, stream.mBytesPerFrame == 8 else {
                throw audioFailure(L("Invalid system output format for Remote Speaker"))
            }
            tap = id
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: L("Shenglin Remote Speaker (temporary)"),
                kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                   kAudioSubTapDriftCompensationKey: true]]]
            try outputCheck(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), L("Create system audio capture device"))
            let samples = packets
            try outputCheck(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil) { _, input, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard buffers.count == 1, buffers[0].mNumberChannels == 2,
                      let data = buffers[0].mData else { return }
                let size = Int(buffers[0].mDataByteSize)
                if size > 0 && size % 8 == 0 { samples.append(Data(bytes: data, count: size)) }
            }, L("Create system audio capture callback"))
        } catch {
            if let io { AudioDeviceDestroyIOProcID(aggregate, io) }
            if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
            AudioHardwareDestroyProcessTap(id)
            io = nil
            aggregate = 0
            tap = 0
            throw error
        }
    }

    func start() throws {
        try outputCheck(AudioDeviceStart(aggregate, io), L("Start system audio capture"))
        running = true
    }

    func stop() {
        if running { AudioDeviceStop(aggregate, io) }
        if let io { AudioDeviceDestroyIOProcID(aggregate, io) }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        io = nil
        aggregate = 0
        tap = 0
        running = false
        packets.close()
    }

    deinit { stop() }
}

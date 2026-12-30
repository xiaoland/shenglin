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
        guard let value = audioProperty(route.id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput) else { return nil }
        return .init(level: level, muted: value != 0)
    }

    func write(_ controls: SpeakerVolumeSync.Controls) -> SpeakerVolumeSync.Controls? {
        guard let route else { return nil }
        var volume = audioAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput)
        var mute = audioAddress(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        var scalar = controls.level.scalar
        var muted: UInt32 = controls.muted ? 1 : 0
        guard AudioObjectSetPropertyData(route.id, &volume, 0, nil, UInt32(MemoryLayout.size(ofValue: scalar)), &scalar) == noErr,
              AudioObjectSetPropertyData(route.id, &mute, 0, nil, UInt32(MemoryLayout.size(ofValue: muted)), &muted) == noErr else { return nil }
        return read()
    }
}

/// The background agent owns discovery, HAL devices and playback on its main queue.
@MainActor final class RemoteSpeaker {
    private static let list = AudioObjectPropertySelector(0x4e415353) // NASS

    private static let volumeList = AudioObjectPropertySelector(0x4e415356) // NASV

    static var supportsVolume: Bool {
        guard let driver else { return false }
        var address = audioAddress(volumeList)
        return AudioObjectHasProperty(driver, &address)
    }

    private static var driver: AudioObjectID? {
        guard let plugin = VirtualMicrophone.pluginID else { return nil }
        var address = audioAddress(list)
        return AudioObjectHasProperty(plugin, &address) ? plugin : nil
    }

    private var browser: PeerBrowser.Watch?
    private var paired = [String: PairedPeer]()
    private var advertised = [String: NWEndpoint]()
    private var directOnline = Set<String>()
    private var lanOnline = Set<String>()
    private var probeDirectNext = Set<String>()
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
    private struct Playback {
        enum Phase { case connecting, requesting, playing(stop: () -> Void) }
        let id: String
        let direct: Bool
        let wire = PeerAudioConnection(kind: .speaker)
        var phase = Phase.connecting
    }
    private var playback: Playback?
    private var pairingObserver: NSObjectProtocol?
    private var failedSelection: String?
    private var lastFailure: (id: String, message: String)?
    private(set) var status = L("Waiting for an authorized receiver")

    init() {
        guard #available(macOS 14.2, *) else { return }
        pairingObserver = DistributedNotificationCenter.default().addObserver(
            forName: PairingStore.peersChanged, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.refreshPeers() }
        }
        refreshPeers()
    }

    private func refreshPeers() {
        let previous = paired
        paired = Dictionary(((try? PairingStore.peers()) ?? []).map { peer in
            (PeerAudioKind.speaker.instanceName(for: peer, role: peer.localRole.remote), peer)
        }, uniquingKeysWith: { first, _ in first })
        let receivers = Set(paired.compactMap { id, peer in
            peer.platform == .ipad && peer.effectiveAudioAddress != nil ? id : nil
        })
        for id in receivers where paired[id]?.effectiveAudioAddress != previous[id]?.effectiveAudioAddress {
            invitations.remove(id)
        }
        invitations.update(peers: receivers)
        lanOnline.formIntersection(paired.keys)
        probeDirectNext.removeAll()
        capabilities = capabilities.filter { paired[$0.key] != nil }
        for wire in probes.values { wire.cancel() }
        probes.removeAll()
        nextProbe.removeAll()
        for id in directOnline where paired[id]?.effectiveAudioAddress != previous[id]?.effectiveAudioAddress {
            directOnline.remove(id)
            if playback?.id == id && playback?.direct == true {
                let uid = OutputRoute.remoteSpeakerPrefix + id
                stop()
                if let route = try? OutputRoute.current(), route.uid == uid { restoreOutput(route) }
            }
        }
        if paired.isEmpty {
            browser = nil
            advertised.removeAll()
        } else if browser == nil {
            browser = PeerBrowser(PeerAudioKind.speaker.service).watch { [weak self] services in
                self?.updateAdvertisements(services)
            }
        }
        poll()
    }

    private func updateAdvertisements(_ services: [String: NWEndpoint]) {
        // A new advertisement must earn its own authenticated LAN result.
        for id in paired.keys where advertised[id] != services[id] {
            lanOnline.remove(id)
            probeDirectNext.remove(id)
            probes.removeValue(forKey: id)?.cancel()
            nextProbe[id] = nil
        }
        advertised = services
        poll()
    }

    private func probeSpeakers() {
        let now = ProcessInfo.processInfo.systemUptime
        for (id, peer) in paired where probes[id] == nil &&
            playback?.id != id && now >= nextProbe[id, default: 0] {
            if invitations.isWaiting(id) && !directOnline.contains(id) { continue }
            // Check both paths when available. A failed manual address must not hide a working LAN receiver.
            let endpoint = probeDirectNext.remove(id) == nil ? advertised[id] : nil
            guard endpoint != nil || peer.effectiveAudioAddress != nil else { continue }
            let probe = PeerAudioConnection(kind: .speaker)
            let tickets = invitations.invitations(for: id)
            probes[id] = probe
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = try? probe.probe(peer: peer, invitations: tickets, discoveredEndpoint: endpoint)
                DispatchQueue.main.async {
                    guard let self, self.probes[id] === probe else { return }
                    self.probes[id] = nil
                    if endpoint != nil && peer.effectiveAudioAddress != nil { self.probeDirectNext.insert(id) }
                    let starting = self.probeDirectNext.contains(id) ||
                        (tickets.isEmpty && !self.invitations.invitations(for: id).isEmpty)
                    self.nextProbe[id] = ProcessInfo.processInfo.systemUptime + (starting ? 0 : 10)
                    guard self.playback?.id != id else { return }
                    if let result { self.capabilities[id] = result }
                    if endpoint != nil {
                        if result != nil { self.lanOnline.insert(id) }
                        else { self.lanOnline.remove(id) }
                    } else {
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
            // Discovery can expire while the authenticated stream is still healthy.
            if playback?.id == id || directOnline.contains(id) || invitations.isWaiting(id) { return true }
            // Avoid replacing a newly selected LAN device when its first probe completes.
            return lanOnline.contains(id)
        }.sorted().prefix(32)
        let online = Dictionary(uniqueKeysWithValues: onlineIDs.compactMap { id in paired[id].map { (id, $0) } })
        let volumeDriver = driver != nil && Self.supportsVolume
        var specs = [String: SpeakerSpec]()
        for (id, peer) in online {
            let clean = peer.name.replacingOccurrences(of: "\0", with: "")
            let label = PeerName.display(clean, fallback: peer.platform.displayName)
            specs[id] = SpeakerSpec(name: String(decoding: label.utf8.prefix(156), as: UTF8.self),
                                    volume: volumeDriver && capabilities[id]?.volume == true)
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
                let selector = volumeDriver ? Self.volumeList : Self.list
                try audioCheck(setAudioData(driver, selector, data: data as CFData), L("Update system sound outputs"))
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
        guard playback?.id != peerID, failedSelection != route.uid else { return }
        stop()
        failedSelection = nil
        lastFailure = nil
        // Respect an explicit mapping. An automatically learned VPN address
        // should not displace Bonjour when the devices are back on the LAN.
        let manual = !lanOnline.contains(peerID) || peer.audioAddress != nil && (directOnline.contains(peerID) || invitations.isWaiting(peerID))
        start(peer: peer, endpoint: manual ? nil : advertised[peerID], id: peerID)
    }

    private func restoreOutput(_ route: OutputRoute) {
        // A failure from the previous session must not undo a user's more recent selection.
        let system = AudioObjectID(kAudioObjectSystemObject)
        let current = audioProperty(system, kAudioHardwarePropertyDefaultOutputDevice)
        if current == route.id, let localOutputUID,
           var local = VirtualMicrophone.deviceID(uid: localOutputUID) {
            var address = audioAddress(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &local)
        }
        let systemOutput = audioProperty(system, kAudioHardwarePropertyDefaultSystemOutputDevice)
        if systemOutput == route.id, var local = localSystemOutputID {
            var address = audioAddress(kAudioHardwarePropertyDefaultSystemOutputDevice)
            AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &local)
        }
    }

    @available(macOS 14.2, *)
    private func start(peer: PairedPeer, endpoint: NWEndpoint?, id: String) {
        let session = Playback(id: id, direct: endpoint == nil)
        playback = session
        let wire = session.wire
        let uid = OutputRoute.remoteSpeakerPrefix + id
        status = L("Connecting to %@…", peer.name)
        let controls = published[id]?.volume == true ? SpeakerControls(uid: uid) : nil
        // Prefer an already-awake receiver. When a recent probe is stale,
        // deliver exactly one invitation if the handshake doesn't finish.
        let wakingReceiver = endpoint == nil && invitations.isWaiting(id)
        if wakingReceiver {
            if directOnline.insert(id).inserted {
                invitations.invite(id)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.playback?.wire === wire, case .connecting? = self.playback?.phase else { return }
                    self.invitations.invite(id)
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                // Only the first challenge needs time for the background invitation.
                try wire.connect(peer: peer, discoveredEndpoint: endpoint, waitingForWake: wakingReceiver)
                let encoder = SpeakerOpusEncoder()
                let tickets = try DispatchQueue.main.sync {
                    guard let self, self.playback?.wire === wire else { throw audioFailure(L("System audio output changed")) }
                    self.playback?.phase = .requesting
                    return self.invitations.invitations(for: id)
                }
                try wire.request(.play, invitations: tickets, volume: controls != nil, opus: encoder != nil)
                let response = try wire.response(SpeakerProtocol.Ready.self)
                guard response.ready else { throw audioFailure(L("The other device did not confirm playback")) }
                var volume: SpeakerVolumeSync?
                if let controls, let value = response.volume, let initial = SpeakerLevel(value: value) {
                    volume = SpeakerVolumeSync(initial: initial, read: controls.read, write: controls.write)
                }
                let packets = try DispatchQueue.main.sync {
                    guard let self, self.playback?.wire === wire, (try? OutputRoute.current().uid) == uid else {
                        throw audioFailure(L("System audio output changed"))
                    }
                    let tap = try SpeakerCapture(uid: uid)
                    try tap.start()
                    self.playback?.phase = .playing(stop: tap.stop)
                    return tap.packets
                }
                let negotiated = response.codec == "opus" ? encoder : nil
                try SpeakerProtocol.play(over: wire, packets: packets, volume: volume, encoder: negotiated,
                                         timing: negotiated != nil && endpoint == nil ? .directOpus : .standard) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.playback?.wire === wire else { return }
                        self.status = L("Audio output: %@", peer.name)
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.playback?.wire === wire else { return }
                    // Bonjour may be stale after a network change or suspension.
                    // Only retry before sending play, never replay a request.
                    if endpoint != nil, case .connecting? = self.playback?.phase,
                       let current = self.paired[id], current.effectiveAudioAddress != nil,
                       (try? OutputRoute.current().uid) == uid {
                        self.stop()
                        self.start(peer: current, endpoint: nil, id: id)
                        return
                    }
                    self.stop()
                    if endpoint == nil { self.directOnline.remove(id) }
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
        guard let playback else { return }
        self.playback = nil
        nextProbe[playback.id] = nil
        playback.wire.cancel()
        if case .playing(let stop) = playback.phase { stop() }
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
        try audioCheck(AudioHardwareCreateProcessTap(description, &id), L("Create system audio tap (check system audio recording access)"))
        do {
            var stream = AudioStreamBasicDescription()
            var address = audioAddress(kAudioTapPropertyFormat)
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try audioCheck(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &stream), L("Read system audio format"))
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
            try audioCheck(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), L("Create system audio capture device"))
            let samples = packets
            try audioCheck(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil) { _, input, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard buffers.count == 1, buffers[0].mNumberChannels == 2,
                      let data = buffers[0].mData else { return }
                let size = Int(buffers[0].mDataByteSize)
                if size > 0 && size % 8 == 0 { samples.append(contentsOf: UnsafeRawBufferPointer(start: data, count: size)) }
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
        try audioCheck(AudioDeviceStart(aggregate, io), L("Start system audio capture"))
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

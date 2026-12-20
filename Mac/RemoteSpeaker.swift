import CoreAudio
import Foundation
import Network
#if canImport(ShenglinCore)
import ShenglinCore
#endif

/// The background agent owns discovery, HAL devices and playback on its main queue.
final class RemoteSpeaker {
    private static let list = AudioObjectPropertySelector(0x4e415353) // NASS

    static var driver: AudioObjectID? {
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
    private var published = [String: String]()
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

    private func probeDirectSpeakers() {
        let now = ProcessInfo.processInfo.systemUptime
        for (id, peer) in paired where peer.effectiveAudioAddress != nil && probes[id] == nil &&
            selectedUID != OutputRoute.remoteSpeakerPrefix + id && now >= nextProbe[id, default: 0] {
            if invitations.isWaiting(id) && !directOnline.contains(id) { continue }
            let probe = PeerAudioConnection(kind: .speaker)
            let tickets = invitations.invitations(for: id)
            probes[id] = probe
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let available = (try? probe.probe(peer: peer, invitations: tickets)) != nil
                DispatchQueue.main.async {
                    guard let self, self.probes[id] === probe else { return }
                    self.probes[id] = nil
                    let starting = tickets.isEmpty && !self.invitations.invitations(for: id).isEmpty
                    self.nextProbe[id] = ProcessInfo.processInfo.systemUptime + (starting ? 0 : 10)
                    guard self.selectedUID != OutputRoute.remoteSpeakerPrefix + id else { return }
                    if available { self.directOnline.insert(id) }
                    else { self.directOnline.remove(id) }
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
        if driver != nil { probeDirectSpeakers() }
        let onlineIDs = paired.keys.filter { advertised[$0] != nil || directOnline.contains($0) || invitations.isWaiting($0) }.sorted().prefix(32)
        let online = Dictionary(uniqueKeysWithValues: onlineIDs.compactMap { id in paired[id].map { (id, $0) } })
        let names = online.mapValues { peer in
            let clean = peer.name.replacingOccurrences(of: "\0", with: "")
            let label = PeerName.display(clean, fallback: peer.platform.displayName)
            return String(decoding: label.utf8.prefix(156), as: UTF8.self)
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
        if let driver, plugin != driver || names != published ||
            names.keys.contains(where: { VirtualMicrophone.deviceID(uid: OutputRoute.remoteSpeakerPrefix + $0) == nil }) {
            do {
                let data = try PropertyListEncoder().encode(names) as CFData
                var value = data
                var address = outputAddress(Self.list)
                try outputCheck(AudioObjectSetPropertyData(driver, &address, 0, nil,
                    UInt32(MemoryLayout<CFData>.size), &value), L("Update system sound outputs"))
                if let failure = lastFailure, published[failure.id] == nil, names[failure.id] != nil {
                    lastFailure = nil
                }
                published = names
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
            status = lastFailure?.message ?? (names.isEmpty ? L("Waiting for an authorized receiver") : L("Select a device in Sound Output"))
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
        // Prefer an already-awake receiver. When a recent probe is stale,
        // deliver exactly one invitation if the handshake doesn't finish.
        let wake = DispatchWorkItem { [weak self] in
            guard let self, self.wire === wire else { return }
            self.invitations.invite(id)
        }
        if invitations.isWaiting(id) {
            if directOnline.contains(id) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: wake)
            } else {
                directOnline.insert(id)
                wake.perform()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try wire.connect(peer: peer, discoveredEndpoint: endpoint)
                let request: [String: String] = try DispatchQueue.main.sync {
                    wake.cancel()
                    guard let self, self.wire === wire else { throw audioFailure(L("System audio output changed")) }
                    var fields = SpeakerInvitation.fields(self.invitations.invitations(for: id))
                    fields["operation"] = "play"
                    return fields
                }
                try wire.request(request)
                let response = try JSONSerialization.jsonObject(with: wire.response()) as? [String: Bool]
                guard response?["ready"] == true else { throw audioFailure(L("The other device did not confirm playback")) }
                let packets = try DispatchQueue.main.sync {
                    guard let self, self.wire === wire, (try? OutputRoute.current().uid) == uid else {
                        throw audioFailure(L("System audio output changed"))
                    }
                    let tap = try SpeakerCapture(uid: uid)
                    try tap.start()
                    self.capture = tap
                    return tap.packets
                }
                try SpeakerProtocol.play(over: wire, packets: packets) {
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
    let packets = AudioPacketBuffer(packetBytes: SpeakerProtocol.packetBytes, subject: L("System audio"))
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

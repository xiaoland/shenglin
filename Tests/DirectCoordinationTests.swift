import Foundation
import Network
import ShenglinRust
@testable import ShenglinCore
import XCTest

final class DirectCoordinationTests: XCTestCase {
    func testNearbyRulesAndGrace() {
        for bluetooth in [false, true] {
            for network in [false, true] {
                for mode in SpaceMode.allCases {
                    let expected: Bool
                    switch mode {
                    case .bluetoothOnly: expected = bluetooth
                    case .networkOnly: expected = network
                    case .nearbyAndWiFi: expected = bluetooth && network
                    case .nearbyOrWiFi: expected = bluetooth || network
                    }
                    var gate = SpaceGate()
                    XCTAssertEqual(mode.allows(ble: bluetooth, wifi: network), expected)
                    XCTAssertEqual(gate.allows(mode, ble: bluetooth, wifi: network, at: 100), expected)
                    XCTAssertEqual(gate.allows(mode, ble: false, wifi: false, at: 119), expected)
                    XCTAssertFalse(gate.allows(mode, ble: false, wifi: false, at: 120))
                }
            }
        }
        XCTAssertEqual(SpaceMode(rawValue: "nearbyOrWiFi"), .nearbyOrWiFi)
        XCTAssertEqual(SpaceMode(rawValue: "nearbyAndWiFi"), .nearbyAndWiFi)
    }

    @MainActor func testProvisionalPairingCannotRespondAndLossPublishesKnownRelease() throws {
        let key = Data(repeating: 2, count: 32)
        let peer = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        let device = DeviceSession(peer, activation: .waitingForAck(until: .distantFuture))
        var samples = 0
        func recording() -> LocalActivity { samples += 1; return .monitoring(recording: nil) }
        XCTAssertFalse(device.refreshSpace(.bluetoothOnly, ble: true, reset: false, at: 100))
        XCTAssertTrue(device.state(recording(), revision: 1).known)
        XCTAssertEqual(samples, 0)
        let peripheral = UUID()
        try device.change(.name("Studio"))
        try device.change(.peripheral(peripheral))
        XCTAssertEqual(device.peer.name, "Studio")
        XCTAssertEqual(device.peer.peripheralID, peripheral)
        XCTAssertThrowsError(try device.change(.remoteDucking(true)))
        XCTAssertNil(device.peer.remoteDucking)
        device.activate(device.peer)
        XCTAssertTrue(device.refreshSpace(.bluetoothOnly, ble: true, reset: false, at: 100))
        XCTAssertFalse(device.state(recording(), revision: 2).known)
        XCTAssertFalse(device.refreshSpace(.bluetoothOnly, ble: false, reset: false, at: 119))
        XCTAssertTrue(device.allowed)
        XCTAssertTrue(device.refreshSpace(.bluetoothOnly, ble: false, reset: false, at: 120))
        let release = device.state(recording(), revision: 3, targetMilli: 110)
        XCTAssertTrue(release.known)
        XCTAssertFalse(release.quiet)
        XCTAssertEqual(release.targetMilli, 110)
        XCTAssertEqual(samples, 1)
        XCTAssertTrue(device.refreshSpace(.bluetoothOnly, ble: true, reset: false, at: 121))
        XCTAssertTrue(device.refreshSpace(.networkOnly, ble: true, reset: true, at: 122))
        XCTAssertFalse(device.allowed)
    }

    @MainActor func testBlockedSequenceCannotReopenDemandAndDirectLeaseIsIndependent() throws {
        let key = Data(repeating: 3, count: 32)
        let peer = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        let device = DeviceSession(peer)
        let ledger = PeerDemandLedger()
        let update = PeerQuietUpdate(origin: "initiator", revision: 9, quiet: true, validUntil: 120, key: key)
        func receive(_ path: DeviceSession.Path, enabled: Bool = true) -> (DeviceSession.Refusal?, RustQuietChange) {
            device.receive(update, via: path, enabled: enabled, at: 100, ledger: ledger)
        }
        XCTAssertEqual(receive(.nearby).0, .outsideSpace)
        XCTAssertTrue(device.refreshSpace(.bluetoothOnly, ble: true, reset: false, at: 100))
        XCTAssertFalse(receive(.nearby).1.accepted)
        XCTAssertEqual(ledger.activeCount(at: 100), 0)
        XCTAssertEqual(receive(.direct).1.transition, .started)
        XCTAssertTrue(device.refreshSpace(nil, ble: true, reset: false, at: 100))
        XCTAssertEqual(receive(.nearby, enabled: false).0, .paused)
        XCTAssertEqual(ledger.activeCount(at: 100), 1)
        XCTAssertEqual(ledger.stopResponding(to: DirectCoordination.source(device.id), at: 101), .ended(manual: false))
        var revision: UInt64 = 0
        func next() -> UInt64 { revision += 1; return revision }
        XCTAssertNil(device.directRequest(recording: false, revision: next()))
        XCTAssertEqual(revision, 0)
        let unknown = try XCTUnwrap(device.directRequest(recording: nil, revision: next()))
        XCTAssertNil(unknown.targetMilli)
        XCTAssertFalse(unknown.known)
        XCTAssertTrue(try XCTUnwrap(device.directRequest(recording: true, revision: next())).quiet)
    }

    func testOldAudioGrantsNeverEnableRemoteDucking() throws {
        var peer = try PairedPeer(key: Data(repeating: 7, count: 32), name: "Mac", platform: .mac, localRole: .responder)
        peer.directAudioPort = 42470
        peer.microphoneShared = true
        peer.audioAddress = try DirectAudioAddress(host: "127.0.0.1")
        let stored = try JSONEncoder().encode(peer)
        var peers = [try JSONDecoder().decode(PairedPeer.self, from: stored)]
        try PairedPeer.assignDevicePorts(&peers)
        let restored = peers[0]
        XCTAssertEqual(restored.directControlPort, 42469)
        XCTAssertEqual(restored.microphoneShared, true)
        XCTAssertNil(restored.speakerShared)
        XCTAssertNil(restored.audioAddress?.controlPort)
        XCTAssertNil(restored.remoteDucking)
        for invalid: UInt16 in [0, 42470, 42471] {
            XCTAssertThrowsError(try DirectAudioAddress(host: "127.0.0.1", controlPort: invalid))
        }
    }

    func testUpgradeAssignsStablePortsOnlyToMacsWithoutChangingGrants() throws {
        func peer(_ n: UInt8, _ platform: PeerPlatform) throws -> PairedPeer {
            try PairedPeer(key: Data(repeating: n, count: 32), name: "Test", platform: platform, localRole: .responder)
        }
        var existing = try peer(1, .mac)
        existing.directControlPort = 42468
        existing.directAudioPort = 42472
        existing.remoteDucking = true
        var peers = try [peer(2, .mac), existing, peer(3, .android), peer(4, .mac)]
        try PairedPeer.assignDevicePorts(&peers)
        XCTAssertEqual(peers.map(\.directControlPort), [42469, 42468, nil, 42467])
        XCTAssertEqual(peers.map(\.directAudioPort), [42470, 42472, nil, 42474])
        XCTAssertEqual(peers.map(\.remoteDucking), [nil, true, nil, nil])
        XCTAssertTrue(peers.allSatisfy { $0.microphoneShared != true && $0.speakerShared != true })
        peers.removeFirst()
        try PairedPeer.assignDevicePorts(&peers)
        XCTAssertEqual(peers.map(\.directControlPort), [42468, nil, 42467])
        XCTAssertEqual(peers.map(\.directAudioPort), [42472, nil, 42474])
    }

    @MainActor func testDiscoveryRoutesAndMediaPortValidation() throws {
        let route = try XCTUnwrap(DeviceRoute(host: "192.0.2.8", port: 42468, audioPort: 42472))
        let legacy = try DirectAudioAddress(host: "studio.example.net")
        let candidates = DirectCoordination.candidates(manual: legacy, services: [], learned: route,
            hosts: ["", "bad/path", "192.0.2.9", "192.0.2.9", "studio.example.net"])
        XCTAssertEqual(candidates, [
            .hostPort(host: "studio.example.net", port: 42469),
            .hostPort(host: "192.0.2.8", port: 42468),
            .hostPort(host: "192.0.2.9", port: 42469)
        ])
        var peer = try PairedPeer(key: Data(repeating: 4, count: 32), name: "iPad", platform: .ipad, localRole: .initiator)
        peer.discoveredRoute = route
        XCTAssertEqual(peer.effectiveAudioAddress?.speakerPort, 42473)
        peer.audioAddress = legacy
        XCTAssertEqual(peer.effectiveAudioAddress, legacy)
        for port: UInt16? in [nil, 0, 1, 42471, 65535] {
            XCTAssertNil(DeviceRoute(host: "192.0.2.9", port: 42469, audioPort: port)?.audioAddress)
        }
    }

    // Ask the OS for an unused port instead of guessing in the ephemeral range.
    private func listen(_ accept: @escaping (NWConnection) -> Void = { $0.cancel() }) throws -> NWListener {
        let listener = try NWListener(using: .tcp)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = accept
        listener.start(queue: .global())
        XCTAssertEqual(ready.wait(timeout: .now() + 3), .success)
        return listener
    }

    private func availablePort() throws -> UInt16 {
        let listener = try listen()
        defer { listener.cancel() }
        return try XCTUnwrap(listener.port?.rawValue)
    }

    @MainActor private func eventually(file: StaticString = #filePath, line: UInt = #line,
                                      _ condition: () -> Bool) async throws {
        for _ in 0..<160 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Timed out waiting for a network transition", file: file, line: line)
    }

    @MainActor func testLateObserverSharesLiveSearchUntilLastRelease() async throws {
        let service = PeerBrowser("_sln-test._tcp", scope: .direct)
        let name = UUID().uuidString
        let publisher = try NWListener(using: .tcp)
        defer { publisher.cancel() }
        publisher.service = .init(name: name, type: service.type)
        publisher.newConnectionHandler = { $0.cancel() }
        publisher.start(queue: .main)
        var a = [NWEndpoint](), b = [NWEndpoint]()
        var unrelated = 0
        var other: PeerBrowser.Watch? = service.watch(UUID().uuidString) { _ in unrelated += 1 }
        var first: PeerBrowser.Watch? = service.watch(name) { a = $0 }
        XCTAssertTrue(other?.search === first?.search)
        let released = { [weak search = first?.search] in search == nil }
        try await eventually { !a.isEmpty }
        var second: PeerBrowser.Watch? = service.watch(name) { b = $0 }
        XCTAssertTrue(first?.search === second?.search)
        XCTAssertEqual(a, b)
        first = nil
        publisher.cancel()
        try await eventually { b.isEmpty }
        XCTAssertFalse(a.isEmpty)
        XCTAssertEqual(unrelated, 1, "Only the initial empty snapshot should reach an unrelated peer")
        other = nil
        second = nil
        XCTAssertTrue(released())
    }

    @MainActor func testBusyPortRecoveryBelongsToTheCurrentListener() async throws {
        let occupied = try listen()
        defer { occupied.cancel() }
        let port = try XCTUnwrap(occupied.port)
        var failures = 0, ready = 0
        func attempt() -> PeerListener {
            PeerListener(nil, on: port, accept: { $0.cancel() }, using: .tcp) { error in
                if error == nil { ready += 1 } else { failures += 1 }
            }.startOrRetry()
        }
        var old: PeerListener? = attempt()
        let discarded = { [weak old] in old == nil }
        try await eventually { failures > 0 }
        old = nil
        XCTAssertTrue(discarded())
        let current = attempt()
        defer { withExtendedLifetime(current) {} }
        try await eventually { failures > 1 }
        occupied.cancel()
        try await eventually { ready == 1 }
        XCTAssertEqual(failures, 2, "A cancelled retry must not contend for the port")
    }

    @MainActor func testSameHostFallbackRefreshesAudioGrant() async throws {
        // No Bonjour record here. Only the previously authenticated port answers.
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        let mac = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        let channel = PeerAudioConnection()
        let listener = try listen { connection in
            do {
                try channel.acceptControl(connection, peer: mac)
                _ = try channel.next()
                let frame = CoordinationFrame(acceptsRequests: false, request: nil, audioPort: 42472)
                try channel.send(Data(encodeCoordination(value: frame).utf8))
            } catch { XCTFail(error.localizedDescription) }
        }
        defer { listener.cancel(); channel.cancel() }
        let host = "127.0.0.1", port = try XCTUnwrap(listener.port?.rawValue)
        var pad = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        pad.audioAddress = try DirectAudioAddress(host: host, controlPort: availablePort())
        pad.discoveredRoute = DeviceRoute(host: host, port: port, audioPort: nil)
        var learned: DeviceRoute?
        let sender = DirectCoordination(peer: { pad }, routeChanged: { learned = $0 },
            enabled: { true }, request: { nil }, incoming: { XCTAssertNil($0) })
        sender.start()
        defer { sender.stop() }
        try await eventually { sender.status.connected }
        XCTAssertFalse(sender.isConnected(to: try XCTUnwrap(pad.audioAddress)))
        XCTAssertEqual(learned, DeviceRoute(host: host, port: port, audioPort: 42472))
    }

    @MainActor func testBonjourDiscoversWithoutAnAddressAndIgnoresWrongPeer() async throws {
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var mac = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        mac.directControlPort = try availablePort()
        var pad = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        var stranger = try PairedPeer(key: Data(repeating: 2, count: 32), name: "iPad", platform: .ipad, localRole: .initiator)
        stranger.audioAddress = try DirectAudioAddress(host: "127.0.0.1", controlPort: mac.directControlPort)
        var learned: DeviceRoute?
        mac.directAudioPort = 42472
        let receiver = DirectCoordination(peer: { mac }, enabled: { true },
            request: { nil }, incoming: { XCTAssertNil($0) })
        let wrong = DirectCoordination(peer: { stranger }, routeChanged: { _ in XCTFail("Cached an unverified host") },
            enabled: { true }, request: { nil }, incoming: { XCTAssertNil($0) })
        receiver.start()
        wrong.start()
        defer { receiver.stop(); wrong.stop() }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(receiver.status.connected)
        XCTAssertFalse(wrong.status.connected)
        wrong.stop()
        XCTAssertNil(pad.audioAddress)
        var attempts = 0
        let sender = DirectCoordination(peer: { pad }, routeChanged: { route in
            attempts += 1
            if attempts == 1 { return } // The first write failed. The next frame must retry.
            pad.discoveredRoute = route
            learned = route
        }, enabled: { true }, request: { nil }, incoming: { XCTAssertNil($0) })
        sender.start()
        defer { sender.stop() }
        try await eventually { sender.status.connected && receiver.status.connected && learned != nil }
        XCTAssertEqual(attempts, 2)
        let route = try XCTUnwrap(learned)
        XCTAssertEqual(route.port, mac.directControlPort)
        XCTAssertNil(route.audioAddress)
        mac.speakerShared = true
        try await eventually { learned?.audioPort != nil }
        XCTAssertEqual(learned?.audioAddress?.speakerPort, 42473)
        mac.speakerShared = false
        try await eventually { learned?.audioPort == nil }
        XCTAssertEqual(learned, route)
        XCTAssertTrue(sender.status.connected && receiver.status.connected)
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(try JSONDecoder().decode(PairedPeer.self, from: JSONEncoder().encode(pad)).discoveredRoute, route)
    }

    @MainActor func testEncryptedConnectionWithoutAudioAndDirectionalConsent() async throws {
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var mac = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        var pad = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        let port = try availablePort()
        mac.directControlPort = port
        pad.audioAddress = try DirectAudioAddress(host: "127.0.0.1", controlPort: port)
        var enabled = true, sent = 0, received = 0
        var demand = false
        let receiver = DirectCoordination(peer: { mac }, enabled: { enabled }, request: {
            XCTFail("The Mac did not grant permission in the opposite direction")
            return nil
        }, incoming: { update in
            demand = update?.quiet == true
            if demand { received += 1 }
        })
        let sender = DirectCoordination(peer: { pad }, enabled: { true }, request: {
            sent += 1
            return PeerQuietUpdate(origin: "initiator", revision: UInt64(sent), quiet: true,
                                   validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds, key: key)
        }, incoming: { XCTAssertNil($0) })
        defer { receiver.stop(); sender.stop() }
        receiver.start()
        sender.start()
        try await eventually { receiver.status.connected && sender.status.connected }
        XCTAssertEqual(sent, 0)
        XCTAssertFalse(sender.status.peerAccepts)
        mac.remoteDucking = true
        try await eventually { sender.status.peerAccepts && demand }
        let accepted = received
        mac.remoteDucking = false
        receiver.revoke()
        XCTAssertFalse(demand)
        try await eventually { !sender.status.peerAccepts }
        XCTAssertEqual(received, accepted, "A frame already in flight must not renew a revoked grant")
        enabled = false
        mac.remoteDucking = true
        let before = sent
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertTrue(sender.status.connected && receiver.status.connected)
        XCTAssertEqual(sent, before)
        enabled = true
        try await eventually { demand }
        receiver.stop()
        XCTAssertFalse(demand)
        try await eventually { !sender.status.connected && !receiver.status.connected }
        receiver.start()
        try await eventually { sender.status.connected && receiver.status.connected && demand }
        sender.stop()
        try await eventually { !receiver.status.connected && !demand }
        XCTAssertFalse(sender.isConnected(to: try XCTUnwrap(pad.audioAddress)))
    }
}

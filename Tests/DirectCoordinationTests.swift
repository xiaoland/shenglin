import Foundation
import Network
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
    private func availablePort() throws -> UInt16 {
        let listener = try NWListener(using: .tcp)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .global())
        defer { listener.cancel() }
        XCTAssertEqual(ready.wait(timeout: .now() + 3), .success)
        return try XCTUnwrap(listener.port?.rawValue)
    }

    @MainActor func testBonjourDiscoversWithoutAnAddressAndIgnoresWrongPeer() async throws {
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var mac = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        mac.directControlPort = try availablePort()
        var pad = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        var stranger = try PairedPeer(key: Data(repeating: 2, count: 32), name: "iPad", platform: .ipad, localRole: .initiator)
        stranger.audioAddress = try DirectAudioAddress(host: "127.0.0.1", controlPort: mac.directControlPort)
        let idle: (Bool) -> CoordinationFrame = { _ in
            CoordinationFrame(acceptsRequests: false, requestedByPeer: false) { nil }
        }
        var receiverOnline = false, senderOnline = false
        var learned: DeviceRoute?
        var advertisedPort: UInt16?
        let receiver = DirectCoordination(peer: mac, outgoing: { requested in
            CoordinationFrame(acceptsRequests: false, requestedByPeer: requested, audioPort: advertisedPort) { nil }
        }, incoming: { XCTAssertNil($0) },
                                          state: { online, _ in receiverOnline = online })
        let wrong = DirectCoordination(peer: stranger, routeChanged: { _ in XCTFail("Cached an unverified host") },
            outgoing: idle, incoming: { _ in XCTFail("Unpaired request") }, state: { online, _ in XCTAssertFalse(online) })
        receiver.start()
        wrong.start()
        defer { receiver.stop(); wrong.stop() }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(receiverOnline)
        wrong.stop()
        XCTAssertNil(pad.audioAddress)
        let sender = DirectCoordination(peer: pad, routeChanged: { learned = $0 },
            outgoing: idle, incoming: { XCTAssertNil($0) }, state: { online, _ in senderOnline = online })
        sender.start()
        defer { sender.stop() }
        for _ in 0..<150 {
            if senderOnline && receiverOnline && learned != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(senderOnline && receiverOnline)
        let route = try XCTUnwrap(learned)
        XCTAssertEqual(route.port, mac.directControlPort)
        XCTAssertNil(route.audioAddress)
        advertisedPort = 42472
        for _ in 0..<50 where learned?.audioPort == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(learned?.audioAddress?.speakerPort, 42473)
        advertisedPort = nil
        for _ in 0..<50 where learned?.audioPort != nil { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(learned, route)
        XCTAssertTrue(senderOnline && receiverOnline)
        pad.discoveredRoute = route
        XCTAssertEqual(try JSONDecoder().decode(PairedPeer.self, from: JSONEncoder().encode(pad)).discoveredRoute, route)
    }

    @MainActor func testEncryptedConnectionWithoutAudioAndDirectionalConsent() async throws {
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var mac = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        var pad = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        let port = try availablePort()
        mac.directControlPort = port
        pad.audioAddress = try DirectAudioAddress(host: "127.0.0.1", controlPort: port)
        var allow = false
        var padOnline = false, macOnline = false, accepts = false
        var sent = 0, received = 0
        let receiver = DirectCoordination(peer: mac, outgoing: { requested in
            CoordinationFrame(acceptsRequests: allow, requestedByPeer: requested) {
                XCTFail("The Mac did not grant permission in the opposite direction")
                return PeerQuietUpdate(origin: "responder", revision: 1, quiet: false, validUntil: 0, key: key)
            }
        }, incoming: { update in
            if update?.quiet == true { received += 1 }
        }, state: { connected, _ in padOnline = connected })
        let sender = DirectCoordination(peer: pad, outgoing: { requested in
            CoordinationFrame(acceptsRequests: false, requestedByPeer: requested) {
                sent += 1
                return PeerQuietUpdate(origin: "initiator", revision: UInt64(sent), quiet: true,
                                       validUntil: Int64(Date().timeIntervalSince1970) + PeerTiming.leaseSeconds, key: key)
            }
        }, incoming: { XCTAssertNil($0) }, state: { connected, permitted in
            macOnline = connected
            accepts = permitted
        })
        defer { receiver.stop(); sender.stop() }
        receiver.start()
        sender.start()
        func eventually(_ condition: () -> Bool) async throws {
            for _ in 0..<120 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTFail("Timed out waiting for a direct connection transition")
        }
        try await eventually { padOnline && macOnline }
        XCTAssertEqual(sent, 0)
        XCTAssertFalse(accepts)
        allow = true
        try await eventually { accepts && received > 0 }
        allow = false
        try await eventually { !accepts }
        let before = sent
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertTrue(macOnline && padOnline)
        XCTAssertEqual(sent, before)
        receiver.stop()
        try await eventually { !macOnline && !padOnline }
    }
}

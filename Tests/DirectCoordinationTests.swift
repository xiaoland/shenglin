import Foundation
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

    func testOldAudioGrantsNeverEnableRemoteCoordination() throws {
        var peer = try PairedPeer(key: Data(repeating: 7, count: 32), name: "Mac", platform: .mac, localRole: .responder)
        peer.directAudioPort = 42470
        peer.microphoneShared = true
        peer.audioAddress = try DirectAudioAddress(host: "127.0.0.1")
        let stored = try JSONEncoder().encode(peer)
        let restored = try JSONDecoder().decode(PairedPeer.self, from: stored)
        XCTAssertNil(restored.directControlPort)
        XCTAssertNil(restored.audioAddress?.controlPort)
        XCTAssertNil(restored.remoteDucking)
        for invalid: UInt16 in [0, 42470, 42471] {
            XCTAssertThrowsError(try DirectAudioAddress(host: "127.0.0.1", controlPort: invalid))
        }
    }

    @MainActor func testEncryptedConnectionWithoutAudioAndDirectionalConsent() async throws {
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var mac = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
        var pad = try PairedPeer(key: key, name: "iPad", platform: .ipad, localRole: .initiator)
        let port = UInt16.random(in: 51000...65000)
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

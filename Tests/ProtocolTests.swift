import Foundation
import ShenglinRust
@testable import ShenglinCore
import XCTest

final class ProtocolTests: XCTestCase {
    func testRemoteAudioReportsOnlyBoundedControlErrors() throws {
        let message = Data(#"{"error":"麦克风已被占用"}"#.utf8)
        XCTAssertThrowsError(try PeerAudioConnection.checkRemoteError(Data([1]) + message)) {
            XCTAssertEqual($0.localizedDescription, L("Remote device: %@", "麦克风已被占用"))
        }
        XCTAssertNoThrow(try PeerAudioConnection.checkRemoteError(Data([2]) + message))
        XCTAssertNoThrow(try PeerAudioConnection.checkRemoteError(Data([1]) + Data(#"{"sampleRate":48000}"#.utf8)))
        let oversized = try JSONSerialization.data(withJSONObject: ["error": String(repeating: "x", count: 513)])
        XCTAssertNoThrow(try PeerAudioConnection.checkRemoteError(Data([1]) + oversized))
    }

    func testRemoteMountPreservesLocalConfigurationAndRejectsAmbiguousSources() throws {
        let legacy = try JSONDecoder().decode(DedicatedMicrophone.self, from: Data(#"{"bundle":"example.local","name":"Local","sourceUID":"usb"}"#.utf8))
        XCTAssertNil(legacy.remoteSource)
        for partial in [DedicatedMicrophone(bundle: "test", name: "Mic", sampleRate: 48000),
                        DedicatedMicrophone(bundle: "test", name: "Mic", channels: 1),
                        DedicatedMicrophone(bundle: "test", name: "Mic", sourceUID: "")] {
            XCTAssertThrowsError(try MicrophoneStore.validate([partial]))
        }
        let remote = RemoteMicrophoneSource(peerID: "Shenglin-0123456789abcdef", sourceID: "capture-endpoint")
        let mount = DedicatedMicrophone(bundle: "remote.example", name: "Peer mic", sampleRate: 48000, channels: 1, remoteSource: remote)
        try MicrophoneStore.validate([legacy, mount])
        XCTAssertEqual(try JSONDecoder().decode(DedicatedMicrophone.self, from: JSONEncoder().encode(mount)), mount)
        XCTAssertThrowsError(try MicrophoneStore.validate([DedicatedMicrophone(bundle: "remote.example", name: "Invalid", sourceUID: "usb", sampleRate: 48000, channels: 1, remoteSource: remote)]))
        XCTAssertThrowsError(try MicrophoneStore.validate([DedicatedMicrophone(bundle: "remote.example", name: "Invalid", sampleRate: 48000, channels: 2, remoteSource: remote)]))
        XCTAssertFalse(RemoteMicrophoneSource(peerID: "unknown", sourceID: "endpoint").valid)
        XCTAssertFalse(RemoteMicrophoneSource(peerID: remote.peerID, sourceID: "").valid)
    }

    func testRemoteMicrophoneGainPersistsAndClampsFullScale() throws {
        let legacy = try JSONDecoder().decode(DedicatedMicrophone.self, from: Data(#"{"bundle":"local","name":"Local"}"#.utf8))
        XCTAssertEqual(legacy.inputGain, 1)
        let remote = RemoteMicrophoneSource(peerID: "Shenglin-0123456789abcdef", sourceID: "capture")
        var device = DedicatedMicrophone(bundle: "remote.test", name: "Mic", sampleRate: 48000,
            channels: 1, remoteSource: remote, gain: 8)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("microphones.json")
        try MicrophoneStore(devices: [legacy, device]).save(at: url)
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [legacy, device])
        let uid = device.uid
        device.gain = 1
        XCTAssertEqual(device.uid, uid)
        for invalid: Float in [0, -1, 3, 9, .infinity, .nan] {
            device.gain = invalid
            XCTAssertThrowsError(try MicrophoneStore(devices: [device]).save(at: url))
        }
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [legacy, DedicatedMicrophone(
            bundle: "remote.test", name: "Mic", sampleRate: 48000, channels: 1, remoteSource: remote, gain: 8)])
        var local = legacy
        local.gain = 8
        XCTAssertThrowsError(try MicrophoneStore.validate([local]))
        let signal: [Float] = [-0.25, -0.125, -0.01, 0, 0.01, 0.125, 0.25]
        let pcm = signal.withUnsafeBytes { Data($0) }
        let clipped: [Float] = [-1, -1, -0.08, 0, 0.08, 1, 1]
        XCTAssertEqual(MicrophoneGain.apply(pcm, gain: 1), pcm)
        XCTAssertEqual(MicrophoneGain.apply(pcm, gain: 8), clipped.withUnsafeBytes { Data($0) })
    }

    func testConcurrentInputApplicationsKeepTheirOwnOutputWhileBackgroundUsesOneGain() {
        let protected: Set<String> = ["bundle:voice.a", "bundle:voice.b"]
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["bundle:voice.a"], protected: protected, browser: false, requested: 0.2), 1)
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["path:/helper", "bundle:voice.b"], protected: protected, browser: false, requested: 0.2), 1)
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["bundle:music"], protected: protected, browser: false, requested: 0.2), 0.2)
        // A leaves while B remains: protection is recomputed without requiring a quiet=false transition.
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["bundle:voice.a"], protected: ["bundle:voice.b"], browser: false, requested: 0.2), 0.2)
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["bundle:music"], protected: protected, browser: false, requested: nil), 1)
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["bundle:browser"], protected: [], browser: true, requested: 0), 1)
        XCTAssertEqual(VolumePolicy.outputGain(identities: [], protected: [], browser: false, requested: 0), 1)
        XCTAssertEqual(VolumePolicy.outputGain(identities: ["bundle:music"], protected: [], browser: false, requested: .nan), 1)
    }

    func testManualDemandExpiresEvenBeforeTimerRuns() {
        let ledger = PeerDemandLedger()
        let key = Data(repeating: 7, count: 32)
        let request = PeerQuietUpdate(origin: "mac", revision: 1, quiet: true, validUntil: 120, key: key)
        XCTAssertEqual(ledger.demand(at: 100), .idle)
        XCTAssertTrue(ledger.accept(request, from: "a", expectedOrigin: "mac", key: key, at: 100).accepted)
        XCTAssertEqual(ledger.demand(at: 100), .automatic)
        ledger.takeOver(at: 101)
        XCTAssertEqual(ledger.demand(at: 119), .manual)
        XCTAssertEqual(ledger.demand(at: 120), .idle)
    }

    func testLocalAndRemoteQuietDemandKeepsTheLowerOutputTarget() {
        XCTAssertNil(VolumePolicy.quietTarget(local: nil, remote: nil))
        XCTAssertEqual(VolumePolicy.quietTarget(local: 0.25, remote: nil), 0.25)
        XCTAssertEqual(VolumePolicy.quietTarget(local: nil, remote: 0.4), 0.4)
        XCTAssertEqual(VolumePolicy.quietTarget(local: 0.25, remote: 0.1), 0.1)
    }

    func testPeerResultsNeverExposeWireCodes() {
        XCTAssertEqual(PeerResult.message("restoring", device: "测试 iPad"),
                       L("Restoring %@ volume", "测试 iPad"))
        XCTAssertEqual(PeerResult.message("outsideSpace", device: "测试 iPad"),
                       L("%@ does not meet proximity requirements", "测试 iPad"))
        XCTAssertEqual(PeerResult.message("unexpectedCode", device: "测试 iPad"),
                       L("Unexpected response from %@", "测试 iPad"))
    }

    func testSpaceModesRequireVerifiedTransportEvidence() {
        XCTAssertFalse(SpaceMode.nearbyOrWiFi.allows(ble: false, wifi: false))
        XCTAssertTrue(SpaceMode.nearbyOrWiFi.allows(ble: true, wifi: false))
        XCTAssertTrue(SpaceMode.nearbyOrWiFi.allows(ble: false, wifi: true))
        XCTAssertFalse(SpaceMode.nearbyAndWiFi.allows(ble: true, wifi: false))
        XCTAssertFalse(SpaceMode.nearbyAndWiFi.allows(ble: false, wifi: true))
        XCTAssertTrue(SpaceMode.nearbyAndWiFi.allows(ble: true, wifi: true))
        var gate = SpaceGate()
        XCTAssertFalse(gate.allows(.nearbyAndWiFi, ble: true, wifi: false, at: 100))
        XCTAssertTrue(gate.allows(.nearbyAndWiFi, ble: true, wifi: true, at: 101))
        XCTAssertTrue(gate.allows(.nearbyAndWiFi, ble: true, wifi: false, at: 120))
        XCTAssertFalse(gate.allows(.nearbyAndWiFi, ble: true, wifi: false, at: 121))
        XCTAssertTrue(gate.allows(.nearbyOrWiFi, ble: true, wifi: false, at: 122))
        gate.reset()
        XCTAssertFalse(gate.allows(.nearbyAndWiFi, ble: true, wifi: false, at: 122))
    }

    func testNetworkScopeKeepsWiFiDistinctFromAuthenticatedLAN() {
        XCTAssertEqual(NetworkScope(rawValue: "wifi"), .wifi)
        XCTAssertEqual(NetworkScope(rawValue: "lan"), .lan)
        XCTAssertFalse(NetworkScope.wifi.allows(lanVerified: true, wifiVerified: false))
        XCTAssertTrue(NetworkScope.wifi.allows(lanVerified: true, wifiVerified: true))
        XCTAssertTrue(NetworkScope.lan.allows(lanVerified: true, wifiVerified: false))
        XCTAssertFalse(NetworkScope.lan.allows(lanVerified: false, wifiVerified: false))
        var gate = SpaceGate()
        XCTAssertTrue(gate.allows(.nearbyOrWiFi, ble: false, wifi: true, at: 100))
        gate.reset() // Changing LAN to Wi-Fi must not retain the old network's grace period.
        XCTAssertFalse(gate.allows(.nearbyOrWiFi, ble: false, wifi: false, at: 101))
        XCTAssertTrue(gate.allows(.nearbyOrWiFi, ble: true, wifi: false, at: 101))
        gate.reset()
        XCTAssertFalse(gate.allows(.nearbyAndWiFi, ble: true, wifi: false, at: 101))
    }

    func testPeerExchangeRepliesToTheReceivedRevisionWithTheAppliedTarget() {
        let key = Data(repeating: 7, count: 32)
        let sent = PeerQuietUpdate(origin: "initiator", revision: 18, quiet: false, validUntil: 120, key: key)
        let request = PeerQuietUpdate(origin: "responder", revision: 42, quiet: true, validUntil: 120, key: key)
        let exchange = PeerExchange(key: key, role: .initiator, local: { sent }, receive: {
            XCTAssertEqual($0, request)
            return ("applied", 140)
        })
        let reply = exchange.reply(to: request)
        XCTAssertEqual(reply.revision, request.revision)
        XCTAssertTrue(reply.quiet)
        XCTAssertEqual(reply.targetMilli, 140)
        XCTAssertEqual(reply.result, "applied")
        XCTAssertTrue(reply.valid(key: key, expectedOrigin: "initiator"))
    }

    func testOptionalMediumEvidenceDoesNotInvalidateLegacyIdentityFrames() throws {
        for evidence in ["", ",\"medium\":null", ",\"medium\":42,\"mediumSignature\":{}",
                         ",\"medium\":\"unknown\",\"mediumSignature\":\"invalid\""] {
            let key = Data(repeating: 3, count: 32)
            let session = try StateSession(key: key, local: "initiator", remote: "responder", medium: "wifi")
            let challenge = session.challenge()
            let json = try JSONSerialization.jsonObject(with: Data(challenge.utf8)) as? [String: String]
            let nonce = try XCTUnwrap(json?["nonce"])
            let signature = wifiProofSign(role: "responder", nonce: nonce, key: key)
            _ = try session.receive(line: challenge, now: 100, elapsedMillis: 0)
            let proof = #"{"kind":"proof","nonce":"\#(nonce)","signature":"\#(signature)"\#(evidence)}"#
            XCTAssertThrowsError(try session.receive(line: #"{"kind":"proof","nonce":"\#(nonce)","signature":42}"#, now: 100, elapsedMillis: 0))
            XCTAssertEqual(try session.receive(line: proof, now: 100, elapsedMillis: 0), .reply(line: #"{"kind":"ready"}"#))
            XCTAssertEqual(try session.receive(line: #"{"kind":"ready"}"#, now: 100, elapsedMillis: 0), .connected(wifi: false))
            XCTAssertEqual(try session.publish(name: "Mac", update: nil, elapsedMillis: 1).count, 1)
            XCTAssertTrue(try session.publish(name: "Mac", update: nil, elapsedMillis: 2).isEmpty)
            XCTAssertThrowsError(try session.publish(name: "Mac", update: nil, elapsedMillis: 20_000))
        }
    }

    func testNetworkMediumProofBindsMediumRoleNonceAndPairingKey() throws {
        let key = Data(repeating: 3, count: 32)
        let nonce = Data(repeating: 4, count: 16).base64EncodedString()
        let proof = try networkMediumProofSign(role: "initiator", nonce: nonce, medium: "wifi", key: key)
        XCTAssertTrue(networkMediumProofValid(signature: proof, role: "initiator", nonce: nonce, medium: "wifi", key: key))
        XCTAssertFalse(networkMediumProofValid(signature: proof, role: "initiator", nonce: nonce, medium: "ethernet", key: key))
        XCTAssertFalse(networkMediumProofValid(signature: proof, role: "responder", nonce: nonce, medium: "wifi", key: key))
        XCTAssertFalse(networkMediumProofValid(signature: proof, role: "initiator", nonce: Data(repeating: 5, count: 16).base64EncodedString(), medium: "wifi", key: key))
        XCTAssertFalse(networkMediumProofValid(signature: proof, role: "initiator", nonce: "", medium: "wifi", key: key))
        XCTAssertFalse(networkMediumProofValid(signature: proof, role: "initiator", nonce: nonce, medium: "wifi", key: Data(repeating: 6, count: 32)))
    }

    func testWiFiProofBindsPairingKeyRoleAndFreshChallenge() {
        let key = Data(repeating: 3, count: 32)
        let nonce = Data(repeating: 4, count: 16).base64EncodedString()
        let proof = wifiProofSign(role: "ipad", nonce: nonce, key: key)
        XCTAssertTrue(wifiProofValid(signature: proof, role: "ipad", nonce: nonce, key: key))
        XCTAssertFalse(wifiProofValid(signature: proof, role: "mac", nonce: nonce, key: key))
        XCTAssertFalse(wifiProofValid(signature: proof, role: "ipad", nonce: Data(repeating: 5, count: 16).base64EncodedString(), key: key))
        XCTAssertFalse(wifiProofValid(signature: proof, role: "ipad", nonce: nonce, key: Data(repeating: 6, count: 32)))
    }

    func testDirectMacPeersKeepKeysAcksAndDemandIndependent() {
        let keyA = Data(repeating: 21, count: 32)
        let keyB = Data(repeating: 22, count: 32)
        let nonce = Data(repeating: 23, count: 16).base64EncodedString()
        let proofA = wifiProofSign(role: PeerRole.initiator.rawValue, nonce: nonce, key: keyA)
        XCTAssertTrue(wifiProofValid(signature: proofA, role: PeerRole.initiator.rawValue, nonce: nonce, key: keyA))
        XCTAssertFalse(wifiProofValid(signature: proofA, role: PeerRole.initiator.rawValue, nonce: nonce, key: keyB))
        XCTAssertFalse(wifiProofValid(signature: proofA, role: PeerRole.responder.rawValue, nonce: nonce, key: keyA))

        let a = PeerQuietUpdate(origin: PeerRole.initiator.rawValue, revision: 1, quiet: true,
                                validUntil: 120, key: keyA)
        let b = PeerQuietUpdate(origin: PeerRole.responder.rawValue, revision: 1, quiet: true,
                                validUntil: 120, key: keyB)
        let ledger = PeerDemandLedger()
        XCTAssertEqual(ledger.accept(a, from: "mac-a", expectedOrigin: PeerRole.initiator.rawValue,
                                    key: keyA, at: 100).transition, .started)
        XCTAssertEqual(ledger.accept(b, from: "mac-b", expectedOrigin: PeerRole.responder.rawValue,
                                     key: keyB, at: 100).activeCount, 2)
        XCTAssertEqual(ledger.stopResponding(to: "mac-a", at: 101), .updated)
        XCTAssertEqual(ledger.activeCount(at: 101), 1)
        let ack = PeerStateAck(origin: PeerRole.responder.rawValue, revision: 1, quiet: true,
                               result: "alreadyQuiet", key: keyA)
        XCTAssertTrue(ack.valid(key: keyA, expectedOrigin: PeerRole.responder.rawValue))
        XCTAssertFalse(ack.valid(key: keyB, expectedOrigin: PeerRole.responder.rawValue))
        XCTAssertEqual(ledger.stopResponding(to: "mac-b", at: 102), .ended(manual: false))
    }

    func testPeerRequestsRemainIndependentAcrossRetriesExpiryAndManualTakeover() throws {
        let key = Data(repeating: 9, count: 32)
        func update(_ revision: UInt64, _ quiet: Bool, _ until: Int64) -> PeerQuietUpdate {
            PeerQuietUpdate(origin: PeerRole.responder.rawValue, revision: revision, quiet: quiet, validUntil: until, key: key)
        }
        let ledger = PeerDemandLedger()
        XCTAssertEqual(ledger.accept(update(1, true, 120), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 100).transition, .started)
        let replay = ledger.accept(update(1, true, 120), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 101)
        XCTAssertEqual(replay.activeCount, 1)
        XCTAssertFalse(replay.accepted)
        XCTAssertEqual(ledger.accept(update(1, true, 125), from: "b", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 105).activeCount, 2)
        XCTAssertEqual(ledger.accept(update(2, false, 120), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 106).activeCount, 1)
        XCTAssertEqual(ledger.expire(at: 124), .unchanged)
        XCTAssertEqual(ledger.expire(at: 125), .ended(manual: false))

        XCTAssertEqual(ledger.accept(update(3, true, 145), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 130).transition, .started)
        ledger.takeOver(at: 130)
        XCTAssertEqual(ledger.accept(update(2, true, 145), from: "b", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 131).transition, .updated)
        XCTAssertEqual(ledger.accept(update(4, false, 145), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 132).transition, .updated)
        let ended = ledger.accept(update(3, false, 145), from: "b", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 133)
        XCTAssertEqual(ended.transition, .ended(manual: true))
        XCTAssertFalse(ledger.manualTakeover)

        let defaults = try isolatedLedgerStorage()
        defaults.set(try JSONEncoder().encode(ledger.snapshot), forKey: "peerDemandLedgerV3")
        let next = PeerDemandLedger(defaults)
        XCTAssertEqual(next.accept(update(2, true, 145), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 134).transition, .unchanged)
        XCTAssertEqual(next.accept(update(5, true, 145), from: "a", expectedOrigin: PeerRole.initiator.rawValue, key: key, at: 134).transition, .unchanged)
        XCTAssertEqual(next.accept(update(5, true, 145), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: Data(repeating: 8, count: 32), at: 134).transition, .unchanged)
        XCTAssertEqual(next.accept(update(5, true, 145), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 134).transition, .started)
        next.takeOver(at: 144)
        XCTAssertEqual(next.demand(at: 145), .idle)
        let renewalAfterTimerDelay = next.accept(update(6, true, 160), from: "a", expectedOrigin: PeerRole.responder.rawValue, key: key, at: 146)
        XCTAssertTrue(renewalAfterTimerDelay.accepted)
        XCTAssertEqual(renewalAfterTimerDelay.transition, .started)
        XCTAssertEqual(next.demand(at: 146), .automatic)
        XCTAssertEqual(renewalAfterTimerDelay.activeCount, 1)
        XCTAssertEqual(next.expire(at: 160), .ended(manual: false))
        let ack = PeerStateAck(origin: PeerRole.initiator.rawValue, revision: 5, quiet: true, result: "applied", key: key)
        XCTAssertTrue(ack.valid(key: key, expectedOrigin: PeerRole.initiator.rawValue))
        XCTAssertFalse(ack.valid(key: key, expectedOrigin: PeerRole.responder.rawValue))

        let threeSources = PeerDemandLedger()
        for source in ["mac-a", "mac-b", "ipad-c"] {
            _ = threeSources.accept(update(10, true, 155), from: source,
                                    expectedOrigin: PeerRole.responder.rawValue, key: key, at: 140)
        }
        XCTAssertEqual(threeSources.activeCount(at: 140), 3)
        XCTAssertEqual(threeSources.stopResponding(to: "mac-a", at: 141), .updated)
        XCTAssertEqual(threeSources.activeCount(at: 141), 2)
        for source in ["mac-b"] {
            XCTAssertEqual(threeSources.accept(update(11, false, 155), from: source,
                                               expectedOrigin: PeerRole.responder.rawValue, key: key, at: 141).transition, .updated)
        }
        XCTAssertEqual(threeSources.activeCount(at: 141), 1)
        XCTAssertEqual(threeSources.accept(update(11, false, 155), from: "ipad-c",
                                          expectedOrigin: PeerRole.responder.rawValue, key: key, at: 141).transition, .ended(manual: false))
    }

    func testPeerClockSkewDoesNotDisconnectOrExtendReceiverLease() {
        let key = Data(repeating: 7, count: 32)
        let origin = PeerRole.initiator.rawValue
        func update(_ revision: UInt64, until: Int64) -> PeerQuietUpdate {
            PeerQuietUpdate(origin: origin, revision: revision, quiet: true, validUntil: until, key: key)
        }
        let state = update(1, until: 120)
        // Sender is ahead at an integer-second boundary, or behind the receiver.
        for now: Int64 in [99, 95, 101] {
            XCTAssertTrue(state.valid(key: key, expectedOrigin: origin, now: now))
        }
        XCTAssertFalse(state.valid(key: key, expectedOrigin: origin, now: 94))
        XCTAssertFalse(state.valid(key: key, expectedOrigin: origin, now: 120))

        let ledger = PeerDemandLedger()
        XCTAssertEqual(ledger.accept(state, from: "mac", expectedOrigin: origin, key: key, at: 99).transition, .started)
        XCTAssertEqual(ledger.snapshot.records["mac"]?.validUntil, 119)
        XCTAssertFalse(ledger.accept(state, from: "mac", expectedOrigin: origin, key: key, at: 100).accepted)
        XCTAssertEqual(ledger.snapshot.records["mac"]?.validUntil, 119)
        XCTAssertEqual(ledger.expire(at: 118), .unchanged)
        XCTAssertEqual(ledger.expire(at: 119), .ended(manual: false))

        XCTAssertEqual(ledger.accept(update(2, until: 145), from: "mac", expectedOrigin: origin, key: key, at: 120).transition, .started)
        XCTAssertEqual(ledger.snapshot.records["mac"]?.validUntil, 140)
        XCTAssertEqual(ledger.expire(at: 140), .ended(manual: false))
        XCTAssertEqual(ledger.accept(update(3, until: 160), from: "mac", expectedOrigin: origin, key: key, at: 141).transition, .started)
        XCTAssertEqual(ledger.snapshot.records["mac"]?.validUntil, 160)
    }

    func testUnknownPeerRecordingStateDoesNotRenewOrImmediatelyClearQuietLease() throws {
        let key = Data(repeating: 7, count: 32)
        let ledger = PeerDemandLedger()
        let active = PeerQuietUpdate(origin: PeerRole.responder.rawValue, revision: 1,
                                     quiet: true, validUntil: 120, key: key)
        let unknown = PeerQuietUpdate(origin: PeerRole.responder.rawValue, revision: 2,
                                      quiet: false, known: false, validUntil: 124, key: key)
        var modified = try XCTUnwrap(JSONSerialization.jsonObject(with: unknown.wire) as? [String: Any])
        modified["known"] = true
        let forged = try PeerQuietUpdate(wire: JSONSerialization.data(withJSONObject: modified))
        XCTAssertFalse(forged.valid(key: key, expectedOrigin: PeerRole.responder.rawValue, now: 105))
        XCTAssertEqual(ledger.accept(active, from: "ipad", expectedOrigin: PeerRole.responder.rawValue,
                                    key: key, at: 100).transition, .started)
        let change = ledger.accept(unknown, from: "ipad", expectedOrigin: PeerRole.responder.rawValue,
                                   key: key, at: 105)
        XCTAssertTrue(change.accepted)
        XCTAssertEqual(change.transition, .updated)
        XCTAssertEqual(ledger.activeCount(at: 119), 1)
        XCTAssertEqual(ledger.expire(at: 120), .ended(manual: false))
    }

    func testVolumeRestoration() {
        XCTAssertEqual(volumeTarget(current: 0.5, configured: 0.1), 0.1)
        XCTAssertNil(volumeTarget(current: 0.05, configured: 0.1))
        let saved = QuietSnapshot(original: 0.5, applied: 0.1, route: "speaker")
        XCTAssertEqual(VolumePolicy.restore(current: 0.1, route: "speaker", snapshot: saved), 0.5)
        XCTAssertNil(VolumePolicy.restore(current: 0.3, route: "speaker", snapshot: saved))
        XCTAssertNil(VolumePolicy.restore(current: 0.1, route: "headphones", snapshot: saved))
    }

    func testExcludedInputSourcesAcrossConcurrentProcessesAndRestart() {
        let koe = "bundle:nz.owo.koe"
        let chat = "bundle:com.example.chat"
        let active: [Int32: Set<String>] = [
            14259: [koe, "path:/Applications/Koe.app/Contents/MacOS/Koe"],
            53878: [chat],
        ]
        XCTAssertEqual(InputExclusionPolicy.activePIDs(active, excluded: []), [14259, 53878])
        XCTAssertEqual(InputExclusionPolicy.activePIDs(active, excluded: [koe]), [53878])
        XCTAssertEqual(InputExclusionPolicy.activePIDs(active, excluded: [chat]), [14259])
        XCTAssertTrue(InputExclusionPolicy.activePIDs(active, excluded: [koe, chat]).isEmpty)
        XCTAssertTrue(InputExclusionPolicy.activePIDs([246: [koe, "bundle:koe.helper"]], excluded: [koe]).isEmpty)
    }

    func testLegacySelectionDoesNotBecomeAnExclusion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = directory.appendingPathComponent("selection.json")
        let exclusions = directory.appendingPathComponent("exclusions.json")
        try Data(#"{"selected":["bundle:nz.owo.koe"]}"#.utf8).write(to: legacy)
        XCTAssertEqual(try InputExclusionStore.load(at: exclusions, legacyURL: legacy), [])
        try InputExclusionStore.change("bundle:com.openai.codex", add: true, at: exclusions, legacyURL: legacy)
        XCTAssertEqual(try InputExclusionStore.load(at: exclusions, legacyURL: legacy), ["bundle:com.openai.codex"])
        try InputExclusionStore.change("bundle:com.openai.codex", add: false, at: exclusions, legacyURL: legacy)
        XCTAssertEqual(try InputExclusionStore.load(at: exclusions, legacyURL: legacy), [])
    }

    func testDedicatedMicrophonesStayStableAndOnlySuppressFullyMutedInputs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("microphones.json")
        let a = DedicatedMicrophone(bundle: "test.a", name: "A")
        let b = DedicatedMicrophone(bundle: "test.b", name: "B")
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [])
        try MicrophoneStore(devices: [b, a]).save(at: url)
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [a, b])
        XCTAssertEqual(a.uid, DedicatedMicrophone(bundle: "test.a", name: "Renamed").uid)
        XCTAssertEqual(a.outputSampleRate, 48000)
        XCTAssertEqual(a.outputChannels, 2)
        let selected = DedicatedMicrophone(bundle: "test.a", name: "A", sourceUID: "usb.audio.1",
            sampleRate: 44100, channels: 1)
        try MicrophoneStore(devices: [selected, b]).save(at: url)
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [selected, b])
        XCTAssertEqual(selected.uid, a.uid)
        XCTAssertThrowsError(try MicrophoneStore(devices: [
            .init(bundle: "test.a", name: "A", sourceUID: "usb.audio.1", sampleRate: 44100, channels: 3)
        ]).save(at: url))
        try MicrophoneStore(devices: [a, b]).save(at: url)
        XCTAssertThrowsError(try MicrophoneStore(devices: [a, a]).save(at: url))
        XCTAssertThrowsError(try MicrophoneStore(devices: [.init(bundle: "bad/id", name: "Bad")]).save(at: url))
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [a, b])
        try MicrophoneStore(devices: [b]).save(at: url)
        XCTAssertEqual(try MicrophoneStore.load(at: url).devices, [b])
        XCTAssertEqual(DedicatedInputPolicy.mutedPIDs([1: [10], 2: [20], 3: [10, 20], 4: []], mutedDevices: [10]), [1])
        XCTAssertEqual(DedicatedInputPolicy.mutedPIDs([1: [10], 2: [20], 3: [10, 20]], mutedDevices: [10, 20]), [1, 2, 3])
    }

    func testMuteChoicesPersistIndependentlyOfExclusions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let muted = directory.appendingPathComponent("muted.json")
        let file = directory.appendingPathComponent("microphones.json")
        XCTAssertEqual(try MicrophoneStore.load(at: file).muted, [])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"muted":["bundle:a","path:/other"]}"#.utf8).write(to: muted)
        XCTAssertEqual(try MicrophoneStore.load(at: file).muted, ["bundle:a", "path:/other"])
        let old = Data(#"[{"bundle":"a","name":"A"}]"#.utf8)
        try old.write(to: file)
        var settings = try MicrophoneStore.load(at: file)
        XCTAssertEqual(settings.devices.first?.outputChannels, 2)
        XCTAssertEqual(try Data(contentsOf: file), old)
        settings.setMuted("bundle:a", false)
        settings.setMuted("bundle:b", true)
        try settings.save(at: file)
        try Data("invalid".utf8).write(to: muted)
        XCTAssertEqual(try MicrophoneStore.load(at: file), settings)
        try old.write(to: file)
        XCTAssertThrowsError(try MicrophoneStore.load(at: file))
        try Data(#"{"devices":[]}"#.utf8).write(to: file)
        XCTAssertThrowsError(try MicrophoneStore.load(at: file))
    }

    private func isolatedLedgerStorage() throws -> UserDefaults {
        let suite = "shenglin-ledger-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testReadingActiveCountDoesNotEditStoredRevisions() throws {
        let saved = Data(#"{"manualTakeover":true,"records":{"idle":{"revision":1},"old":{"revision":2,"validUntil":10},"new":{"revision":18446744073709551615,"validUntil":30}}}"#.utf8)
        let defaults = try isolatedLedgerStorage()
        defaults.set(saved, forKey: "peerDemandLedgerV3")
        let ledger = PeerDemandLedger(defaults)
        let times: [Int64] = [.min, 9, 10, 11, 29, 30, .max]
        XCTAssertEqual(times.map(ledger.activeCount), [2, 2, 1, 1, 1, 0, 0])
        XCTAssertEqual(ledger.snapshot.records["new"]?.revision, UInt64.max)
        XCTAssertEqual(ledger.snapshot, try JSONDecoder().decode(LedgerSnapshot.self, from: saved))
        XCTAssertTrue(ledger.manualTakeover)
    }

    func testStoredPeerDemandsSavePartialExpiryAndManualTakeover() throws {
        let defaults = try isolatedLedgerStorage()
        let store = "peerDemandLedgerV3"
        let saved = Data(#"{"manualTakeover":false,"records":{"near":{"revision":1,"validUntil":110},"direct":{"revision":2,"validUntil":120}}}"#.utf8)
        defaults.set(saved, forKey: store)
        let ledger = PeerDemandLedger(defaults)
        XCTAssertEqual(ledger.activeCount(at: 100), 2)
        _ = ledger.expire(at: 101)
        XCTAssertEqual(defaults.data(forKey: store), saved)
        ledger.takeOver(at: 102)
        XCTAssertEqual(ledger.expire(at: 110), .updated)
        let reopened = PeerDemandLedger(defaults).snapshot
        XCTAssertNil(reopened.records["near"]?.validUntil)
        XCTAssertEqual(reopened.records["near"]?.revision, 1)
        XCTAssertEqual(reopened.records["direct"]?.validUntil, 120)
        XCTAssertTrue(reopened.manualTakeover)
        XCTAssertEqual(ledger.stopResponding(to: "direct", at: 111), .ended(manual: true))
        XCTAssertEqual(PeerDemandLedger(defaults).snapshot, ledger.snapshot)
        XCTAssertFalse(ledger.manualTakeover)
    }

    func testRustAdapterPreservesValueCopiesAndStoredLedgerShape() throws {
        let key = Data(repeating: 7, count: 32)
        let original = PeerDemandLedger()
        _ = original.accept(PeerQuietUpdate(origin: "initiator", revision: UInt64.max,
            quiet: true, validUntil: 120, key: key), from: "peer", expectedOrigin: "initiator", key: key, at: 100)
        let copy = DemandLedger()
        copy.loadSnapshot(snapshot: original.snapshot)
        _ = copy.stopResponding(source: nil, now: 101)
        XCTAssertEqual(original.activeCount(at: 101), 1)
        XCTAssertEqual(copy.activeCount(now: 101), 0)
        let encoded = try JSONEncoder().encode(original.snapshot)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["records", "manualTakeover"])
        let restored = try JSONDecoder().decode(LedgerSnapshot.self, from: encoded)
        XCTAssertEqual(restored.records["peer"]?.revision, UInt64.max)
        let update = PeerQuietUpdate(origin: "initiator", revision: UInt64.max,
            quiet: true, validUntil: 120, key: key)
        let decoded = try PeerQuietUpdate(wire: update.wire)
        XCTAssertEqual(decoded.revision, UInt64.max)
        XCTAssertTrue(decoded.valid(key: key, expectedOrigin: "initiator", now: 100))
        var gate = SpaceGate()
        XCTAssertTrue(gate.allows(.nearbyOrWiFi, ble: true, wifi: false, at: 100))
        var gateCopy = gate
        gateCopy.reset()
        XCTAssertTrue(gate.allows(.nearbyOrWiFi, ble: false, wifi: false, at: 101))
        XCTAssertFalse(gateCopy.allows(.nearbyOrWiFi, ble: false, wifi: false, at: 101))
    }

}

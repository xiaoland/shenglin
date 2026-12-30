import Foundation
import Network
import XCTest
@testable import ShenglinCore

final class DirectAudioTests: XCTestCase {
    func testSharedInputsFollowRoutesUntilCustomized() throws {
        let name = "inputs-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let all = SharedInputs(defaults: defaults)
        XCTAssertTrue(all.allows("hotplug"))
        defaults.set("usb", forKey: "sharedInputUID")
        XCTAssertEqual(SharedInputs(defaults: defaults).ids, ["usb"])
        let two = all.toggling("front", available: ["front", "back", "usb"])
        two.save(to: defaults)
        XCTAssertEqual(SharedInputs(defaults: defaults).ids, ["back", "usb"])
        XCTAssertFalse(two.allows("hotplug"))
        XCTAssertFalse(two.allows("front"))
        SharedInputs([]).save(to: defaults)
        XCTAssertFalse(SharedInputs(defaults: defaults).allows("usb"))
        all.save(to: defaults)
        XCTAssertNil(SharedInputs(defaults: defaults).ids)
    }

    func testAddressAndPorts() throws {
        for name in ["100.64.0.3", "192.168.1.42", "speaker", "speaker.example.net", "2001:db8::9"] {
            XCTAssertEqual(try DirectAudioAddress(host: name).host, name)
        }
        XCTAssertEqual(try DirectAudioAddress(host: " [2001:db8::9] ").host, "2001:db8::9")
        for name in ["", "999.1.2.3", "https://audio", "audio.test:23", "a..b", "a b", "user@host", "a/b"] {
            XCTAssertThrowsError(try DirectAudioAddress(host: name))
        }
        XCTAssertThrowsError(try DirectAudioAddress(host: "audio", microphonePort: 0))
        XCTAssertThrowsError(try DirectAudioAddress(host: "audio", speakerPort: 42470))
    }

    private func exchange(kind: PeerAudioKind, host: String = "127.0.0.1", wrongKey: Bool = false, allowed: Bool = true,
                          server: @escaping (PeerAudioConnection) throws -> Void,
                          client: (PairedPeer) throws -> Void) throws {
        let key = Data(repeating: 0x57, count: 32)
        var remote = try PairedPeer(key: key, name: "Studio", platform: .android, localRole: .responder)
        if allowed { remote.directAudioPort = 42470 }
        let receiver = remote
        var peer = try PairedPeer(key: wrongKey ? Data(repeating: 0x99, count: 32) : key,
                                  name: "iPad", platform: .ipad, localRole: .initiator)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { candidate in
            let wire = PeerAudioConnection(kind: kind)
            defer { wire.cancel(); done.signal() }
            do {
                try wire.accept(candidate, peer: receiver, direct: true)
                if wrongKey || !allowed { XCTFail("未授权的直连完成认证"); return }
                try server(wire)
            } catch {
                if wrongKey { XCTAssertEqual(error.localizedDescription, L("%@ authentication failed", kind.label)) }
                else if allowed { XCTFail(error.localizedDescription) }
            }
        }
        listener.start(queue: .global())
        XCTAssertEqual(ready.wait(timeout: .now() + 3), .success)
        let port = try XCTUnwrap(listener.port?.rawValue)
        peer.audioAddress = try DirectAudioAddress(host: host,
            microphonePort: kind == .microphone ? port : 1, speakerPort: kind == .speaker ? port : 1)
        try client(peer)
        XCTAssertEqual(done.wait(timeout: .now() + 4), .success)
    }

    func testMicrophoneListAndStreamWithoutBonjour() throws {
        try exchange(kind: .microphone) { wire in
            let request = try wire.response([String:String].self)
            XCTAssertEqual(request["operation"], "list")
            try wire.respond(["sources": [PeerMicrophone(id: "ipad.builtin", name: "iPad", sampleRate: 48000, channels: 1)]])
        } client: { peer in
            XCTAssertEqual(try MicrophoneProtocol.sources(peer: peer).first?.id, "ipad.builtin")
        }
        let samples = Data([2]) + Data(repeating: 23, count: 3840)
        try exchange(kind: .microphone) { wire in
            let request = try wire.response([String:String].self)
            XCTAssertEqual(request, ["operation": "stream", "sourceID": "ipad.builtin"])
            try wire.send(samples)
        } client: { peer in
            let wire = PeerAudioConnection()
            defer { wire.cancel() }
            try wire.connect(peer: peer)
            try wire.request(.stream(source: "ipad.builtin"))
            XCTAssertEqual(try wire.next(), samples)
        }
    }

    func testAudioReadTimeoutCancelsOnlyThatWire() throws {
        let closed = DispatchSemaphore(value: 0)
        try exchange(kind: .microphone) { _ in
            XCTAssertEqual(closed.wait(timeout: .now() + 2), .success)
        } client: { peer in
            defer { closed.signal() }
            let wire = PeerAudioConnection()
            try wire.connect(peer: peer)
            XCTAssertThrowsError(try wire.next(timeout: 0.05)) {
                XCTAssertEqual($0.localizedDescription, L("Audio receive timed out"))
            }
            XCTAssertThrowsError(try wire.next()) {
                XCTAssertEqual($0.localizedDescription, L("Audio connection closed"))
            }
            XCTAssertThrowsError(try wire.connect(peer: peer)) {
                XCTAssertEqual($0.localizedDescription, L("Audio connection closed"))
            }
        }
    }

    func testSpeakerProbeAndRejectedKey() throws {
        try exchange(kind: .speaker) { wire in
            let request = try wire.response([String:String].self)
            XCTAssertEqual(request, ["operation": "probe"])
            try wire.respond(["available": true])
        } client: { peer in
            XCTAssertFalse(try PeerAudioConnection(kind: .speaker).probe(peer: peer).volume)
        }
        for kind in [PeerAudioKind.microphone, .speaker] {
            try exchange(kind: kind, wrongKey: true) { _ in XCTFail() } client: { peer in
                XCTAssertThrowsError(try PeerAudioConnection(kind: kind).probe(peer: peer))
            }
        }
    }

    func testSpeakerProbeOffersOnlyAuthenticatedReturnTickets() throws {
        let tickets = [SpeakerInvitation(port: 51333), SpeakerInvitation(port: 51333)]
        try exchange(kind: .speaker) { wire in
            let request = try wire.readRequest()
            XCTAssertEqual(request.operation, .probe)
            XCTAssertEqual(SpeakerInvitation.slots.compactMap { SpeakerInvitation(request: request.fields, slot: $0) }, tickets)
            try wire.respond(["available": true, "volume": true])
        } client: { peer in
            XCTAssertTrue(try PeerAudioConnection(kind: .speaker).probe(peer: peer, invitations: tickets).volume)
        }
    }

    func testIPv6AndDirectPermission() throws {
        try exchange(kind: .microphone, host: "[::1]") { wire in
            let request = try wire.response([String:String].self)
            XCTAssertEqual(request["operation"], "probe")
            try wire.respond(["available": true])
        } client: { peer in
            try PeerAudioConnection().probe(peer: peer)
        }
        try exchange(kind: .microphone, allowed: false) { _ in XCTFail() } client: { peer in
            XCTAssertThrowsError(try PeerAudioConnection().probe(peer: peer))
        }
    }

    func testSpeakerVolumeStartsAtReceiverLevelAndIgnoresStaleReceipts() throws {
        typealias Controls = SpeakerVolumeSync.Controls
        let start = try XCTUnwrap(SpeakerLevel(0.25))
        let edit = try XCTUnwrap(SpeakerLevel(0.125))
        let zero = try XCTUnwrap(SpeakerLevel(0))
        var hardware = Controls(level: try XCTUnwrap(SpeakerLevel(1)), muted: false)
        let sync = SpeakerVolumeSync(initial: start, read: { hardware }, write: { hardware = $0; return hardware })
        XCTAssertEqual(hardware, Controls(level: start, muted: false))
        XCTAssertNil(sync.change(for: 1))
        hardware = Controls(level: edit, muted: false)
        sync.receive(start, for: 1)
        XCTAssertEqual(sync.change(for: 2), edit)
        sync.receive(start, for: 1)
        XCTAssertEqual(hardware.level, edit)
        sync.receive(edit, for: 2)
        hardware = Controls(level: edit, muted: true)
        XCTAssertEqual(sync.change(for: 3), zero)
        sync.receive(zero, for: 3)
        XCTAssertEqual(hardware, Controls(level: edit, muted: true))
        hardware = Controls(level: edit, muted: false)
        XCTAssertEqual(sync.change(for: 4), edit)
        sync.receive(zero, for: 3)
        XCTAssertEqual(hardware.level, edit)
        sync.receive(start, for: 4)
        XCTAssertEqual(hardware.level, start)
        XCTAssertNil(sync.change(for: 5))
        hardware = Controls(level: start, muted: true)
        XCTAssertEqual(sync.change(for: 6), zero)
        sync.receive(edit, for: 6)
        XCTAssertEqual(hardware, Controls(level: edit, muted: false))
        XCTAssertNil(sync.change(for: 7))
    }

    func testExistingMacMuteDoesNotSilenceOtherMediaOnTheReceiver() throws {
        typealias Controls = SpeakerVolumeSync.Controls
        let start = try XCTUnwrap(SpeakerLevel(0.125))
        let edit = try XCTUnwrap(SpeakerLevel(0.1875))
        var hardware = Controls(level: edit, muted: true)
        let sync = SpeakerVolumeSync(initial: start, read: { hardware }, write: { hardware = $0; return hardware })
        XCTAssertTrue(sync.muted)
        XCTAssertEqual(hardware, Controls(level: start, muted: true))
        XCTAssertNil(sync.change(for: 1))
        hardware = Controls(level: edit, muted: true)
        XCTAssertEqual(sync.change(for: 2), edit)
        sync.receive(start, for: 2)
        XCTAssertEqual(hardware, Controls(level: start, muted: true))
        hardware = Controls(level: start, muted: false)
        XCTAssertNil(sync.change(for: 3))
        XCTAssertFalse(sync.muted)
        hardware = Controls(level: start, muted: true)
        XCTAssertEqual(sync.change(for: 4)?.value, 0)
        sync.receive(SpeakerLevel(0)!, for: 4)
        hardware = Controls(level: start, muted: false)
        XCTAssertEqual(sync.change(for: 5), start)
    }

    func testSpeakerVolumeFrameValidationAndFeedback() throws {
        XCTAssertNil(SpeakerLevel(.nan))
        XCTAssertNil(SpeakerLevel(1.1))
        XCTAssertThrowsError(try SpeakerProtocol.volumeCommand(from: Data([4, 0])))
        XCTAssertThrowsError(try SpeakerProtocol.volumeCommand(from: Data([4, 0x27, 0x11])))
        XCTAssertThrowsError(try SpeakerProtocol.volumeCommand(from: Data([4, 0, 0, 0])))
        XCTAssertNil(try SpeakerProtocol.volumeCommand(from: Data([2, 1, 0])))
        XCTAssertEqual(try SpeakerProtocol.volumeCommand(from: Data([4, 0x27, 0x10]))?.scalar, 1)
        XCTAssertEqual(SpeakerProtocol.receipt(level: nil), Data([3]))
        let initial = try XCTUnwrap(SpeakerLevel(0.125))
        let edited = try XCTUnwrap(SpeakerLevel(0.1875))
        try exchange(kind: .speaker) { wire in
            let request = try wire.readRequest()
            XCTAssertEqual(request.operation, .play)
            XCTAssertEqual(request.fields["volume"], "1")
            XCTAssertNil(request.fields["codec"])
            try wire.respond(SpeakerProtocol.Ready(level: initial))
            for batch in 1...6 {
                if batch == 4 { XCTAssertEqual(try SpeakerProtocol.volumeCommand(from: wire.next()), edited) }
                for _ in 0..<4 { _ = try PeerAudioKind.speaker.pcm(from: wire.next()) }
                if batch < 4 { try wire.send(SpeakerProtocol.receipt(level: initial)) }
            }
            try wire.send(SpeakerProtocol.receipt(level: edited))
            for _ in 0..<4 { _ = try PeerAudioKind.speaker.pcm(from: wire.next()) }
            try wire.respond(["error": "结束"])
        } client: { peer in
            let wire = PeerAudioConnection(kind: .speaker)
            defer { wire.cancel() }
            try wire.connect(peer: peer)
            try wire.request(.play, volume: true)
            let ready = try wire.response(SpeakerProtocol.Ready.self)
            XCTAssertTrue(ready.ready)
            XCTAssertNil(ready.codec)
            XCTAssertEqual(ready.volume, initial.value)
            var hardware: SpeakerVolumeSync.Controls?
            let sync = SpeakerVolumeSync(initial: initial, read: { hardware }, write: { hardware = $0; return hardware })
            let buffer = AudioPacketBuffer(packetBytes: SpeakerProtocol.packetBytes)
            XCTAssertThrowsError(try SpeakerProtocol.play(over: wire, packets: buffer, volume: sync) {
                hardware = .init(level: edited, muted: false)
            }) { XCTAssertTrue($0.localizedDescription.contains("结束"), $0.localizedDescription) }
            XCTAssertEqual(hardware?.level, edited)
        }
    }

    func testSpeakerCanSendBeyondOneRoundTripWithDelayedReceipts() throws {
        try exchange(kind: .speaker) { wire in
            for _ in 0..<12 {
                let pcm = try PeerAudioKind.speaker.pcm(from: wire.next())
                XCTAssertEqual(pcm.count, SpeakerProtocol.packetBytes)
            }
            try wire.send(SpeakerProtocol.acknowledgement)
            for _ in 0..<4 { _ = try wire.next() }
            try wire.respond(["error": "已撤权"])
        } client: { peer in
            let wire = PeerAudioConnection(kind: .speaker)
            defer { wire.cancel() }
            try wire.connect(peer: peer)
            var acknowledged = false
            let buffer = AudioPacketBuffer(packetBytes: SpeakerProtocol.packetBytes)
            XCTAssertThrowsError(try SpeakerProtocol.play(over: wire, packets: buffer) { acknowledged = true }) {
                XCTAssertTrue($0.localizedDescription.contains("已撤权"), $0.localizedDescription)
            }
            XCTAssertTrue(acknowledged)
        }
    }

    func testDirectOpusConfirmsIdleOutputBeforeFillingTheMediaWindow() throws {
        try exchange(kind: .speaker) { wire in
            let request = try wire.readRequest()
            XCTAssertEqual(request.operation, .play)
            XCTAssertEqual(request.fields["codec"], "opus")
            try wire.respond(SpeakerProtocol.Ready(level: nil, opus: true))
            for _ in 0..<SpeakerProtocol.acknowledgementInterval { XCTAssertEqual(try wire.next().first, 5) }
            try wire.send(SpeakerProtocol.acknowledgement)
        } client: { peer in
            let wire = PeerAudioConnection(kind: .speaker)
            defer { wire.cancel() }
            try wire.connect(peer: peer, waitingForWake: true)
            let encoder = try XCTUnwrap(SpeakerOpusEncoder())
            try wire.request(.play, opus: true)
            XCTAssertEqual(try wire.response(SpeakerProtocol.Ready.self).codec, "opus")
            let buffer = AudioPacketBuffer(packetBytes: SpeakerProtocol.packetBytes)
            var acknowledged = false
            XCTAssertThrowsError(try SpeakerProtocol.play(over: wire, packets: buffer,
                                                          encoder: encoder, timing: .directOpus) {
                acknowledged = true
                buffer.close()
            })
            XCTAssertTrue(acknowledged)
        }
    }

    func testDirectOpusKeepsSendingThroughLateReceiptsAndPreservesVolumeEdits() throws {
        let initial = try XCTUnwrap(SpeakerLevel(0.25))
        let edit = try XCTUnwrap(SpeakerLevel(0.125))
        let window = SpeakerProtocol.Timing.directOpus.window
        try exchange(kind: .speaker) { wire in
            let decoder = try XCTUnwrap(SpeakerOpusDecoder())
            // Hold every receipt until the full direct window has arrived.
            for batch in 1...(2 * window) {
                if batch == window + 1 {
                    XCTAssertEqual(try SpeakerProtocol.volumeCommand(from: wire.next()), edit)
                }
                for _ in 0..<SpeakerProtocol.acknowledgementInterval {
                    let decoded = try decoder.decode(wire.next())
                    XCTAssertGreaterThan(decoded.frameLength, 0)
                }
                if batch >= window && batch < 2 * window {
                    try wire.send(SpeakerProtocol.receipt(level: initial))
                }
            }
            try wire.respond(["error": "结束"])
        } client: { peer in
            let wire = PeerAudioConnection(kind: .speaker)
            defer { wire.cancel() }
            try wire.connect(peer: peer)
            let encoder = try XCTUnwrap(SpeakerOpusEncoder())
            let buffer = AudioPacketBuffer(packetBytes: SpeakerProtocol.packetBytes)
            buffer.append(Data(count: SpeakerProtocol.packetBytes))
            var hardware: SpeakerVolumeSync.Controls?
            let sync = SpeakerVolumeSync(initial: initial, read: { hardware }, write: { hardware = $0; return hardware })
            XCTAssertThrowsError(try SpeakerProtocol.play(over: wire, packets: buffer, volume: sync,
                                                          encoder: encoder, timing: .directOpus) {
                hardware = .init(level: edit, muted: false)
            }) { XCTAssertTrue($0.localizedDescription.contains("结束"), $0.localizedDescription) }
            XCTAssertEqual(hardware?.level, edit)
        }
    }
}

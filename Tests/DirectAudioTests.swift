import Foundation
import Network
import XCTest
@testable import ShenglinCore

final class DirectAudioTests: XCTestCase {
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
        var remote = try PairedPeer(key: key, name: "Mac", platform: .mac, localRole: .responder)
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
            } catch { if allowed && !wrongKey { XCTFail(error.localizedDescription) } }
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
            let request = try JSONDecoder().decode([String:String].self, from: wire.response())
            XCTAssertEqual(request["operation"], "list")
            try wire.respond(["sources": [["id": "ipad.builtin", "name": "iPad", "sampleRate": 48000, "channels": 1]]])
        } client: { peer in
            XCTAssertEqual(try MicrophoneProtocol.sources(peer: peer).first?.id, "ipad.builtin")
        }
        let samples = Data([2]) + Data(repeating: 23, count: 3840)
        try exchange(kind: .microphone) { wire in
            let request = try JSONDecoder().decode([String:String].self, from: wire.response())
            XCTAssertEqual(request, ["operation": "stream", "sourceID": "ipad.builtin"])
            try wire.send(samples)
        } client: { peer in
            let wire = PeerAudioConnection()
            defer { wire.cancel() }
            try wire.connect(peer: peer)
            try wire.request(["operation": "stream", "sourceID": "ipad.builtin"])
            XCTAssertEqual(try wire.next(), samples)
        }
    }

    func testSpeakerProbeAndRejectedKey() throws {
        try exchange(kind: .speaker) { wire in
            let request = try JSONDecoder().decode([String:String].self, from: wire.response())
            XCTAssertEqual(request, ["operation": "probe"])
            try wire.respond(["available": true])
        } client: { peer in
            try PeerAudioConnection(kind: .speaker).probe(peer: peer)
        }
        try exchange(kind: .speaker, wrongKey: true) { _ in XCTFail() } client: { peer in
            XCTAssertThrowsError(try PeerAudioConnection(kind: .speaker).probe(peer: peer))
        }
    }

    func testSpeakerProbeOffersOnlyAuthenticatedReturnTickets() throws {
        let tickets = [SpeakerInvitation(port: 51333), SpeakerInvitation(port: 51333)]
        try exchange(kind: .speaker) { wire in
            let request = try JSONDecoder().decode([String: String].self, from: wire.response())
            XCTAssertEqual(request["operation"], "probe")
            XCTAssertEqual(SpeakerInvitation.slots.compactMap { SpeakerInvitation(request: request, slot: $0) }, tickets)
            try wire.respond(["available": true])
        } client: { peer in
            try PeerAudioConnection(kind: .speaker).probe(peer: peer, invitations: tickets)
        }
    }

    func testIPv6AndDirectPermission() throws {
        try exchange(kind: .microphone, host: "[::1]") { wire in
            let request = try JSONDecoder().decode([String:String].self, from: wire.response())
            XCTAssertEqual(request["operation"], "probe")
            try wire.respond(["available": true])
        } client: { peer in
            try PeerAudioConnection().probe(peer: peer)
        }
        try exchange(kind: .microphone, allowed: false) { _ in XCTFail() } client: { peer in
            XCTAssertThrowsError(try PeerAudioConnection().probe(peer: peer))
        }
    }

    func testSpeakerCanSendBeyondOneRoundTripWithDelayedReceipts() throws {
        try exchange(kind: .speaker) { wire in
            for _ in 0..<12 {
                let pcm = try SpeakerProtocol.pcm(from: wire.next())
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
}

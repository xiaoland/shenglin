import Foundation
import Network
import XCTest
@testable import ShenglinCore

final class SpeakerInvitationTests: XCTestCase {
    func testReceiverUsesSocketAddressAndRequiresAValidTicket() throws {
        let ticket = SpeakerInvitation(port: 51999)
        let request = ["invitePort": "51999", "inviteID": ticket.id.uuidString, "host": "example.org"]
        XCTAssertEqual(SpeakerInvitation(request: request), ticket)
        let reserve = SpeakerInvitation(port: ticket.port)
        let fields = SpeakerInvitation.fields([ticket, reserve])
        XCTAssertEqual(SpeakerInvitation.slots.compactMap { SpeakerInvitation(request: fields, slot: $0) },
                       [ticket, reserve])
        XCTAssertNil(SpeakerInvitation(request: ["invitePort": "51999"]))
        XCTAssertNil(SpeakerInvitation(request: ["invitePort": "80", "inviteID": ticket.id.uuidString]))
        XCTAssertNil(SpeakerInvitation(request: ["invitePort": "51999", "inviteID": "not-a-uuid"]))
        XCTAssertEqual(ticket.url(from: .hostPort(host: "192.168.1.2", port: 1024))?.host, "192.168.1.2")
        XCTAssertEqual(ticket.url(from: .hostPort(host: "2001:db8::1", port: 1024))?.port, 51999)
        XCTAssertNil(ticket.url(from: .hostPort(host: "example.org", port: 1024)))
    }

    @MainActor private func until(line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for invitation state", line: line)
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor func testOnlyLiveRequestsPublishAndSelectionConsumesOneInvitation() async throws {
        let server = SpeakerInvitationServer()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        server.update(peers: ["pad"])
        try await until { server.invitations(for: "pad").first != nil }
        XCTAssertNil(server.invitations(for: "other").first)
        let issued = server.invitations(for: "pad")
        XCTAssertEqual(issued.count, 2)
        let first = try XCTUnwrap(issued.first)
        let url = try XCTUnwrap(first.url(from: .hostPort(host: "127.0.0.1", port: 1234)))
        XCTAssertFalse(server.isWaiting("pad"))
        let task = Task { try await session.data(from: url) }
        try await until { server.isWaiting("pad") }
        XCTAssertFalse(server.invite("other"))
        XCTAssertTrue(server.invite("pad"))
        XCTAssertFalse(server.invite("pad"))
        let (body, response) = try await task.value
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(Data(body.drop(while: { $0 == 32 })), first.body)
        XCTAssertFalse(server.isWaiting("pad"))
        XCTAssertNotEqual(server.invitations(for: "pad").first, first)
        XCTAssertEqual(server.invitations(for: "pad").last, issued.last)
        do {
            _ = try await session.data(from: url)
            XCTFail("Used ticket was accepted")
        } catch { XCTAssertFalse(server.isWaiting("pad")) }
        let next = try XCTUnwrap(server.invitations(for: "pad").first?.url(from: .hostPort(host: "127.0.0.1", port: 1234)))
        let pending = session.dataTask(with: next)
        pending.resume()
        try await until { server.isWaiting("pad") }
        pending.cancel()
        try await until { !server.isWaiting("pad") }
        let third = session.dataTask(with: next)
        third.resume()
        try await until { server.isWaiting("pad") }
        server.update(peers: [])
        XCTAssertFalse(server.invite("pad"))
        XCTAssertFalse(server.isWaiting("pad"))
        XCTAssertNil(server.invitations(for: "pad").first)
    }

    @MainActor func testSwitchingOutputsDoesNotConsumeTheNextInvitation() async throws {
        let server = SpeakerInvitationServer()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        server.update(peers: ["pad", "other"])
        try await until { server.invitations(for: "pad").count == 2 }
        let first = server.invitations(for: "pad")
        let requests = try first.map { ticket in
            session.dataTask(with: try XCTUnwrap(ticket.url(from: .hostPort(host: "127.0.0.1", port: 1234))))
        }
        for request in requests {
            request.resume()
            try await until { request.countOfBytesReceived > 0 }
        }
        XCTAssertTrue(server.invite("pad"))
        XCTAssertTrue(server.isWaiting("pad"))
        XCTAssertFalse(server.isWaiting("other"))
        XCTAssertTrue(server.invite("pad"))
        XCTAssertFalse(server.isWaiting("pad"))
        XCTAssertTrue(Set(server.invitations(for: "pad").map(\.id)).isDisjoint(with: first.map(\.id)))
    }
}

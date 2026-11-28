import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import AutolithBridge

final class BackendPoolTests: XCTestCase {
    func testSendsNoSecondRequestWhileTheFirstIsUnanswered() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let blocked = expectation(description: "world is answering the catalog")
        let done = expectation(description: "both callers finished")
        done.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var early = false
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "catalog")
            blocked.fulfill()
            _ = release.wait(timeout: .now() + 5)
            var pending = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            early = poll(&pending, 1, 0) > 0
            try server.reply(socket, ["models": [], "completions": []])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "tell")
            try server.reply(socket, ["ok": true])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        DispatchQueue.global().async {
            defer { done.fulfill() }
            do { _ = try pool.call(Data(#"{"operation":"catalog"}"#.utf8)) } catch { XCTFail("Catalog failed: \(error)") }
        }
        wait(for: [blocked], timeout: 3)
        DispatchQueue.global().async {
            defer { done.fulfill() }
            started.signal()
            do { _ = try pool.call(Data(#"{"operation":"tell","id":"s","message":"hello"}"#.utf8)) } catch { XCTFail("Tell failed: \(error)") }
        }
        started.wait()
        // Give the second caller time to reach the wire if the pool failed to hold it back.
        Thread.sleep(forTimeInterval: 0.2)
        release.signal()
        wait(for: [done], timeout: 3)
        XCTAssertFalse(early, "the second request was sent before the first reply")
    }

    func testServesTheListSnapshotWhileTheConnectionIsBusy() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let blocked = expectation(description: "world is answering the catalog")
        let done = expectation(description: "catalog finished")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "list")
            try server.reply(socket, ["sessions": [["id": "a"]]])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "catalog")
            blocked.fulfill()
            _ = release.wait(timeout: .now() + 5)
            try server.reply(socket, ["models": [], "completions": []])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        _ = try pool.call(Data(#"{"operation":"list"}"#.utf8))
        DispatchQueue.global().async {
            defer { done.fulfill() }
            do { _ = try pool.call(Data(#"{"operation":"catalog"}"#.utf8)) } catch { XCTFail("Catalog failed: \(error)") }
        }
        wait(for: [blocked], timeout: 3)
        let cached = try JSONSerialization.jsonObject(with: pool.call(Data(#"{"operation":"list"}"#.utf8),
                                                                     deadline: .now() + 0.5)) as? [String: Any]
        XCTAssertEqual((cached?["sessions"] as? [[String: String]])?.first?["id"], "a")
        release.signal()
        wait(for: [done], timeout: 3)
    }

    func testRejectsARequestWhoseFormExceedsTheSourceLimitWithoutSending() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        // Under the JSON request limit, but quotes double twice: once in JSON, once in Lisp.
        let message = String(repeating: "\"", count: 100_000)
        XCTAssertThrowsError(try pool.call(JSONSerialization.data(withJSONObject: ["operation": "tell", "id": "s", "message": message]))) { error in
            XCTAssertTrue(error.localizedDescription.contains("It was not sent."), error.localizedDescription)
        }
        var pending = pollfd(fd: server.listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pending, 1, 100), 0, "the bridge must not connect for a rejected request")
    }

    func testRoutesJSONWithoutReaderInjectionAndReusesConnection() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "requests")
        let message = "\") (error \"injected\") ;\nλ\\"
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "identity")
            try server.reply(socket, ["id": "world-1"])
            let request = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(request["operation"] as? String, "tell")
            XCTAssertEqual(request["message"] as? String, message)
            try server.reply(socket, ["ok": true])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "list")
            try server.reply(socket, ["sessions": [["id": "a"], ["id": "s"]]])
            let stop = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(stop["operation"] as? String, "stop-idle")
            XCTAssertEqual(stop["id"] as? String, "s")
            try server.reply(socket, ["ok": true])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        try pool.checkConnection()
        _ = try pool.call(JSONSerialization.data(withJSONObject: ["operation": "tell", "id": "s", "message": message]))
        let reply = try JSONSerialization.jsonObject(with: pool.call(Data(#"{"operation":"list"}"#.utf8))) as? [String: Any]
        XCTAssertEqual((reply?["sessions"] as? [[String: String]])?.map { $0["id"] }, ["a", "s"])
        // The fixture serves no additional list request: this must reuse the list snapshot.
        let cached = try JSONSerialization.jsonObject(with: pool.call(Data(#"{"operation":"list"}"#.utf8))) as? [String: Any]
        XCTAssertEqual((cached?["sessions"] as? [[String: String]])?.map { $0["id"] }, ["a", "s"])
        _ = try pool.call(Data(#"{"operation":"stop-idle","id":"s"}"#.utf8))
        wait(for: [complete], timeout: 5)
    }

    func testCheckConnectionRequiresWorldIdentity() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "identity requested")
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            _ = try server.receive(socket)
            try server.reply(socket, ["error": "no world"])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        XCTAssertThrowsError(try pool.checkConnection())
        wait(for: [complete], timeout: 5)
    }

    func testFollowsTranscriptPagesFromTheCursor() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "pages served")
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            var request = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(request["after"] as? Int, 5)
            try server.reply(socket, ["events": [["id": "6"], ["id": "7"]], "more": true, "replaceEvents": false])
            request = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(request["operation"] as? String, "transcript")
            XCTAssertEqual(request["after"] as? Int, 7)
            try server.reply(socket, ["events": [["id": "8"]], "more": false, "replaceEvents": false])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        let data = try pool.call(Data(#"{"operation":"transcript","id":"s","after":5}"#.utf8))
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual((reply?["events"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["6", "7", "8"])
        XCTAssertEqual(reply?["replaceEvents"] as? Bool, false)
        XCTAssertNil(reply?["more"])
        wait(for: [complete], timeout: 5)
    }

    func testRejectsArbitraryOperationsBeforeConnecting() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        for operation in ["evaluate", "identity", "rpc-handshake"] {
            XCTAssertThrowsError(try pool.call(JSONSerialization.data(withJSONObject: ["operation": operation])))
        }
    }

    func testStartsAStoppedWorldAndRetriesTheRequest() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "tell")
            try server.reply(socket, ["ok": true])
        }
        // The world is stopped: its socket is gone until the start hook brings it back.
        let parked = server.path + ".parked"
        XCTAssertEqual(rename(server.path, parked), 0)
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        var starts = 0
        pool.startUnavailableWorld = { _ in
            starts += 1
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { _ = rename(parked, server.path) }
        }
        let reply = try pool.call(Data(#"{"operation":"tell","id":"s","message":"hello"}"#.utf8),
                                  deadline: .now() + 5)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: reply) as? [String: Bool], ["ok": true])
        XCTAssertEqual(starts, 1)
    }

    func testReportsAStoppedWorldWithoutAStartHook() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        XCTAssertEqual(unlink(server.path), 0)
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        XCTAssertThrowsError(try pool.call(Data(#"{"operation":"catalog"}"#.utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "The Autolith world server is not running.")
        }
    }
}

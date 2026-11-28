import XCTest
import Foundation
@testable import AutolithBridge

final class BackendPoolTests: XCTestCase {
    func testSerializesRequestsOnTheWorldConnection() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let blocked = expectation(description: "world is listing")
        let listed = expectation(description: "list completed")
        let sent = expectation(description: "tell completed after list")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let order = NSLock()
        var completed: [String] = []
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "list")
            blocked.fulfill()
            _ = release.wait(timeout: .now() + 5)
            try server.reply(socket, ["sessions": []])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "tell")
            try server.reply(socket, ["ok": true])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        DispatchQueue.global().async {
            defer { listed.fulfill() }
            do { _ = try pool.call(Data(#"{"operation":"list"}"#.utf8)); order.lock(); completed.append("list"); order.unlock() }
            catch { XCTFail("List failed: \(error)") }
        }
        wait(for: [blocked], timeout: 3)
        DispatchQueue.global().async {
            defer { sent.fulfill() }
            do { _ = try pool.call(Data(#"{"operation":"tell","id":"s","message":"hello"}"#.utf8)); order.lock(); completed.append("tell"); order.unlock() }
            catch { XCTFail("Tell failed: \(error)") }
        }
        Thread.sleep(forTimeInterval: 0.2)
        release.signal()
        wait(for: [listed, sent], timeout: 3)
        XCTAssertEqual(completed, ["list", "tell"])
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
}

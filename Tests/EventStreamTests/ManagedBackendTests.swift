import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import BridgeCore
@testable import AutolithBridge

final class ManagedBackendTests: XCTestCase {
    private static let unavailable = ManagementUnavailable(errorDescription: "fixture: no world")

    private func directory() throws -> URL {
        #if canImport(Darwin)
        let root = URL(fileURLWithPath: "/tmp")
        #else
        let root = FileManager.default.temporaryDirectory
        #endif
        let result = root.appendingPathComponent("mb-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: result) }
        return result
    }

    /// A world-mode environment rooted in `directory`, with a fake `autolith` that records its arguments.
    private func worldEnvironment(in directory: URL, exitStatus: Int = 0, body: String = "") throws -> [String: String] {
        let executable = directory.appendingPathComponent("autolith")
        let script = """
        #!\(try fixtureShellPath())
        printf 'arg=%s\\n' "$@" >> "$FIXTURE_DIRECTORY/launch"
        \(body)
        exit \(exitStatus)
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return ["AUTOLITH_EXECUTABLE": executable.path, "FIXTURE_DIRECTORY": directory.path,
                "XDG_STATE_HOME": directory.appendingPathComponent("s").path,
                "XDG_CONFIG_HOME": directory.appendingPathComponent("c").path,
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""]
    }

    private func launches(in directory: URL) -> [String] {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("launch"), encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    func testDerivesWorldPathsFromXDGDirectories() {
        let explicit = ManagedBackend.worldPaths(in: ["XDG_STATE_HOME": "/x/state", "XDG_CONFIG_HOME": "/x/config", "HOME": "/h"])
        XCTAssertEqual(explicit.socket, "/x/state/autolith/management/repl.sock")
        XCTAssertEqual(explicit.token, "/x/config/autolith/management-repl.token")
        let fallback = ManagedBackend.worldPaths(in: ["XDG_STATE_HOME": "relative", "HOME": "/h"])
        XCTAssertEqual(fallback.socket, "/h/.local/state/autolith/management/repl.sock")
        XCTAssertEqual(fallback.token, "/h/.config/autolith/management-repl.token")
    }

    func testCreatesPrivateWorldTokenAndReusesIt() throws {
        let directory = try directory()
        let environment = try worldEnvironment(in: directory)
        let first = try ManagedBackend(environment: environment)
        XCTAssertTrue(first.usesWorld)
        XCTAssertEqual(first.socketPath, directory.appendingPathComponent("s/autolith/management/repl.sock").path)
        XCTAssertEqual(first.tokenPath, directory.appendingPathComponent("c/autolith/management-repl.token").path)
        let tokenURL = URL(fileURLWithPath: first.tokenPath)
        let original = try Data(contentsOf: tokenURL)
        XCTAssertEqual(original.count, 32)
        let attributes = try FileManager.default.attributesOfItem(atPath: first.tokenPath)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((attributes[.ownerAccountID] as? NSNumber)?.uint32Value, getuid())
        let parentAttributes = try FileManager.default.attributesOfItem(atPath: tokenURL.deletingLastPathComponent().path)
        XCTAssertEqual((parentAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let second = try ManagedBackend(environment: environment)
        XCTAssertEqual(second.tokenPath, first.tokenPath)
        // Boolean comparison prevents XCTest from printing secret bytes on failure.
        XCTAssertTrue(try Data(contentsOf: tokenURL) == original)
        XCTAssertEqual(launches(in: directory), [], "configuration must not start the world")
    }

    func testKeepsTheModeOfAnExistingConfigDirectory() throws {
        let directory = try directory()
        let config = directory.appendingPathComponent("c/autolith")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        let attributes = try FileManager.default.attributesOfItem(atPath: config.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        let token = try FileManager.default.attributesOfItem(atPath: managed.tokenPath)
        XCTAssertEqual((token[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRejectsHalfConfiguredExternalEndpoint() throws {
        for key in ["AUTOLITH_MANAGEMENT_REPL_UNIX_SOCKET", "AUTOLITH_MANAGEMENT_REPL_TOKEN_FILE"] {
            XCTAssertThrowsError(try ManagedBackend(environment: [key: "/tmp/unused"]))
        }
    }

    func testExplicitEndpointConnectsWithoutStartingWorld() throws {
        let directory = try directory()
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "explicit endpoint identified")
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "identity")
            try server.reply(socket, ["id": "world-1"])
        }
        var environment = try worldEnvironment(in: directory)
        environment["AUTOLITH_MANAGEMENT_REPL_UNIX_SOCKET"] = server.path
        environment["AUTOLITH_MANAGEMENT_REPL_TOKEN_FILE"] = server.tokenPath
        let managed = try ManagedBackend(environment: environment)
        XCTAssertFalse(managed.usesWorld)
        XCTAssertEqual(managed.socketPath, server.path)
        XCTAssertEqual(managed.tokenPath, server.tokenPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("c").path))
        try managed.start(timeout: 3)
        wait(for: [complete], timeout: 5)
        XCTAssertEqual(launches(in: directory), [])
    }

    func testReachableWorldIsNotStarted() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        try managed.start(timeout: 3) { _, _ in }
        XCTAssertEqual(launches(in: directory), [])
    }

    func testRunsAutolithStartOnceWhenWorldIsUnreachable() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        var attempts = 0
        try managed.start(timeout: 5) { _, _ in
            attempts += 1
            guard attempts >= 3 else { throw Self.unavailable }
        }
        XCTAssertEqual(launches(in: directory), ["arg=start"])
    }

    func testDoesNotStartWorldWhenTheEndpointRejectsAuthentication() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        XCTAssertThrowsError(try managed.start(timeout: 3) { _, _ in
            throw BridgeError.invalid("Management authentication failed.")
        }) { error in
            XCTAssertEqual(error.localizedDescription, "Management authentication failed.")
        }
        XCTAssertEqual(launches(in: directory), [])
    }

    func testStartsWorldWhenTheSocketIsAbsent() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        XCTAssertThrowsError(try managed.start(timeout: 0.5))
        XCTAssertEqual(launches(in: directory), ["arg=start"])
    }

    func testStartsWorldWhenTheSocketRefusesConnections() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        // A bound socket nobody listens on refuses connections, like one left by a dead world.
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: managed.socketPath).deletingLastPathComponent(),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if canImport(Darwin)
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let socket = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        XCTAssertGreaterThanOrEqual(socket, 0)
        defer { close(socket) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(managed.socketPath.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                #if canImport(Darwin)
                Darwin.bind(socket, address, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Glibc.bind(socket, address, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        XCTAssertEqual(bound, 0)
        chmod(managed.socketPath, 0o600)
        XCTAssertThrowsError(try managed.start(timeout: 0.5))
        XCTAssertEqual(launches(in: directory), ["arg=start"])
    }

    func testReportsFailedAutolithStart() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory, exitStatus: 3))
        XCTAssertThrowsError(try managed.start(timeout: 3) { _, _ in throw Self.unavailable })
        XCTAssertEqual(launches(in: directory), ["arg=start"])
    }

    func testReadinessFailsAtDeadlineAfterStart() throws {
        let directory = try directory()
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory))
        let began = Date()
        XCTAssertThrowsError(try managed.start(timeout: 0.5) { _, _ in throw Self.unavailable })
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        XCTAssertEqual(launches(in: directory), ["arg=start"])
    }

    func testKillsALauncherThatIgnoresTerminationAfterTheGrace() throws {
        let directory = try directory()
        let body = "trap '' TERM\nwhile :; do sleep 0.1; done"
        let managed = try ManagedBackend(environment: worldEnvironment(in: directory, body: body))
        let began = Date()
        XCTAssertThrowsError(try managed.start(timeout: 0.5) { _, _ in throw Self.unavailable })
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5 + ManagedBackend.launcherTerminationGrace + 2)
        XCTAssertEqual(launches(in: directory), ["arg=start"])
    }
}

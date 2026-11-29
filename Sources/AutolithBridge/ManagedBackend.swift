import Foundation
import BridgeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Connects to the management REPL of the Autolith world server. The bridge may run
/// `autolith start` when no world is reachable, but it never owns or stops the world.
final class ManagedBackend {
    static let tokenFileName = "management-repl.token"
    let backend: BackendPool
    let socketPath: String
    let tokenPath: String
    /// False when AUTOLITH_MANAGEMENT_REPL_UNIX_SOCKET and _TOKEN_FILE name an explicit endpoint.
    let usesWorld: Bool
    private let environment: [String: String]
    private let launchLock = NSLock()
    private var lastLaunch = -TimeInterval.infinity
    /// A world that stops later, for example for an update, is started again by the next request,
    /// at most once per interval.
    static let relaunchInterval: TimeInterval = 15

    init(environment: [String: String]) throws {
        self.environment = environment
        let socket = environment["AUTOLITH_MANAGEMENT_REPL_UNIX_SOCKET"]
        let token = environment["AUTOLITH_MANAGEMENT_REPL_TOKEN_FILE"]
        guard (socket == nil) == (token == nil) else {
            throw BridgeError.invalid("Set both management socket and token paths to use an explicit REPL, or unset both to use the Autolith world server.")
        }
        if let socket, let token {
            guard socket.hasPrefix("/"), token.hasPrefix("/") else {
                throw BridgeError.invalid("Management socket and token paths must be absolute.")
            }
            socketPath = socket; tokenPath = token; usesWorld = false
        } else {
            (socketPath, tokenPath) = Self.worldPaths(in: environment)
            usesWorld = true
            guard socketPath.utf8.count < 104 else {
                throw BridgeError.invalid("The world management socket path exceeds the Unix socket limit. Use a shorter XDG_STATE_HOME.")
            }
            try Self.ensureToken(at: URL(fileURLWithPath: tokenPath))
        }
        backend = try BackendPool(socketPath: socketPath, tokenPath: tokenPath)
        if usesWorld {
            backend.startUnavailableWorld = { [unowned self] context in try self.relaunchWorld(context: context) }
        }
    }

    /// `<state-root>/management/repl.sock` and `<config-root>/management-repl.token`,
    /// following the XDG base directory rules Autolith uses (relative values are ignored).
    static func worldPaths(in environment: [String: String]) -> (socket: String, token: String) {
        func root(_ variable: String, _ fallback: String) -> URL {
            if let value = environment[variable], value.hasPrefix("/") {
                return URL(fileURLWithPath: value).appendingPathComponent("autolith")
            }
            let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            return URL(fileURLWithPath: home).appendingPathComponent(fallback).appendingPathComponent("autolith")
        }
        let state = root("XDG_STATE_HOME", ".local/state")
        let config = root("XDG_CONFIG_HOME", ".config")
        return (state.appendingPathComponent("management/repl.sock").path,
                config.appendingPathComponent(tokenFileName).path)
    }

    /// The world reads this token when a client authenticates, so it may be created before the world starts.
    /// An existing token is only validated. A missing directory is created private; an existing one
    /// (usually Autolith's own config directory) keeps its permissions.
    private static func ensureToken(at url: URL) throws {
        let directory = url.deletingLastPathComponent()
        var attributes = stat()
        if lstat(directory.path, &attributes) != 0 {
            guard errno == ENOENT else { throw BridgeError.invalid("Cannot inspect the Autolith config directory.") }
            try PrivateFile.createDirectory(at: directory)
        }
        if lstat(url.path, &attributes) != 0 {
            guard errno == ENOENT else { throw BridgeError.invalid("Cannot inspect the management token.") }
            let descriptor = try PrivateFile.openDirectory(directory, requirePrivate: false)
            defer { close(descriptor) }
            try PrivateFile.createRandomToken(directory: descriptor, name: url.lastPathComponent)
        }
        var bytes = try ManagementRPC.readToken(url.path)
        bytes.resetBytes(in: 0..<bytes.count)
    }

    func start(timeout: TimeInterval = 30,
               context suppliedContext: BackendRequestContext? = nil,
               ready: (BackendPool, BackendRequestContext) throws -> Void = { try $0.checkConnection(context: $1) }) throws {
        let context = suppliedContext ?? BackendRequestContext(deadline: .now() + timeout)
        if !usesWorld { try ready(backend, context); return }
        // Only an absent or refusing socket means no world runs. Authentication
        // and protocol failures are reported as they are, without a launch.
        do { try ready(backend, context); return }
        catch is ManagementUnavailable { try context.check() }
        try relaunchWorld(context: context)
        while true {
            try context.check()
            do { try ready(backend, context); return }
            catch {
                if context.remaining <= 0 {
                    throw BridgeError.invalid("The Autolith world server did not become ready: \(error.localizedDescription)")
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }

    /// Grace for the launcher after SIGTERM before it is killed.
    static let launcherTerminationGrace: TimeInterval = 2

    /// Runs `autolith start` unless it ran within `relaunchInterval`; callers then wait for the socket.
    private func relaunchWorld(context: BackendRequestContext) throws {
        launchLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let due = now - lastLaunch >= Self.relaunchInterval
        if due { lastLaunch = now }
        launchLock.unlock()
        guard due else { return }
        fputs("The Autolith world server is not running; starting it.\n", stderr)
        try startWorld(context: context)
    }

    /// Runs `autolith start`, which launches the world in the background and exits. The world
    /// runs in its own session with output in Autolith's startup log, so signals to the bridge's
    /// terminal never reach it. Only the launcher is ever signalled here.
    private func startWorld(context: BackendRequestContext) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try Self.executable(in: environment))
        process.arguments = ["start"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.standardError
        process.standardError = FileHandle.standardError
        try process.run()
        while process.isRunning {
            do { try context.check() }
            catch {
                process.terminate()
                let limit = ProcessInfo.processInfo.systemUptime + Self.launcherTerminationGrace
                while process.isRunning && ProcessInfo.processInfo.systemUptime < limit { Thread.sleep(forTimeInterval: 0.05) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
                throw error
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw BridgeError.invalid("`autolith start` failed with status \(process.terminationStatus). Check the diagnostic above.")
        }
    }

    private static func executable(in environment: [String: String]) throws -> String {
        if let path = environment["AUTOLITH_EXECUTABLE"] {
            guard path.hasPrefix("/"), access(path, X_OK) == 0 else {
                throw BridgeError.invalid("AUTOLITH_EXECUTABLE must name an executable absolute path.")
            }
            return path
        }
        for directory in (environment["PATH"] ?? "").split(separator: ":") where directory.hasPrefix("/") {
            let path = String(directory) + "/autolith"
            if access(path, X_OK) == 0 { return path }
        }
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nix-profile/bin/autolith").path
        guard access(path, X_OK) == 0 else {
            throw BridgeError.invalid("Install Autolith on PATH or set AUTOLITH_EXECUTABLE to its absolute path.")
        }
        return path
    }
}

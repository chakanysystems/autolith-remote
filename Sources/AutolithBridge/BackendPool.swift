import Foundation
import BridgeCore
import ClientCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Serializes every request on the world server's single management connection.
/// Never retry uncertain mutations.
final class BackendPool: @unchecked Sendable {
    private static let operations: Set<String> = ["list", "create", "resume", "transcript", "transcript-source",
                                                  "catalog", "tell", "pause", "kill", "delete", "stop-idle"]
    private static let readOnly: Set<String> = ["list", "catalog", "transcript", "transcript-source"]
    private let lock = NSLock()
    private let slot = DispatchSemaphore(value: 1)
    private let connection: ManagementRPC
    private let template: String
    private var listSnapshot: (data: Data, expires: TimeInterval)?
    private let projections = TranscriptProjectionCache()
    /// Starts the world when a request finds it not running. Set once before serving requests.
    /// It runs with the connection slot held; requests then retry until the world answers.
    var startUnavailableWorld: ((BackendRequestContext) throws -> Void)?

    init(socketPath: String, tokenPath: String) throws {
        connection = ManagementRPC(socketPath: socketPath, tokenPath: tokenPath)
        guard let resource = Bundle.module.url(forResource: "Request", withExtension: "lisp") else {
            throw BridgeError.invalid("The companion's management request resource is missing.")
        }
        template = try String(contentsOf: resource, encoding: .utf8)
    }

    func checkConnection(context: BackendRequestContext = BackendRequestContext()) throws {
        let source = try render(["operation": "identity"])
        try withConnection(context: context) { connection in
            guard try exchange(source, connection: connection, context: context)["id"] is String else {
                throw BridgeError.invalid("Management endpoint did not identify an Autolith world.")
            }
        }
    }

    func call(_ request: Data, deadline: DispatchTime) throws -> Data {
        try call(request, context: BackendRequestContext(deadline: deadline))
    }

    func call(_ request: Data, context: BackendRequestContext = BackendRequestContext()) throws -> Data {
        if let object = try JSONSerialization.jsonObject(with: request) as? [String: Any],
           object["operation"] as? String == "transcript", let id = object["id"] as? String {
            guard (object["after"] as? Int ?? 0) == 0 else { return try transcript(object, context: context) }
            return try projections.load(sessionID: id, context: context,
                source: { try self.transcriptRevision(id, context: context) },
                fetch: { try self.transcript(object, context: context) })
        }
        return try perform(request, context: context)
    }

    /// Bytes of transcript JSON one reply may assemble, below the app's 8 MiB response bound.
    static let transcriptLimit = 6 * 1024 * 1024

    /// The world returns the oldest events after a cursor in pages that fit its printed-output
    /// bound. Follow "more" until the history is complete. Past `transcriptLimit`, a full read
    /// keeps the newest pages and reports "truncated"; an incremental read stops and keeps "more"
    /// so its caller never skips events.
    private func transcript(_ object: [String: Any], context: BackendRequestContext) throws -> Data {
        let first = object["after"] as? Int ?? 0
        var after = first, pages: [(events: [[String: Any]], bytes: Int)] = [], bytes = 0
        var more = false, truncated = false
        while true {
            var request = object; request["after"] = after
            let data = try perform(JSONSerialization.data(withJSONObject: request), context: context)
            guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any], reply["error"] == nil else { return data }
            let events = reply["events"] as? [[String: Any]] ?? []
            pages.append((events, data.count)); bytes += data.count
            guard reply["more"] as? Bool == true else { break }
            guard let last = (events.last?["id"] as? String).flatMap(Int.init), last > after else {
                throw BridgeError.invalid("The transcript page did not advance.")
            }
            after = last
            if bytes > Self.transcriptLimit {
                guard first == 0 else { more = true; break }
                while bytes > Self.transcriptLimit, pages.count > 1 { bytes -= pages.removeFirst().bytes; truncated = true }
            }
        }
        var reply: [String: Any] = ["events": pages.flatMap(\.events), "replaceEvents": first == 0]
        if more { reply["more"] = true }
        if truncated { reply["truncated"] = true }
        return try JSONSerialization.data(withJSONObject: reply)
    }

    func transcriptRevision(_ id: String, context: BackendRequestContext) throws -> String {
        try TranscriptSource.revision(transcriptSource(id, context: context))
    }

    func watchSnapshot(_ id: String, context: BackendRequestContext) throws -> [String: Any] {
        let source = try transcriptSource(id, context: context)
        guard let status = source["status"] as? [String: Any] else { throw BridgeError.invalid("Session is no longer available.") }
        return ["status": status, "transcriptRevision": try TranscriptSource.revision(source)]
    }

    private func transcriptSource(_ id: String, context: BackendRequestContext) throws -> [String: Any] {
        let data = try perform(JSONSerialization.data(withJSONObject: ["operation": "transcript-source", "id": id]), context: context)
        guard let source = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw BridgeError.invalid("Invalid transcript source.") }
        if let error = source["error"] as? String { throw BridgeError.invalid(error) }
        return source
    }

    private func perform(_ request: Data, context: BackendRequestContext) throws -> Data {
        try context.check()
        guard request.count <= 262144,
              let object = try JSONSerialization.jsonObject(with: request) as? [String: Any],
              let operation = object["operation"] as? String,
              Self.operations.contains(operation) else {
            throw BridgeError.invalid("Unsupported management operation.")
        }
        // A cached list needs no world connection, so it never waits behind a slow request.
        if operation == "list" {
            lock.lock(); let cached = listSnapshot; lock.unlock()
            if let cached, cached.expires > ProcessInfo.processInfo.systemUptime { return cached.data }
        }
        // Reject before any side effect: an oversized form is never delivered.
        let source = try render(object)
        let mutation = !Self.readOnly.contains(operation)
        if mutation { invalidateList() }
        defer { if mutation { invalidateList() } }
        return try withConnection(context: context) { connection in
            let response = try exchange(source, connection: connection, context: context)
            let data = try JSONSerialization.data(withJSONObject: response)
            if operation == "list", response["error"] == nil {
                lock.lock(); listSnapshot = (data, ProcessInfo.processInfo.systemUptime + 1); lock.unlock()
            }
            return data
        }
    }

    /// The request template with the JSON request embedded as a Lisp string.
    func render(_ request: [String: Any]) throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let source = template.replacingOccurrences(of: "__REQUEST_JSON__", with: ManagementForm.quote(json))
        guard source.utf8.count <= ManagementRPC.sourceLimit else {
            throw BridgeError.invalid("The request is too large for Autolith's management endpoint (\(source.utf8.count) of \(ManagementRPC.sourceLimit) bytes). It was not sent.")
        }
        return source
    }

    private func invalidateList() {
        lock.lock(); listSnapshot = nil; lock.unlock()
    }

    private func withConnection<T>(context: BackendRequestContext, operation: (ManagementRPC) throws -> T) throws -> T {
        try acquire(slot, context: context)
        defer { slot.signal() }
        do { return try operation(connection) }
        catch is ManagementUnavailable {
            // Nothing was sent: the socket was absent or refused the connection.
            guard let startUnavailableWorld else { throw BridgeError.invalid("The Autolith world server is not running.") }
            try startUnavailableWorld(context)
            while true {
                do { return try operation(connection) }
                catch is ManagementUnavailable {
                    guard context.remaining > Self.startPollInterval else {
                        throw BridgeError.invalid("The Autolith world server is starting. Try again shortly.")
                    }
                    Thread.sleep(forTimeInterval: Self.startPollInterval)
                }
            }
        }
    }

    private static let startPollInterval: TimeInterval = 0.2

    private func acquire(_ slot: DispatchSemaphore, context: BackendRequestContext) throws {
        let interval = PerformanceInterval(.backendWait)
        defer { interval.finish() }
        while true {
            try context.check()
            if slot.wait(timeout: min(context.deadline, .now() + 0.05)) == .success {
                do { try context.check(); return }
                catch { slot.signal(); throw error }
            }
        }
    }

    private func exchange(_ source: String, connection: ManagementRPC, context: BackendRequestContext) throws -> [String: Any] {
        let interval = PerformanceInterval(.backendRPC)
        defer { interval.finish() }
        let values = try connection.evaluate(source, context: context)
        guard values.count == 1,
              let json = try ManagementForm.parse(Data(values[0].utf8)).string,
              let response = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw BridgeError.invalid("Management RPC did not return a JSON object.")
        }
        return response
    }
}

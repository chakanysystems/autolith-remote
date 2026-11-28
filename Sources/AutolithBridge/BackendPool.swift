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

    init(socketPath: String, tokenPath: String) throws {
        connection = ManagementRPC(socketPath: socketPath, tokenPath: tokenPath)
        guard let resource = Bundle.module.url(forResource: "Request", withExtension: "lisp") else {
            throw BridgeError.invalid("The companion's management request resource is missing.")
        }
        template = try String(contentsOf: resource, encoding: .utf8)
    }

    func checkConnection(context: BackendRequestContext = BackendRequestContext()) throws {
        try withConnection(context: context) { connection in
            guard try exchange(["operation": "identity"], connection: connection, context: context)["id"] is String else {
                throw BridgeError.invalid("Management endpoint did not identify an Autolith world.")
            }
        }
    }

    func call(_ request: Data, deadline: DispatchTime) throws -> Data {
        try call(request, context: BackendRequestContext(deadline: deadline))
    }

    func call(_ request: Data, context: BackendRequestContext = BackendRequestContext()) throws -> Data {
        if let object = try JSONSerialization.jsonObject(with: request) as? [String: Any],
           object["operation"] as? String == "transcript", let id = object["id"] as? String,
           (object["after"] as? Int ?? 0) == 0 {
            return try projections.load(sessionID: id, context: context,
                source: { try self.transcriptRevision(id, context: context) },
                fetch: { try self.perform(request, context: context) })
        }
        return try perform(request, context: context)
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
        let mutation = !Self.readOnly.contains(operation)
        if mutation { invalidateList() }
        defer { if mutation { invalidateList() } }
        return try withConnection(context: context) { connection in
            if operation == "list" {
                lock.lock(); let cached = listSnapshot; lock.unlock()
                if let cached, cached.expires > ProcessInfo.processInfo.systemUptime { return cached.data }
            }
            let response = try exchange(object, connection: connection, context: context)
            let data = try JSONSerialization.data(withJSONObject: response)
            if operation == "list", response["error"] == nil {
                lock.lock(); listSnapshot = (data, ProcessInfo.processInfo.systemUptime + 1); lock.unlock()
            }
            return data
        }
    }

    private func invalidateList() {
        lock.lock(); listSnapshot = nil; lock.unlock()
    }

    private func withConnection<T>(context: BackendRequestContext, operation: (ManagementRPC) throws -> T) throws -> T {
        try acquire(slot, context: context)
        defer { slot.signal() }
        return try operation(connection)
    }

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

    private func exchange(_ request: [String: Any], connection: ManagementRPC, context: BackendRequestContext) throws -> [String: Any] {
        let interval = PerformanceInterval(.backendRPC)
        defer { interval.finish() }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let source = template.replacingOccurrences(of: "__REQUEST_JSON__", with: ManagementForm.quote(json))
        let values = try connection.evaluate(source, context: context)
        guard values.count == 1,
              let json = try ManagementForm.parse(Data(values[0].utf8)).string,
              let response = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw BridgeError.invalid("Management RPC did not return a JSON object.")
        }
        return response
    }
}

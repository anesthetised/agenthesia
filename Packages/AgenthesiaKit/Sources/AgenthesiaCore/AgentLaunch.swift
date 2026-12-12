import ACP
import AgentRuntime
import Foundation

/// Launch and ACP startup shared by sessions, Settings sign-in and the command check. The owner takes the
/// process and connection before initialization so it can close them even while the request is pending.
struct AgentLaunch {
    static let client = ACP.Implementation(name: "Agenthesia", version: "0.1")
    static let timeout = Duration.seconds(20)

    let process: AgentProcess
    let connection: ACP.V1.AgentConnectionAdapter

    static func launch(_ command: AgentCommand) async throws -> AgentProcess {
        try await Task.detached { try AgentProcess(launching: command) }.value
    }

    init(
        _ command: AgentCommand,
        delegate: any ACP.AgentConnectionDelegate = NoSession(),
        fileSystem: (any ACP.FileSystemProvider)? = nil,
        options: ACP.V1.AgentConnectionAdapter.Options = .init(),
        launch: @Sendable (AgentCommand) async throws -> AgentProcess = AgentLaunch.launch
    ) async throws {
        process = try await launch(command)
        connection = await ACP.V1.AgentConnectionAdapter(
            transport: process.transport,
            delegate: delegate,
            fileSystem: fileSystem,
            options: options
        )
    }

    static func initialize(
        _ connection: any ACP.AgentConnection,
        client: ACP.Implementation = AgentLaunch.client,
        timeout: Duration
    ) async throws -> ACP.AgentProfile {
        try await request("initialize", on: connection, timeout: timeout) {
            try await connection.initialize(client: client)
        }
    }

    struct Timeout: LocalizedError, CustomStringConvertible {
        let method: String
        let seconds: Int
        var description: String { "The command did not answer ACP \(method) within \(seconds) seconds." }
        var errorDescription: String? { description }
    }

    /// Each request gets its own deadline. A timeout closes the connection to release the pending request
    /// before the group joins it. An ordinary error, notably an authentication challenge, leaves it usable.
    static func request<T: Sendable>(
        _ method: String,
        on connection: any ACP.AgentConnection,
        timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Timeout(method: method, seconds: Int(timeout.components.seconds))
            }
            defer { group.cancelAll() }
            do {
                guard let response = try await group.next() else { throw CancellationError() }
                return response
            } catch {
                if error is Timeout || Task.isCancelled { await connection.close() }
                throw error
            }
        }
    }

    private struct NoSession: ACP.AgentConnectionDelegate {
        func sessionUpdate(_ update: ACP.SessionUpdate, in sessionId: ACP.SessionID) async {}
        func requestPermission(
            for toolCall: ACP.ToolCallUpdate,
            options: [ACP.PermissionOption],
            in sessionId: ACP.SessionID
        ) async -> ACP.PermissionOutcome { .cancelled }
    }
}

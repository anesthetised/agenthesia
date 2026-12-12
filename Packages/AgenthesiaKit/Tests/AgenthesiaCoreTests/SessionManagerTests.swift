import Foundation
import Persistence
import TestSupport
import Testing

@testable import AgenthesiaCore

@MainActor @Suite(.timeLimit(.minutes(1))) struct SessionManagerTests {
    func fixture() throws -> (URL, SessionManager) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "session-manager-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manager = SessionManager(
            library: SessionLibrary(databaseURL: directory.appending(path: "data/history.sqlite"))
        )
        manager.environment = { (ProcessInfo.processInfo.environment, nil) }
        return (directory, manager)
    }

    func mock(arguments: [String] = []) throws -> AgentInstallRecord {
        let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let binary = try #require(
            [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"]
                .map { package.appending(path: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        )
        return AgentInstallRecord(name: "Mock", executable: binary.path, arguments: arguments)
    }

    @Test func routesEachTurnOnceIncludingStopAndClose() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        var ends = stream.makeAsyncIterator()
        manager.onTurnEnded = { continuation.yield($0) }
        let owner = manager.start(directory: directory, agent: try mock(), initialPrompt: .init(text: "first"))
        await owner.startup?.value
        let controller = try #require(owner.controller)
        #expect(owner.state == .connected)
        let first = try #require(await ends.next(isolation: #isolation))
        #expect(first.sessionID == controller.session.id)
        #expect(first.turnID == controller.transcript.items.first?.message?.turnID)
        #expect(first.origin == .user && first.reason == .finished(.endTurn))
        #expect(first.lastAgentMessage == "Echo: first")

        try #require(await owner.submit("fail"))
        let rejected = try #require(await ends.next(isolation: #isolation))
        guard case .failed(let message) = rejected.reason else {
            Issue.record("Expected a prompt rejection")
            await manager.closeAll()
            return
        }
        #expect(message.contains("failed on purpose"))
        #expect(rejected.lastAgentMessage == nil && rejected.turnID != first.turnID)
        #expect(owner.state == .connected)

        try #require(await owner.submit("slow"))
        let stoppedID = try #require(controller.runningTurnID)
        await manager.stop(owner)
        let stopped = try #require(await ends.next(isolation: #isolation))
        #expect(stopped.turnID == stoppedID && stopped.reason == .finished(.cancelled))
        #expect(controller.queuePaused && controller.completedTurns == 1)

        try #require(await owner.submit("slow"))
        let closedID = try #require(controller.runningTurnID)
        await manager.end(owner)
        continuation.finish()
        let closed = try #require(await ends.next(isolation: #isolation))
        #expect(closed.turnID == closedID && closed.reason == .finished(.cancelled))
        #expect(await ends.next(isolation: #isolation) == nil)
        #expect(owner.state == .ended(.closed))
    }

    @Test func stopAllCancelsTwoTurnsAndPausesAllThreeQueuesBeforeYielding() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = try mock()
        let owners = (0..<3).map { _ in manager.start(directory: directory, agent: agent) }
        for owner in owners { await owner.startup?.value }
        let controllers = try owners.map { try #require($0.controller) }
        #expect(!manager.canStopAllAgents)
        await manager.stopAllAgents()
        #expect(controllers.allSatisfy { !$0.queuePaused })

        // MockAgent waits for each permission indefinitely. Neither turn can finish on its own.
        var ends: [TurnEnd] = []
        manager.onTurnEnded = { ends.append($0) }
        for owner in owners.prefix(2) { try #require(await owner.submit("run test")) }
        try await waitUntil { controllers.prefix(2).allSatisfy { !$0.pendingPermissions.isEmpty } }
        try #require(await owners[0].submit("later"))
        let running = Set(controllers.compactMap(\.runningTurnID))
        #expect(running.count == 2 && manager.canStopAllAgents)

        let stop = Task.immediate { await manager.stopAllAgents() }
        #expect(controllers.allSatisfy { $0.queuePaused })
        #expect(controllers.prefix(2).allSatisfy { $0.status == .stopping })
        #expect(!manager.canStopAllAgents)
        await stop.value
        try await waitUntil { controllers.allSatisfy { $0.status == .idle } }
        #expect(ends.count == 2 && Set(ends.map(\.turnID)) == running)
        #expect(ends.allSatisfy { $0.reason == .finished(.cancelled) })
        #expect(controllers.allSatisfy { $0.pendingPermissions.isEmpty && $0.queuePaused })
        #expect(controllers[0].queuedPrompts.map(\.text) == ["later"])
        #expect(!manager.canStopAllAgents)
        await manager.closeAll()
        let store = try await manager.library.store()
        for controller in controllers {
            let saved = try await SessionController.restore(id: controller.session.id, store: store)
            #expect(saved.transcript.queuePaused)
            #expect(saved.queuedPrompts == controller.queuedPrompts)
        }
    }

    @Test func stopAllHoldsAnEarlierDraftThroughStartupAndSkipsClosedOwners() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = try mock()
        let closed = manager.start(directory: directory, agent: agent)
        let running = manager.start(directory: directory, agent: agent)
        await closed.startup?.value
        await closed.close()
        await running.startup?.value
        let gate = Gate()
        manager.environment = { (await gate.wait(), nil) }
        let starting = manager.start(directory: directory, agent: agent, initialPrompt: .init(text: "first"))
        try await waitUntil { gate.entered }
        #expect(!manager.canStopAllAgents)
        try #require(await running.submit("run test"))
        await manager.stopAllAgents()
        #expect(closed.controller?.queuePaused == false)
        gate.release()
        await starting.startup?.value
        let controller = try #require(starting.controller)
        #expect(starting.state == .connected && starting.initialPrompt == nil)
        #expect(controller.status == .idle && controller.queuePaused)
        #expect(controller.queuedPrompts.map(\.text) == ["first"])
        #expect(controller.transcript.items.isEmpty)
        await manager.closeAll()
    }

    @Test func runsSeveralSessionsAndEndsThemOneByOne() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = manager.start(directory: directory, agent: try mock())
        let second = manager.start(directory: directory, agent: try mock())
        #expect(manager.owners.map(\.id) == [first.id, second.id])
        #expect(first.isStarting && first.isLive)
        await first.startup?.value
        await second.startup?.value
        let controllers = try [#require(first.controller), #require(second.controller)]
        #expect(controllers.allSatisfy { $0.status == .idle })
        #expect(manager.owner(of: controllers[1].session.id) === second)
        await first.send("one")
        await second.send("two")
        await manager.end(first)
        #expect(manager.owners.map(\.id) == [second.id])
        #expect(!first.isLive && controllers[0].status == .closed)
        #expect(controllers[1].status == .idle)
        #expect(manager.owner(of: controllers[0].session.id) == nil)
        #expect(Set(try await manager.library.history().map(\.id)) == Set(controllers.map(\.session.id)))
        await manager.closeAll()
        #expect(controllers[1].status == .closed)
    }

    @Test func continueSelectsTheLiveOwnerAndReplacesAFailedOne() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = manager.start(directory: directory, agent: try mock(arguments: ["--reopen"]))
        await original.startup?.value
        let session = try #require(original.controller?.session)
        await original.send("hello")
        #expect(manager.resume(session) === original)
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        manager.onTurnEnded = { continuation.yield($0) }
        await original.send("exit")
        var ends = stream.makeAsyncIterator()
        let end = try #require(await ends.next(isolation: #isolation))
        if case .finished = end.reason { Issue.record("Process exit must fail the running turn") }
        #expect(end.lastAgentMessage == nil)
        // The failed owner stays listed with its error until it is ended or continued.
        while original.controller?.status != .closed, !Task.isCancelled { await Task.yield() }
        #expect(original.errorMessage != nil && !original.isLive)
        #expect(manager.owners.map(\.id) == [original.id])
        #expect(manager.owner(of: session.id) == nil)
        let continued = try #require(manager.resume(session))
        // A second Continue during startup finds the starting owner.
        #expect(manager.resume(session) === continued)
        #expect(continued.sessionID == session.id)
        #expect(manager.owners.map(\.id) == [continued.id])
        await continued.startup?.value
        let controller = try #require(continued.controller)
        #expect(original.isClosed)
        #expect(controller.status == .idle)
        await continued.send("again")
        #expect(
            controller.transcript.items.compactMap { $0.message?.text }.suffix(2) == ["again", "Echo: again"]
        )
        #expect(try await manager.library.history().map(\.id) == [session.id])
        await manager.closeAll()
    }

    @Test func closeAllWaitsForAnOwnerStillStarting() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = Gate()
        manager.environment = { (await gate.wait(), nil) }
        let owner = manager.start(directory: directory, agent: try mock())
        while !gate.entered { await Task.yield() }
        var closed = false
        let closing = Task {
            await manager.closeAll()
            closed = true
        }
        while !owner.isClosed { await Task.yield() }
        #expect(!closed)
        gate.release()
        await closing.value
        #expect(owner.controller == nil && !owner.isStarting)
        #expect(try await manager.library.history().isEmpty)
    }
}

@MainActor private final class Gate {
    var entered = false
    private var continuation: CheckedContinuation<[String: String], Never>?
    func wait() async -> [String: String] {
        entered = true
        return await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(returning: ProcessInfo.processInfo.environment) }
}

extension SessionManagerTests {
    @Test func sessionsStartingTogetherShareOneAgentInstall() async throws {
        let (directory, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = try mock()
        let owners = (0..<4).map { _ in
            manager.start(
                directory: directory,
                agent: AgentInstallRecord(name: agent.name, executable: agent.executable)
            )
        }
        for owner in owners { await owner.startup?.value }
        #expect(owners.allSatisfy { $0.controller != nil && $0.errorMessage == nil })
        #expect(try await manager.library.store().agentInstalls().count == 1)
        #expect(try await manager.library.projects().count == 1)
        await manager.closeAll()
    }
}

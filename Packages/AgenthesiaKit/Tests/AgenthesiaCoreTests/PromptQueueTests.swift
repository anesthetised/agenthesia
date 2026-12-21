import ACP
import Foundation
import JSONRPC
import Persistence
import TestSupport
import Testing

@testable import AgenthesiaCore

private actor QueueConnection: ACP.AgentConnection {
    var prompts: [[ACP.ContentBlock]] = []
    var returnedPrompts = 0
    var injections: [[ACP.ContentBlock]] = []
    var cancellationCount = 0
    var waiter: CheckedContinuation<ACP.StopReason, any Error>?
    var rejectsInjection = false
    var cancelGate: QueueGate?
    var failCancel = false
    var injectionGate: QueueGate?
    let strategy: ACP.SteeringStrategy
    init(strategy: ACP.SteeringStrategy = .interruptAndSend) { self.strategy = strategy }
    func initialize(client: ACP.Implementation) async throws -> ACP.AgentProfile {
        .init(protocolVersion: 1, steering: strategy)
    }
    func authenticate(methodId: ACP.AuthMethodID) async throws {}
    func logout() async throws {}
    func newSession(
        cwd: String,
        additionalDirectories: [String],
        mcpServers: [ACP.MCPServer]
    ) async throws -> ACP.SessionState {
        .init(sessionId: "queue", configOptions: [])
    }
    func reopenSession(
        _ sessionId: ACP.SessionID,
        cwd: String,
        additionalDirectories: [String],
        mcpServers: [ACP.MCPServer]
    ) async throws -> ACP.ReopenedSession {
        .resumed(.init(sessionId: sessionId, configOptions: []))
    }
    func listSessions(cwd: String?) async throws -> [ACP.SessionInfo] { [] }
    func closeSession(_ sessionId: ACP.SessionID) async throws {}
    func deleteSession(_ sessionId: ACP.SessionID) async throws {}
    func prompt(_ content: [ACP.ContentBlock], in sessionId: ACP.SessionID) async throws -> ACP.StopReason {
        prompts.append(content)
        defer { returnedPrompts += 1 }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func inject(_ content: [ACP.ContentBlock], in sessionId: ACP.SessionID) async throws {
        if rejectsInjection { throw ACP.SteeringError.injectionUnsupported }
        await injectionGate?.suspend()
        injections.append(content)
    }
    func rejectInjection() { rejectsInjection = true }
    func cancel(_ sessionId: ACP.SessionID) async throws {
        cancellationCount += 1
        await cancelGate?.suspend()
        if failCancel { throw QueueFailure() }
        finish(.cancelled)
    }
    func suspendInjection(on gate: QueueGate) { injectionGate = gate }
    func suspendCancellation(on gate: QueueGate, failing: Bool = false) {
        cancelGate = gate
        failCancel = failing
    }
    func setConfigOption(
        _ configId: ACP.ConfigOptionID,
        to value: ACP.ConfigValue,
        in sessionId: ACP.SessionID
    ) async throws -> [ACP.ConfigOption] { [] }
    func close() async { waiter?.resume(throwing: CancellationError()); waiter = nil }
    func finish(_ reason: ACP.StopReason) { waiter?.resume(returning: reason); waiter = nil }
    func breakTurn() { waiter?.resume(throwing: QueueFailure()); waiter = nil }
    func rejectTurn() { waiter?.resume(throwing: RPCError.internalError("Rejected prompt")); waiter = nil }
    func waitForPrompts(_ count: Int) async { while prompts.count < count { await Task.yield() } }
    /// Returns after `prompt` has returned or thrown `count` times. Its caller is resumed on the main actor before a
    /// caller of this method is, so the session has seen the turn end by then.
    func waitForReturnedPrompts(_ count: Int) async { while returnedPrompts < count { await Task.yield() } }
}

private struct QueueFailure: Error {}

private actor QueueGate {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<Void, Never>?
    func suspend() async {
        entered = true
        for waiter in enteredWaiters { waiter.resume() }
        enteredWaiters.removeAll()
        await withCheckedContinuation { release = $0 }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func open() { release?.resume(); release = nil }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct PromptQueueTests {
    private func live(
        strategy: ACP.SteeringStrategy = .interruptAndSend,
        parent: UUID? = nil
    ) async throws -> (SessionController, QueueConnection, PersistenceStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "queue-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try PersistenceStore(databaseURL: directory.appending(path: "history.sqlite"))
        let project = ProjectRecord(name: "Queue", rootPath: directory.path)
        let agent = AgentInstallRecord(name: "Queue", executable: "mock")
        try await store.createProject(project)
        try await store.createAgentInstall(agent)
        let session = SessionController(
            session: .init(projectID: project.id, agentInstallID: agent.id, workingDirectory: directory.path),
            store: store,
            log: nil,
            parentSessionID: parent
        )
        let connection = QueueConnection(strategy: strategy)
        try await session.start(connection: connection, client: .init(name: "test", version: "1"))
        return (session, connection, store, directory)
    }

    private func turnEnds(_ session: SessionController) -> AsyncStream<TurnEnd>.Iterator {
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        var reported = Set<UUID>()
        session.onTurnEnded = { end in
            #expect(!reported.contains(end.turnID))
            reported.insert(end.turnID)
            continuation.yield(end)
        }
        return stream.makeAsyncIterator()
    }

    @Test func theSenderLearnsWhetherTheMessageStartedQueuedWasHeldOrRefused() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = QueuedPrompt.Origin.session(id: UUID(), turnID: UUID())
        let work = [ACP.ContentBlock(text: "work")]
        #expect(await session.submit([], origin: source) == .refused("The message is empty."))
        #expect(await session.submit(work, origin: source) == .started)
        await connection.waitForPrompts(1)
        #expect(await connection.prompts == [source.wrapped(work)])
        #expect(await session.submit(work, origin: .user) == .queued)
        #expect(
            await session.submit(work, intent: .allNow, origin: source)
                == .refused("Only the user can send the whole queue.")
        )
        #expect(await connection.cancellationCount == 0)
        try await session.stop()
        try await waitUntil { session.status == .idle }
        try await session.removeQueuedPrompt(try #require(session.queuedPrompts.first).id)
        #expect(await session.submit(work, intent: .now, origin: source) == .held)
        #expect(session.queuedPrompts.map(\.origin) == [source])
        #expect(session.queuePaused && session.status == .idle)
        let saved = try await SessionController.restore(id: session.session.id, store: store)
        #expect(saved.queuedPrompts == session.queuedPrompts)
        try await session.submit([.init(text: "release")])
        await connection.waitForPrompts(2)
        #expect(!session.queuePaused && !session.transcript.queuePaused)
        #expect(await connection.prompts.last == [.init(text: "release")])
        await connection.finish(.endTurn)
        await connection.waitForPrompts(3)
        #expect(await connection.prompts.last == source.wrapped(work))
        await session.close()
        #expect(await session.submit(work, origin: source) == .refused("The session cannot accept a message now."))
        await #expect(throws: SessionController.SessionError.invalidState) { try await session.submit(work) }
    }

    @Test(arguments: ["automatic", "paused", "inject"])
    func aMixedQueueDrainsOneAuthorAtATime(scenario: String) async throws {
        let sendAll = scenario != "automatic"
        let (session, connection, store, directory) = try await live(
            strategy: scenario == "inject" ? .inject : .interruptAndSend
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        let replyA = UUID()
        let replyB = UUID()
        let first = QueuedPrompt.Origin.session(id: UUID(), turnID: UUID(), replyTaskID: replyA)
        let second = QueuedPrompt.Origin.session(id: UUID(), turnID: UUID(), replyTaskID: replyB)
        let result = QueuedPrompt.Origin.delivery(taskID: UUID())
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        for (text, origin) in [("A", first), ("result", result), ("B", second), ("user", .user), ("last", result)] {
            #expect(await session.submit([.init(text: text)], origin: origin) == .queued)
        }
        let queued = session.queuedPrompts
        if scenario == "paused" {
            try await session.stop()
            try await waitUntil { session.status == .idle }
        }
        if sendAll {
            #expect(await session.submit([.init(text: "draft")], intent: .allNow, origin: .user) == .queued)
            #expect(await connection.injections.isEmpty)
        } else {
            await connection.finish(.endTurn)
        }
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == queued.prefix(3).flatMap { $0.origin.wrapped($0.content) })
        let initial = try #require(await ends.next(isolation: #isolation))
        #expect(initial.replyTaskIDs.isEmpty)
        try await waitUntil { session.transcript.turnOrigin == first }
        #expect(session.transcript.items.compactMap(\.message).suffix(3).allSatisfy { $0.sentTogether })
        #expect(!session.queuePaused)
        let saved = try await SessionController.restore(id: session.session.id, store: store)
        #expect(saved.queuedPrompts.map(\.text) == (sendAll ? ["user", "last", "draft"] : ["user", "last"]))
        #expect(saved.transcript == session.transcript)
        let id = try #require(session.session.agentSessionID)
        let update = ACP.SessionUpdate.agentMessageChunk(.init(content: .init(text: "Both")))
        await session.sessionUpdate(update, in: id, rawNotification: try rawUpdate(update, session: id))
        await connection.finish(.endTurn)
        let end = try #require(await ends.next(isolation: #isolation))
        #expect(end.replyTaskIDs == [replyA, replyB])
        #expect(end.lastAgentMessage == "Both")
        await connection.waitForPrompts(3)
        #expect(await connection.prompts.last == [.init(text: "user")])
        await connection.finish(.endTurn)
        await connection.waitForPrompts(4)
        #expect(await connection.prompts.last == result.wrapped([.init(text: "last")]))
        if sendAll {
            await connection.finish(.endTurn)
            await connection.waitForPrompts(5)
            #expect(await connection.prompts.last == [.init(text: "draft")])
        }
        try await waitUntil { session.queuedPrompts.isEmpty }
        await session.close()
    }

    @Test(arguments: ["parent", "unknown", "peer", "user", "permission", "input", "stop"])
    func onlyTheParentCanSteerAnUnattendedAgentTurn(scenario: String) async throws {
        let parent = UUID()
        let (session, connection, _, directory) = try await live(parent: scenario == "unknown" ? nil : parent)
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial: QueuedPrompt.Origin = scenario == "user" ? .user : .delegation(taskID: UUID())
        #expect(await session.submit([.init(text: "work")], origin: initial) == .started)
        await connection.waitForPrompts(1)
        let sender = QueuedPrompt.Origin.session(id: scenario == "peer" ? UUID() : parent, turnID: UUID())
        let work = [ACP.ContentBlock(text: "steer")]
        let gate = QueueGate()
        let barrier = session.log.run { await gate.suspend() }
        await gate.waitUntilEntered()
        var entered = false
        let steering = Task {
            entered = true
            return await session.submit(work, intent: .now, origin: sender)
        }
        try await waitUntil { entered }
        let id = try #require(session.session.agentSessionID)
        let permission =
            scenario == "permission"
            ? Task {
                await session.requestPermission(
                    for: .init(toolCallId: "write"),
                    options: [.init(optionId: "allow", name: "Allow", kind: .allowOnce)],
                    in: id
                )
            } : nil
        let input =
            scenario == "input"
            ? Task {
                await session.requestInput(
                    .init(message: "Name", mode: .form(.init(properties: [:])), scope: .session(id, toolCallId: nil))
                )
            } : nil
        let stop = scenario == "stop" ? Task { try await session.stop() } : nil
        if permission != nil || input != nil || stop != nil { try await waitUntil { session.log.tail != barrier } }
        await gate.open()
        let disposition = await steering.value
        try await stop?.value
        if scenario == "parent" {
            #expect(disposition == .started)
            #expect(await connection.cancellationCount == 1)
            await connection.waitForPrompts(2)
            #expect(await connection.prompts.last == sender.wrapped(work))
            #expect(session.transcript.turnOrigin == sender)
        } else {
            #expect(disposition == (stop == nil ? .queued : .held))
            #expect(session.queuedPrompts.map(\.origin) == [sender])
            #expect(await connection.cancellationCount == (stop == nil ? 0 : 1))
            #expect(await connection.prompts.count == 1)
        }
        if let permission {
            let request = try #require(session.pendingPermissions.first)
            #expect(session.answerPermission(request.id, with: "allow"))
            #expect(await permission.value == .selected("allow"))
        }
        if let input {
            let request = try #require(session.pendingInputs.first)
            #expect(session.answerInput(request.id, with: .init(action: .decline)))
            #expect(await input.value.action == .decline)
        }
        await session.close()
    }

    @Test func anIdleFormHoldsAnIncomingMessageUntilTheUserAnswers() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = try #require(session.session.agentSessionID)
        let input = Task {
            await session.requestInput(
                .init(message: "Name", mode: .form(.init(properties: [:])), scope: .session(id, toolCallId: nil))
            )
        }
        try await waitUntil { !session.pendingInputs.isEmpty }
        let request = try #require(session.pendingInputs.first)
        let origin = QueuedPrompt.Origin.delivery(taskID: UUID())
        let content = [ACP.ContentBlock(text: "result")]
        #expect(await session.submit(content, origin: origin) == .queued)
        #expect(session.status == .idle)
        #expect(session.answerInput(request.id, with: .init(action: .decline)))
        #expect(await input.value.action == .decline)
        await connection.waitForPrompts(1)
        #expect(await connection.prompts == [origin.wrapped(content)])
        await session.close()
    }

    @Test(arguments: [false, true])
    func aFormAdmittedDuringThePromptWriteKeepsTheIncomingMessageQueued(automatic: Bool) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        let reply = UUID()
        let origin = QueuedPrompt.Origin.session(id: UUID(), turnID: UUID(), replyTaskID: reply)
        let prompt = QueuedPrompt(content: [.init(text: "waiting")], origin: origin)
        if automatic {
            session.holdQueue()
            try await session.log.append([SessionEvent.queueAppended(prompt)]).value
        }
        let gate = QueueGate()
        session.appendEvents = { events, id in
            await gate.suspend()
            return try await store.append(events, to: id)
        }
        let submission = automatic ? nil : Task { await session.submit(prompt.content, origin: origin) }
        if automatic { session.releaseQueue() }
        await gate.waitUntilEntered()
        session.appendEvents = { try await store.append($0, to: $1) }
        let write = session.log.tail
        let id = try #require(session.session.agentSessionID)
        let form = Task {
            await session.requestInput(
                .init(message: "Name", mode: .form(.init(properties: [:])), scope: .session(id, toolCallId: nil))
            )
        }
        try await waitUntil { session.log.tail != write }
        // Finish the first actual wire prompt even if a regression sends it before the form is answered.
        let finish = Task {
            await connection.waitForPrompts(1)
            await connection.finish(.endTurn)
        }
        await gate.open()
        if let submission { #expect(await submission.value == .queued) }
        let deferred = try #require(await ends.next(isolation: #isolation))
        #expect(deferred.replyTaskIDs.isEmpty && deferred.reason == .finished(.cancelled))
        try await waitUntil { session.status == .idle }
        #expect(await connection.prompts.isEmpty)
        #expect(!session.queuePaused && session.queueError == nil)
        let saved = try await SessionController.restore(id: session.session.id, store: store)
        let retained = try #require(saved.queuedPrompts.first)
        #expect(retained.origin == origin && retained.content == prompt.content)
        #expect(saved.transcript.items.compactMap(\.message).last?.localPromptID == retained.id)
        if automatic { #expect(retained.id == prompt.id) }
        try await waitUntil { !session.pendingInputs.isEmpty }
        let request = try #require(session.pendingInputs.first)
        #expect(saved.transcript.unansweredInputs == [request.id])
        #expect(session.answerInput(request.id, with: .init(action: .decline)))
        #expect(await form.value.action == .decline)
        await finish.value
        let sent = try #require(await ends.next(isolation: #isolation))
        #expect(sent.replyTaskIDs == [reply])
        #expect(await connection.prompts == [origin.wrapped(prompt.content)])
        await session.close()
        #expect(session.queuedPrompts.isEmpty && session.transcript.unansweredInputs.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func aPromptStoppedOrClosedBeforeTransmissionReportsHeld(user: Bool, close: Bool) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        let gate = QueueGate()
        session.appendEvents = { events, id in
            await gate.suspend()
            return try await store.append(events, to: id)
        }
        let origin: QueuedPrompt.Origin = user ? .user : .session(id: UUID(), turnID: UUID(), replyTaskID: UUID())
        let submission = Task { await session.submit([.init(text: "waiting")], origin: origin) }
        await gate.waitUntilEntered()
        session.appendEvents = { try await store.append($0, to: $1) }
        let stop = Task {
            if close { await session.close() } else { try await session.stop() }
        }
        try await waitUntil { session.status == (close ? .closed : .stopping) }
        await gate.open()
        try await stop.value
        #expect(await submission.value == .held)
        let end = try #require(await ends.next(isolation: #isolation))
        #expect(end.replyTaskIDs.isEmpty)
        #expect(session.queuedPrompts.map(\.origin) == [origin])
        #expect(await connection.prompts.isEmpty)
        await session.close()
        let saved = try await SessionController.restore(id: session.session.id, store: store)
        let prompt = try #require(saved.queuedPrompts.first)
        #expect(saved.queuedPrompts == session.queuedPrompts && prompt.text == "waiting")
        #expect(saved.transcript.items.compactMap(\.message).last?.localPromptID == prompt.id)
    }

    @Test func stopDuringAParentSteerHoldsTheMessage() async throws {
        let parent = UUID()
        let (session, connection, store, directory) = try await live(parent: parent)
        defer { try? FileManager.default.removeItem(at: directory) }
        let origin = QueuedPrompt.Origin.session(id: parent, turnID: UUID(), replyTaskID: UUID())
        let work = [ACP.ContentBlock(text: "work")]
        #expect(await session.submit(work, origin: origin) == .started)
        await connection.waitForPrompts(1)
        let gate = QueueGate()
        await connection.suspendCancellation(on: gate)
        let steering = Task { await session.submit([.init(text: "later")], intent: .now, origin: origin) }
        await gate.waitUntilEntered()
        try await session.stop()
        await gate.open()
        #expect(await steering.value == .held)
        #expect(session.status == .idle && session.queuePaused)
        let saved = try await SessionController.restore(id: session.session.id, store: store)
        #expect(saved.queuedPrompts.map(\.origin) == [origin])
        #expect(await connection.prompts.count == 1)
        await session.close()
    }

    @Test(arguments: [false, true]) func emptyQueueAllowsFreshReturnAfterErrorOrContinue(reopen: Bool) async throws {
        var (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "rejected")])
        await connection.waitForPrompts(1)
        await connection.rejectTurn()
        while session.status != .idle { await Task.yield() }
        if reopen {
            await session.close()
            session = try await SessionController.history(id: session.session.id, store: store)
            connection = QueueConnection()
            try await session.reopen(connection: connection, client: .init(name: "test", version: "1"))
        }
        for index in 0..<2 {
            try await session.submit([.init(text: "fresh \(index)")])
            #expect(session.queuedPrompts.isEmpty)
            #expect(!session.queuePaused)
            if session.queuedPrompts.isEmpty {
                await connection.waitForPrompts((reopen ? 0 : 1) + index + 1)
                await connection.finish(.endTurn)
                while session.status != .idle { await Task.yield() }
            }
        }
        await session.close()
    }

    @Test func sendingThePausedQueueRestoresNormalReturn() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "retained")])
        try await session.stop()
        while session.status != .idle { await Task.yield() }
        try await session.submit([], intent: .now)
        await connection.waitForPrompts(2)
        #expect(!session.queuePaused)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(!restored.queuePaused)
        await connection.finish(.endTurn)
        while session.status != .idle { await Task.yield() }
        try await session.submit([.init(text: "fresh")])
        #expect(session.queuedPrompts.isEmpty)
        if session.queuedPrompts.isEmpty { await connection.waitForPrompts(3) }
        await session.close()
    }

    @Test(arguments: [false, true]) func injectedQueueResumesUnlessANewerStopWins(stop: Bool) async throws {
        let (session, connection, store, directory) = try await live(strategy: .inject)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "retained")])
        try await session.stop()
        while session.status != .idle { await Task.yield() }
        try await session.submit([.init(text: "draft")], intent: .now)
        await connection.waitForPrompts(2)
        #expect(session.queuePaused)
        let gate = QueueGate()
        await connection.suspendInjection(on: gate)
        let sending = Task { try await session.submit([], intent: .now) }
        await gate.waitUntilEntered()
        if stop { try await session.stop() }
        await gate.open()
        try await sending.value
        #expect(session.queuedPrompts.isEmpty)
        #expect(session.queuePaused == stop)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queuePaused == stop)
        if !stop {
            try await session.submit([.init(text: "next")])
            await connection.finish(.endTurn)
            await connection.waitForPrompts(3)
            #expect(await connection.prompts.last == [.init(text: "next")])
        }
        await session.close()
    }

    @Test func queueEditsOrderAndAttachmentsReplayAndDrainTogether() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let attachment = ACP.ContentBlock.resourceLink(.init(uri: "file:///tmp/a", name: "a"))
        try await session.submit([.init(text: "first"), attachment])
        try await session.submit([.init(text: "second")])
        let first = try #require(session.queuedPrompts.first)
        let second = try #require(session.queuedPrompts.last)
        let events = try await store.events(in: session.session.id)
        let additions = try events.suffix(2).map {
            #expect($0.event.kind == SessionEvent.queueAppendedKind)
            return try JSONDecoder().decode(QueuedPrompt.self, from: $0.event.payload)
        }
        #expect(additions == [first, second])
        try await session.updateQueuedPrompt(first.id, replacing: first.text, text: "edited")
        try await session.moveQueuedPrompt(second.id, to: 0)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queuedPrompts.map(\.id) == [second.id, first.id])
        #expect(restored.queuedPrompts.last?.content == [.init(text: "edited"), attachment])
        #expect(restored.queuePaused)
        await connection.finish(.endTurn)
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "second"), .init(text: "edited"), attachment])
        #expect(session.queuedPrompts.isEmpty)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await session.updateQueuedPrompt(first.id, replacing: first.text, text: "too late")
        }
        session.publishTranscript()
        let messages = session.transcript.items.compactMap(\.message)
        #expect(messages.suffix(2).map(\.localPromptID) == [second.id, first.id])
        #expect(messages.suffix(2).allSatisfy { $0.sentTogether })
        #expect(Set(session.transcript.items.map(\.id)).count == session.transcript.items.count)
        await session.close()
    }

    @Test func anOpenEditHoldsTheQueueUntilTheLastIsReleased() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        session.releaseQueue()
        #expect(session.queueEdits == 0)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        session.holdQueue()
        session.holdQueue()
        await connection.finish(.endTurn)
        while session.status != .idle { await Task.yield() }
        // A resume while held does not drain either, and a fresh Return queues behind the held entry.
        try await session.stop()
        try await session.resumeQueue()
        try await session.submit([.init(text: "later")])
        session.releaseQueue()
        for _ in 0..<20 { await Task.yield() }
        #expect(session.queuedPrompts.count == 2 && session.status == .idle)
        #expect(await connection.prompts.count == 1)
        session.releaseQueue()
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "queued"), .init(text: "later")])
        #expect(session.queuedPrompts.isEmpty && session.queueEdits == 0)
        await session.close()
    }

    @Test func onlyAQueueAboutToStartItsNextTurnIsDue() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!SessionSidebar.queueDue(session))
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        // A running turn keeps the row on the shelf by itself.
        #expect(!SessionSidebar.queueDue(session))
        session.holdQueue()
        await connection.finish(.endTurn)
        while session.status != .idle { await Task.yield() }
        // An open edit holds the queue: the session waits for the user, not for its next turn.
        #expect(session.queuedPrompts.count == 1 && !session.queuePaused)
        #expect(!SessionSidebar.queueDue(session))
        session.releaseQueue()
        // Released, the queue is due: its drain runs at the next suspension, and the row stays on the shelf until then.
        #expect(SessionSidebar.queueDue(session))
        await connection.waitForPrompts(2)
        try await session.submit([.init(text: "later")])
        try await session.stop()
        while session.status != .idle { await Task.yield() }
        // A paused queue waits for Resume.
        #expect(session.queuePaused && session.queuedPrompts.count == 1)
        #expect(!SessionSidebar.queueDue(session))
        await session.close()
    }

    @Test func anExplicitSendIgnoresTheHold() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        session.holdQueue()
        try await session.submit([], intent: .now)
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "queued")])
        #expect(session.queuedPrompts.isEmpty)
        await session.close()
    }

    @Test func manualStopAndRefusalRequireExplicitResume() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "later")])
        try await session.stop()
        #expect(await ends.next(isolation: #isolation)?.reason == .finished(.cancelled))
        #expect(session.queuePaused && session.queuedPrompts.count == 1)
        #expect(await connection.prompts.count == 1)
        try await session.resumeQueue()
        await connection.waitForPrompts(2)
        try await session.submit([.init(text: "after refusal")])
        await connection.finish(.refusal)
        #expect(await ends.next(isolation: #isolation)?.reason == .finished(.refusal))
        #expect(session.queuePaused && session.queuedPrompts.count == 1)
        await session.close()
    }

    @Test(arguments: [false, true]) func sendNowWithEmptyDraftSendsTheWholeQueue(working: Bool) async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        let attachment = ACP.ContentBlock.resourceLink(.init(uri: "file:///tmp/a", name: "a"))
        try await session.submit([.init(text: "first"), attachment])
        try await session.submit([.init(text: "second")])
        if !working {
            try await session.stop()
            while session.status != .idle { await Task.yield() }
        }
        let queued = session.queuedPrompts
        try await session.submit([.init(text: " \n")], intent: .now)
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "first"), attachment, .init(text: "second")])
        #expect(session.queuedPrompts.isEmpty)
        #expect(session.transcript.items.compactMap(\.message).suffix(2).map(\.localPromptID) == queued.map(\.id))
        await session.close()
    }

    @Test func sendNowRequiresContentAndAttachmentOnlyDraftLeavesTheQueue() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: SessionController.SessionError.emptyPrompt) {
            try await session.submit([], intent: .now)
        }
        #expect(await connection.prompts.isEmpty)
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        try await session.stop()
        while session.status != .idle { await Task.yield() }
        let queued = session.queuedPrompts
        let attachment = ACP.ContentBlock.resourceLink(.init(uri: "file:///tmp/a", name: "a"))
        try await session.submit([attachment], intent: .now)
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [attachment])
        #expect(session.queuedPrompts == queued)
        await session.close()
    }

    @Test(arguments: [false, true]) func sendNowUsesTheAdvertisedStrategy(all: Bool) async throws {
        for strategy in [ACP.SteeringStrategy.interruptAndSend, .inject] {
            let (session, connection, _, directory) = try await live(strategy: strategy)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await session.submit([.init(text: "start")])
            await connection.waitForPrompts(1)
            try await session.submit([.init(text: "queued")])
            try await session.submit([.init(text: "draft")], intent: all ? .allNow : .now)
            let expected: [ACP.ContentBlock] =
                all ? [.init(text: "queued"), .init(text: "draft")] : [.init(text: "draft")]
            if strategy == .inject {
                #expect(await connection.injections == [expected])
                #expect(await connection.cancellationCount == 0)
            } else {
                await connection.waitForPrompts(2)
                #expect(await connection.prompts.last == expected)
                #expect(await connection.cancellationCount == 1)
                #expect(session.transcript.items.contains { $0.interruption == .steered })
            }
            // Only a prompt that interrupted the running turn is a steer.
            let steers = session.transcript.items.compactMap(\.message).filter(\.isSteer).map(\.text)
            #expect(steers == (strategy == .inject ? [] : all ? ["queued", "draft"] : ["draft"]))
            #expect(session.queuedPrompts.count == (all ? 0 : 1))
            await session.close()
        }
    }

    @Test func aDrainedTurnReportsItsSourceAndRefusal() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        let origin = QueuedPrompt.Origin.delivery(taskID: UUID())
        let prompt = QueuedPrompt(content: [.init(text: "result")], origin: origin)
        try await session.log.append([try SessionEvent.queueChanged([prompt]).storedEvent()]).value
        try await session.resumeQueue()
        await connection.waitForPrompts(1)
        let id = try #require(session.runningTurnID)
        await connection.finish(.refusal)
        let end = try #require(await ends.next(isolation: #isolation))
        #expect(end.origin == origin && end.reason == .finished(.refusal))
        #expect(end.turnID == id && session.runningTurnID == nil)
        await session.close()
    }

    @Test func fatalFailureKeepsQueueAndContinueRequiresResume() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "kept")])
        await connection.breakTurn()
        #expect(await ends.next(isolation: #isolation)?.reason == .failed(String(describing: QueueFailure())))
        #expect(session.status == .failed)
        #expect(session.queuePaused && session.queuedPrompts.count == 1)
        await #expect(throws: SessionController.SessionError.invalidState) { try await session.resumeQueue() }
        await session.close()
        let continued = try await SessionController.history(id: session.session.id, store: store)
        let newConnection = QueueConnection()
        try await continued.reopen(connection: newConnection, client: .init(name: "test", version: "1"))
        #expect(continued.queuePaused && continued.queuedPrompts.count == 1)
        #expect(await newConnection.prompts.isEmpty)
        try await continued.resumeQueue()
        await newConnection.waitForPrompts(1)
        await continued.close()
    }

    @Test func turnStartTimeIsSetWhileATurnRunsAndClearedWhenItEnds() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(session.turnStartedAt == nil)
        let before = Date.now
        try await session.submit([.init(text: "first")])
        await connection.waitForPrompts(1)
        let started = try #require(session.turnStartedAt)
        #expect(started >= before && started <= .now)
        // A queued prompt does not restart the clock of the running turn.
        try await session.submit([.init(text: "second")])
        #expect(session.turnStartedAt == started)
        await connection.finish(.endTurn)
        await connection.waitForPrompts(2)
        #expect(try #require(session.turnStartedAt) >= started)
        let stop = Task { try await session.stop() }
        await connection.finish(.cancelled)
        try await stop.value
        while session.status == .running || session.status == .stopping { await Task.yield() }
        #expect(session.status == .idle && session.turnStartedAt == nil)
        await session.close()
    }

    @Test func promptErrorKeepsAttachmentsAndAllowsExplicitSendAndResume() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let attachment = ACP.ContentBlock.resourceLink(.init(uri: "file:///tmp/a", name: "a"))
        try await session.submit([.init(text: "retained"), attachment])
        let queued = session.queuedPrompts
        await connection.rejectTurn()
        while session.status == .running { await Task.yield() }
        try #require(session.status == .idle)
        #expect(session.queuePaused && session.queuedPrompts == queued)
        #expect(session.completedTurns == 0 && session.transcript.activeTurn == nil)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript == session.transcript && restored.queuePaused)
        try await session.submit([.init(text: "new draft")])
        #expect(await connection.prompts.count == 1)
        try await session.submit([.init(text: "send now")], intent: .now)
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "send now")])
        await connection.finish(.endTurn)
        while session.status == .running { await Task.yield() }
        #expect(session.queuePaused && session.queuedPrompts.map(\.text) == ["retained", "new draft"])
        try await session.resumeQueue()
        await connection.waitForPrompts(3)
        #expect(await connection.prompts.last == [.init(text: "retained"), attachment, .init(text: "new draft")])
        await session.close()
    }

    @Test(arguments: [false, true]) func promptErrorWaitsForCancellationBeforeSteeringOrStop(
        steering: Bool
    ) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let gate = QueueGate()
        let errorWrite = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .failed = event { return true }
                return false
            }) {
                await errorWrite.suspend()
            }
            return try await store.append(events, to: id)
        }
        await connection.suspendCancellation(on: gate)
        let operation = Task {
            if steering {
                try await session.submit([.init(text: "replacement")], intent: .now)
            } else {
                try await session.stop()
            }
        }
        await gate.waitUntilEntered()
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        var reported = false
        session.onTurnEnded = {
            reported = true
            continuation.yield($0)
        }
        await connection.rejectTurn()
        await errorWrite.waitUntilEntered()
        #expect(!reported)
        #expect(session.status == .stopping)
        #expect(await connection.prompts.count == 1)
        await errorWrite.open()
        // The result is committed and reported even though the wire cancel is still blocked.
        var ends = stream.makeAsyncIterator()
        let end = try #require(await ends.next(isolation: #isolation))
        #expect(end.reason == .failed(String(describing: RPCError.internalError("Rejected prompt"))))
        #expect(session.status == .stopping)
        await gate.open()
        try await operation.value
        if steering {
            await connection.waitForPrompts(2)
            #expect(await connection.prompts.last == [.init(text: "replacement")])
        } else {
            while session.status == .stopping { await Task.yield() }
            #expect(session.status == .idle && session.queuePaused)
        }
        await session.close()
    }

    @Test(arguments: [false, true]) func promptErrorWriteFailureOrCloseCannotRecoverToIdle(closing: Bool) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let gate = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .failed = event { return true }
                return false
            }) {
                await gate.suspend()
                if !closing { throw CocoaError(.fileWriteOutOfSpace) }
            }
            return try await store.append(events, to: id)
        }
        await connection.rejectTurn()
        await gate.waitUntilEntered()
        var ends: [TurnEnd] = []
        session.onTurnEnded = { ends.append($0) }
        let close = closing ? Task { await session.close() } : nil
        if closing { while session.status != .closed, !Task.isCancelled { await Task.yield() } }
        await gate.open()
        if let close {
            await close.value
            #expect(session.status == .closed && session.errorMessage == nil)
        } else {
            while session.status == .running { await Task.yield() }
            #expect(session.status == .failed && session.errorMessage != nil)
            await session.close()
        }
        #expect(ends.count == 1)
        let message = closing ? String(describing: RPCError.internalError("Rejected prompt")) : session.errorMessage
        #expect(ends.first?.reason == message.map(TurnEnd.Reason.failed))
    }

    @Test(arguments: [false, true]) func promptErrorCancelsPendingRequestsDurably(failResolution: Bool) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let agentID = try #require(session.session.agentSessionID)
        let permission = Task {
            await session.requestPermission(
                for: .init(toolCallId: "write"),
                options: [.init(optionId: "allow", name: "Allow", kind: .allowOnce)],
                in: agentID
            )
        }
        let input = Task {
            await session.requestInput(
                .init(message: "Name", mode: .form(.init(properties: [:])), scope: .session(agentID, toolCallId: nil))
            )
        }
        while session.pendingPermissions.isEmpty || session.pendingInputs.isEmpty { await Task.yield() }
        if failResolution {
            session.appendEvents = { events, id in
                if events.contains(where: {
                    guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else {
                        return false
                    }
                    switch event {
                    case .permissionResolved, .inputResolved: return true
                    default: return false
                    }
                }) {
                    throw RPCError.internalError("Persistence failure, not a prompt response")
                }
                return try await store.append(events, to: id)
            }
        }
        await connection.rejectTurn()
        #expect(await permission.value == .cancelled)
        #expect(await input.value.action == .cancel)
        while session.status == .running { await Task.yield() }
        #expect(session.status == (failResolution ? .failed : .idle))
        #expect(session.pendingPermissions.isEmpty && session.pendingInputs.isEmpty)
        if !failResolution {
            let restored = try await SessionController.restore(id: session.session.id, store: store)
            #expect(restored.transcript.unansweredPermissions.isEmpty && restored.transcript.unansweredInputs.isEmpty)
            #expect(restored.transcript.activeTurn == nil && restored.queuePaused)
        }
        await session.close()
    }

    @Test func promptErrorWaitsForPermissionAdmittedDuringItsWrite() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        let turn = Task { try await session.send([.init(text: "start")]) }
        await connection.waitForPrompts(1)
        let admission = QueueGate(), resolution = QueueGate()
        session.appendEvents = { events, id in
            for event in events {
                switch try JSONDecoder().decode(SessionEvent.self, from: event.payload) {
                case .permissionRequested: await admission.suspend()
                case .permissionResolved: await resolution.suspend()
                default: break
                }
            }
            return try await store.append(events, to: id)
        }
        let agentID = try #require(session.session.agentSessionID)
        let permission = Task {
            await session.requestPermission(
                for: .init(toolCallId: "write"),
                options: [.init(optionId: "allow", name: "Allow", kind: .allowOnce)],
                in: agentID
            )
        }
        await admission.waitUntilEntered()
        await connection.rejectTurn()
        while !session.queuePaused { await Task.yield() }
        await admission.open()
        await resolution.waitUntilEntered()
        #expect(session.status == .running)
        await resolution.open()
        #expect(await permission.value == .cancelled)
        await #expect(throws: RPCError.self) { try await turn.value }
        #expect(session.status == .idle && session.pendingPermissions.isEmpty)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript.unansweredPermissions.isEmpty)
        await session.close()
    }

    @Test func stopHoldsAReturnAlreadyWaitingForTheLog() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        let barrier = QueueGate()
        _ = session.log.run { await barrier.suspend() }
        await barrier.waitUntilEntered()
        var entered = false
        let submission = Task {
            entered = true
            try await session.submit([.init(text: "draft")])
        }
        try await waitUntil { entered }
        let stopping = Task { try await session.stop() }
        try await waitUntil { session.queuePaused }
        await barrier.open()
        try await submission.value
        try await stopping.value
        #expect(session.queuePaused && session.status == .idle)
        #expect(session.queuedPrompts.map(\.text) == ["draft"])
        #expect(await connection.prompts.isEmpty)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript == session.transcript)
        await session.close()
    }

    @Test(arguments: [false, true]) func aQueueEditUsesTheQueueAtItsReservedStep(closing: Bool) async throws {
        let (session, _, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        let draft = QueuedPrompt(content: [.init(text: "draft")])
        let result = QueuedPrompt(content: [.init(text: "result")], origin: .delivery(taskID: UUID()))
        try await session.log.append([SessionEvent.queueAppended(draft)]).value
        let barrier = QueueGate()
        _ = session.log.run { await barrier.suspend() }
        let incoming = session.log.append([try SessionEvent.queueAppended(result)])
        let edit = Task { try await session.updateQueuedPrompt(draft.id, replacing: draft.text, text: "edited") }
        await barrier.waitUntilEntered()
        try await waitUntil { session.log.tail != incoming }
        let close = closing ? Task { await session.close() } : nil
        if closing { try await waitUntil { session.status == .closed } }
        await barrier.open()
        try await edit.value
        await close?.value
        var edited = draft
        edited.content = [.init(text: "edited")]
        #expect(session.queuedPrompts == [edited, result])
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queuedPrompts == [edited, result])
        #expect(restored.transcript == session.transcript)
        await session.close()
    }

    /// Hold the old turn's final write (or the injection) to place a barrier before dequeue. A second writer
    /// reserves its step just before dequeue, or just after it with Stop, while the snapshot still waits.
    @Test(arguments: [false, true], [false, true])
    func dequeueKeepsAnEarlierAppendAndRespectsALaterStop(inject: Bool, stop: Bool) async throws {
        let (session, connection, store, directory) = try await live(strategy: inject ? .inject : .interruptAndSend)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        let queued = try #require(session.queuedPrompts.first)
        let gate = QueueGate()
        if inject {
            await connection.suspendInjection(on: gate)
        } else {
            session.appendEvents = { events, id in
                if events.contains(where: {
                    if case .finished = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) { return true }
                    return false
                }) {
                    await gate.suspend()
                }
                return try await store.append(events, to: id)
            }
        }
        let sending = Task { try await session.submit([], intent: .allNow) }
        await gate.waitUntilEntered()
        session.appendEvents = { try await store.append($0, to: $1) }
        let barrier = QueueGate()
        let blocked = session.log.run { await barrier.suspend() }
        let result = QueuedPrompt(content: [.init(text: "result")], origin: .delivery(taskID: UUID()))
        let append = try SessionEvent.queueAppended(result)
        let preceding = stop ? blocked : session.log.append([append])
        await gate.open()
        await barrier.waitUntilEntered()
        try await waitUntil { session.log.tail != preceding }
        if stop { _ = session.log.append([append]) }
        let stopping = stop ? Task { try await session.stop() } : nil
        if stop { try await waitUntil { session.status == .stopping } }
        await barrier.open()
        try await sending.value
        try await stopping?.value
        if stop { try await waitUntil { session.status == .idle } }
        #expect(session.queuePaused == stop)
        #expect(session.queuedPrompts == (stop && !inject ? [queued, result] : [result]))
        if inject {
            #expect(await connection.injections == [queued.content])
        } else if stop {
            #expect(await connection.prompts.count == 1)
        } else {
            await connection.waitForPrompts(2)
            #expect(await connection.prompts.last == queued.content)
        }
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript == session.transcript)
        await session.close()
    }

    @Test(arguments: [false, true])
    func acknowledgingAnInjectionPreservesAPromptRejection(rejectBeforeAcknowledgement: Bool) async throws {
        let (session, connection, store, directory) = try await live(strategy: .inject)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])

        let injection = QueueGate()
        await connection.suspendInjection(on: injection)
        let sending = Task { try await session.submit([], intent: .allNow) }
        await injection.waitUntilEntered()
        let gate = QueueGate()
        let barrier = session.log.run { await gate.suspend() }
        await gate.waitUntilEntered()
        if rejectBeforeAcknowledgement {
            await connection.rejectTurn()
            try await waitUntil { session.queuePaused }
            await injection.open()
        } else {
            await injection.open()
            try await waitUntil { session.log.tail != barrier }
            await connection.rejectTurn()
            try await waitUntil { session.queuePaused }
        }
        await gate.open()
        try await sending.value
        try await waitUntil { session.status == .idle }

        #expect(await connection.injections == [[.init(text: "queued")]])
        #expect(session.queuedPrompts.isEmpty && session.queuePaused)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queuedPrompts.isEmpty && restored.queuePaused)
        await session.close()
    }

    @Test func concurrentQueueChangesAndDeletionDoNotLoseMessages() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        async let first: Void = session.submit([.init(text: "first")])
        async let second: Void = session.submit([.init(text: "second")])
        _ = try await (first, second)
        #expect(Set(session.queuedPrompts.map(\.text)) == ["first", "second"])
        let removed = try #require(session.queuedPrompts.first)
        try await session.removeQueuedPrompt(removed.id)
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queuedPrompts == session.queuedPrompts)
        #expect(restored.queuedPrompts.count == 1)
        await #expect(throws: SessionController.SessionError.emptyPrompt) {
            try await session.submit([.init(text: " ")])
        }
        await #expect(throws: SessionController.SessionError.emptyPrompt) {
            try await session.updateQueuedPrompt(
                session.queuedPrompts[0].id,
                replacing: session.queuedPrompts[0].text,
                text: ""
            )
        }
        // A rejected edit leaves the log writable.
        try await session.removeQueuedPrompt(session.queuedPrompts[0].id)
        #expect(session.queuedPrompts.isEmpty)
        await session.close()
    }

    @Test(arguments: [false, true]) func failedAtomicDequeuePreservesTheQueueOnDisk(paused: Bool) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "retained")])
        if paused {
            try await session.stop()
            while session.status != .idle { await Task.yield() }
        }
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .promptMessage = event { return true }
                return false
            }) {
                throw QueueFailure()
            }
            return try await store.append(events, to: id)
        }
        if paused {
            await #expect(throws: QueueFailure.self) { try await session.submit([], intent: .allNow) }
        } else {
            await connection.finish(.endTurn)
        }
        while session.status != .failed { await Task.yield() }
        if !paused {
            try await waitUntil { session.queueError != nil }
            #expect(session.queueError?.details == String(describing: QueueFailure()))
        }
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queueError == nil)
        #expect(session.queuePaused && restored.queuePaused)
        let events = try await store.events(in: session.session.id)
        let committedUnpause = try events.contains(where: {
            guard $0.event.kind == SessionEvent.kind else { return false }
            return try JSONDecoder().decode(SessionEvent.self, from: $0.event.payload) == .queuePaused(false)
        })
        #expect(!committedUnpause)
        #expect(restored.queuedPrompts.map(\.text) == ["retained"])
        #expect(restored.transcript.items.compactMap(\.message).count == 1)
        #expect(await connection.prompts.count == 1)
        await session.close()
    }

    @Test func manualStopSupersedesSteeringWhileCancelIsPending() async throws {
        let (session, connection, _, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "retained")])
        let gate = QueueGate()
        await connection.suspendCancellation(on: gate)
        let steering = Task { try await session.submit([.init(text: "draft")], intent: .allNow) }
        await gate.waitUntilEntered()
        try await session.stop()
        await gate.open()
        await #expect(throws: SessionController.SessionError.invalidState) { try await steering.value }
        #expect(session.status == .idle && session.queuePaused)
        #expect(session.queuedPrompts.map(\.text) == ["retained"])
        #expect(await connection.prompts.count == 1)
        await session.close()
    }

    @Test func turnCompletionWaitsForAnAcceptedQueueAppend() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let gate = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: { $0.kind == SessionEvent.queueAppendedKind }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let submission = Task { try await session.submit([.init(text: "racing")]) }
        await gate.waitUntilEntered()
        await connection.finish(.endTurn)
        // Suspend only the accepted append; draining is the next queue transaction.
        session.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        try await submission.value
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "racing")])
        #expect(session.queuedPrompts.isEmpty)
        await session.close()
    }

    @Test func allNowCanSendOnlyTheQueueAndEmptyHistoryContinuesNormally() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "only queued")])
        try await session.stop()
        while session.status != .idle { await Task.yield() }
        try await session.submit([], intent: .allNow)
        await connection.waitForPrompts(2)
        #expect(!session.queuePaused && session.queuedPrompts.isEmpty)
        await session.close()
        let continued = try await SessionController.history(id: session.session.id, store: store)
        let reopened = QueueConnection()
        try await continued.reopen(connection: reopened, client: .init(name: "test", version: "1"))
        #expect(!continued.queuePaused)
        try await continued.submit([.init(text: "new")])
        await reopened.waitForPrompts(1)
        await continued.close()
    }

    @Test(arguments: ["stop", "finish", "error", "stop-error", "close"])
    func injectionPreparationSurvivesStopOrTurnCompletion(outcome: String) async throws {
        let stop = outcome.hasPrefix("stop")
        let (session, connection, store, directory) = try await live(strategy: .inject)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "retained")])
        let gate = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .injectionPrepared = event { return true }
                return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let steering = Task { await session.submit([.init(text: "draft")], intent: .allNow, origin: .user) }
        await gate.waitUntilEntered()
        let stopping: Task<Void, any Error>?
        if stop {
            stopping = Task { try await session.stop() }
            while session.status != .stopping { await Task.yield() }
            if outcome == "stop-error" { await connection.rejectTurn() }
        } else if outcome == "close" {
            stopping = Task { await session.close() }
            try await waitUntil { session.status == .closed }
        } else {
            stopping = nil
            if outcome == "error" { await connection.rejectTurn() } else { await connection.finish(.endTurn) }
            // The session sees the turn end when `prompt` returns to it; the preparation, once committed, must see that.
            await connection.waitForReturnedPrompts(1)
        }
        session.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        let disposition = await steering.value
        try await stopping?.value
        #expect(await connection.injections.isEmpty)
        if stop || outcome == "close" {
            #expect(disposition == .held)
            if stop {
                try await waitUntil { session.status == .idle }
                #expect(session.queuePaused)
            }
            #expect(await connection.prompts.count == 1)
            #expect(session.queuedPrompts.map(\.text) == ["retained", "draft"])
            #expect(session.transcript.items.compactMap(\.message).count == 1)
            let restored = try await SessionController.restore(id: session.session.id, store: store)
            #expect(restored.queuedPrompts == session.queuedPrompts)
        } else {
            await connection.waitForPrompts(2)
            #expect(session.status == .running)
            #expect(await connection.prompts.last == [.init(text: "retained"), .init(text: "draft")])
            #expect(session.queuedPrompts.isEmpty)
        }
        await session.close()
    }

    @Test func stopBeforeWirePromptRequeuesAndMarksComposedMessagesNotSent() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        try await session.stop()
        #expect(await ends.next(isolation: #isolation)?.reason == .finished(.cancelled))
        let gate = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .promptMessage = event { return true }
                return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let submission = Task { try await session.submit([.init(text: "draft")], intent: .allNow) }
        await gate.waitUntilEntered()
        let stopping = Task { try await session.stop() }
        while session.status != .stopping { await Task.yield() }
        let later = Task { try await session.submit([.init(text: "later")]) }
        session.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        try await submission.value
        try await stopping.value
        try await later.value
        #expect(await ends.next(isolation: #isolation)?.reason == .finished(.cancelled))
        #expect(await connection.prompts.count == 1)
        #expect(session.queuedPrompts.map(\.text) == ["queued", "draft", "later"])
        #expect(session.transcript.items.compactMap(\.message).suffix(2).allSatisfy { $0.notSent })
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.queuedPrompts == session.queuedPrompts)
        #expect(restored.transcript == session.transcript)
        await session.close()
    }

    @Test func aSaveWaitingBehindAnotherSaveChecksTheCommittedText() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "original")])
        let entry = try #require(session.queuedPrompts.first)
        let gate = QueueGate()
        session.appendEvents = { events, id in
            await gate.suspend()
            return try await store.append(events, to: id)
        }
        let first = Task { try await session.updateQueuedPrompt(entry.id, replacing: entry.text, text: "saved") }
        await gate.waitUntilEntered()
        var entered = false
        let second = Task {
            entered = true
            try await session.updateQueuedPrompt(entry.id, replacing: entry.text, text: "stale")
        }
        try await waitUntil { entered }
        #expect(session.queuedPrompts.first?.text == entry.text)
        session.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        try await first.value
        await #expect(throws: SessionController.SessionError.queueEditConflict) { try await second.value }
        #expect(session.queuedPrompts.first?.text == "saved")
        try await session.updateQueuedPrompt(entry.id, replacing: "saved", text: "next")
        #expect(session.queuedPrompts.first?.text == "next")
        await session.close()
    }

    @Test(arguments: [false, true]) func stopSupersedesEarlierOperationsWaitingBehindQueueCommit(
        resume: Bool
    ) async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "queued")])
        let gate = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .queueChanged = event { return true }
                return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let editing = Task {
            try await session.updateQueuedPrompt(session.queuedPrompts[0].id, replacing: "queued", text: "edited")
        }
        await gate.waitUntilEntered()
        var entered = false
        let operation = Task {
            entered = true
            if resume {
                try await session.resumeQueue()
            } else {
                try await session.submit([.init(text: "draft")], intent: .now)
            }
        }
        while !entered { await Task.yield() }
        let stopping = Task { try await session.stop() }
        while session.status != .stopping { await Task.yield() }
        session.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        try await editing.value
        try await stopping.value
        await #expect(throws: SessionController.SessionError.invalidState) { try await operation.value }
        while session.status != .idle { await Task.yield() }
        #expect(session.queuePaused)
        #expect(session.queuedPrompts.map(\.text) == ["edited"])
        #expect(await connection.prompts.count == 1)
        await session.close()
    }

    private func storedTurnEnds(in session: SessionController, store: PersistenceStore) async throws -> [SessionEvent] {
        let events = try await store.events(in: session.session.id)
        return try events.compactMap { stored -> SessionEvent? in
            guard stored.event.kind == SessionEvent.kind else { return nil }
            let event = try JSONDecoder().decode(SessionEvent.self, from: stored.event.payload)
            switch event {
            case .finished, .failed: return event
            default: return nil
            }
        }
    }

    @Test func aStopWriteFailurePreventsAnotherAppend() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let id = try #require(session.runningTurnID)
        let diskError = CocoaError(.fileWriteOutOfSpace)
        session.appendEvents = { events, sessionID in
            let decoded = try events.map { try JSONDecoder().decode(SessionEvent.self, from: $0.payload) }
            if decoded == [.stopRequested(id: id)] { throw diskError }
            // The pause is committed before stopRequested. A terminal write would be a second attempt.
            #expect(decoded == [.queuePaused(true)])
            return try await store.append(events, to: sessionID)
        }
        let error = await #expect(throws: CocoaError.self) { try await session.stop() }
        #expect(error?.code == .fileWriteOutOfSpace)
        let end = try #require(await ends.next(isolation: #isolation))
        let message = try #require(session.errorMessage)
        #expect(end.turnID == id && end.reason == .failed(message))
        #expect(try await storedTurnEnds(in: session, store: store).isEmpty)
        await session.close()
    }

    @Test func aPendingPromptRejectionIsRecordedWhenCancellationFails() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let id = try #require(session.runningTurnID)

        let cancel = QueueGate()
        await connection.suspendCancellation(on: cancel, failing: true)
        let stop = Task { try await session.stop() }
        await cancel.waitUntilEntered()
        let gate = QueueGate()
        let barrier = session.log.run { await gate.suspend() }
        await gate.waitUntilEntered()
        await connection.rejectTurn()
        while session.log.tail == barrier { await Task.yield() }
        await cancel.open()
        await #expect(throws: QueueFailure.self) { try await stop.value }
        await gate.open()

        let end = try #require(await ends.next(isolation: #isolation))
        let rejection = String(describing: RPCError.internalError("Rejected prompt"))
        #expect(end.turnID == id && end.reason == .failed(rejection))
        #expect(try await storedTurnEnds(in: session, store: store) == [.failed(id: id, message: rejection)])
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript.activeTurn == nil)
        await session.close()
    }

    @Test func aSecondStopCannotBlockRecordingTheFirstCancellationFailure() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let id = try #require(session.runningTurnID)
        let cancel = QueueGate()
        await connection.suspendCancellation(on: cancel, failing: true)
        let first = Task { try await session.stop() }
        await cancel.waitUntilEntered()

        // Reserve a second pause before the cancellation fails, but run it only after the failure.
        let gate = QueueGate()
        let barrier = session.log.run { await gate.suspend() }
        await gate.waitUntilEntered()
        let second = Task { try await session.stop() }
        while session.log.tail == barrier { await Task.yield() }
        await cancel.open()
        await #expect(throws: QueueFailure.self) { try await first.value }
        #expect(session.status == .failed)
        await gate.open()

        let end = try #require(await ends.next(isolation: #isolation))
        let message = String(describing: QueueFailure())
        #expect(end.turnID == id && end.reason == .failed(message))
        let terminal = try await storedTurnEnds(in: session, store: store)
        #expect(terminal == [.failed(id: id, message: message)])
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript.activeTurn == nil)
        await #expect(throws: QueueFailure.self) { try await second.value }
        #expect(await connection.cancellationCount == 1)
        await session.close()
    }

    @Test func rejectedInjectionKeepsPreparedDraftAndQueueForRecovery() async throws {
        let (session, connection, store, directory) = try await live(strategy: .inject)
        defer { try? FileManager.default.removeItem(at: directory) }
        var ends = turnEnds(session)
        try await session.submit([.init(text: "start")])
        await connection.waitForPrompts(1)
        let id = try #require(session.runningTurnID)
        try await session.submit([.init(text: "queued")])
        await connection.rejectInjection()
        await #expect(throws: ACP.SteeringError.injectionUnsupported) {
            try await session.submit([.init(text: "draft")], intent: .allNow)
        }
        let end = try #require(await ends.next(isolation: #isolation))
        let message = String(describing: ACP.SteeringError.injectionUnsupported)
        #expect(end.turnID == id && end.reason == .failed(message))
        let terminal = try await storedTurnEnds(in: session, store: store)
        #expect(terminal == [.failed(id: id, message: message)])
        #expect(session.status == .failed && session.queuePaused)
        #expect(session.queuedPrompts.map(\.text) == ["queued", "draft"])
        let restored = try await SessionController.restore(id: session.session.id, store: store)
        #expect(restored.transcript.activeTurn == nil)
        #expect(restored.queuedPrompts == session.queuedPrompts)
        #expect(restored.transcript.items.compactMap(\.message).count == 1)
        #expect(await connection.cancellationCount == 0)
        await session.close()
    }

    @Test func allNowIncludesMessagesReturnedByTheTurnItWaitsFor() async throws {
        let (session, connection, store, directory) = try await live()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await session.submit([.init(text: "working")])
        await connection.waitForPrompts(1)
        try await session.submit([.init(text: "original")])
        try await session.stop()
        while session.status != .idle { await Task.yield() }
        let gate = QueueGate()
        session.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .promptMessage = event { return true }
                return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let original = Task { try await session.submit([], intent: .allNow) }
        await gate.waitUntilEntered()
        let stopping = Task { try await session.stop() }
        while session.status != .stopping { await Task.yield() }
        let replacement = Task { try await session.submit([.init(text: "draft")], intent: .allNow) }
        session.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        try await original.value
        try await stopping.value
        try await replacement.value
        await connection.waitForPrompts(2)
        #expect(await connection.prompts.last == [.init(text: "original"), .init(text: "draft")])
        #expect(session.queuedPrompts.isEmpty)
        await session.close()
    }

}

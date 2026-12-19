import ACP
import ACPTesting
import AgentRuntime
import Foundation
import JSONRPC
import Observation
import Persistence
import Synchronization
import TestSupport
import Testing

@testable import AgenthesiaCore

private final class Fixture: Sendable {
    let directory: URL
    let store: PersistenceStore
    let project = ProjectRecord(name: "Test", rootPath: "/tmp/session-test")
    let agent = AgentInstallRecord(name: "Mock", executable: "MockAgent")

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "session-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try PersistenceStore(databaseURL: directory.appending(path: "history.sqlite"))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func seed() async throws -> SessionRecord {
        try await store.createProject(project)
        try await store.createAgentInstall(agent)
        return SessionRecord(
            projectID: project.id,
            agentInstallID: agent.id,
            workingDirectory: project.rootPath,
            baseRevision: String(repeating: "b", count: 40)
        )
    }

    @MainActor func live() async throws -> SessionController {
        let controller = SessionController(session: try await seed(), store: store)
        let (server, client) = InMemoryTransport.pair()
        Task { await EchoAgent().serve(server) }
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        return controller
    }
}

func rawUpdate(_ update: ACP.SessionUpdate, session: String = "s") throws -> Data {
    try JSONEncoder().encode(
        Message.notification(
            method: "session/update",
            params: try JSONValue(encoding: ACP.V1.SessionNotification(sessionId: session, update: update))
        )
    )
}

@Suite(.timeLimit(.minutes(1))) struct TranscriptTests {
    @Test func queueAppendsReplayAlongsideWholeQueueSnapshots() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let draft = QueuedPrompt(content: [.init(text: "draft")])
        // A queueChanged payload written before prompts had an origin.
        let legacy = """
            {"queueChanged":{"_0":[{"id":"\(draft.id)","content":[{"type":"text","text":"draft"}]}]}}
            """
        let message = QueuedPrompt(
            content: [.init(text: "see file"), .resourceLink(.init(uri: "file:///a", name: "a"))],
            origin: .session(id: UUID(), turnID: UUID())
        )
        let append = try SessionEvent.queueAppended(message)
        #expect(append.kind == "session.queueAppended")
        #expect(append.formatVersion == 1)
        #expect(try JSONDecoder().decode(QueuedPrompt.self, from: append.payload) == message)

        let events = [
            NewEvent(kind: "session.event", payload: Data(legacy.utf8)),
            try SessionEvent.queuePaused(true).storedEvent(),
            append,
            try SessionEvent.queueAppended(QueuedPrompt(id: draft.id, content: [.init(text: "stale")])),
        ]
        _ = try await fixture.store.append(events, to: session.id)
        var state = TranscriptState()
        for event in try await fixture.store.events(in: session.id) { try state.apply(event) }
        #expect(state.queuedPrompts == [draft, message])
        #expect(state.queuePaused && state.items.isEmpty && state.activeTurn == nil)
        #expect(state.unsupportedEvents == 0)

        // A snapshot replaces the queue. A removed id can be appended again.
        _ = try await fixture.store.append(
            [try SessionEvent.queueChanged([message]).storedEvent(), try SessionEvent.queueAppended(draft)],
            to: session.id
        )
        let restored = try await SessionController.restore(id: session.id, store: fixture.store).transcript
        #expect(restored.queuedPrompts == [message, draft])
        #expect(restored.sequence == 6 && restored.queuePaused)
    }

    @Test func queueReplaySkipsFutureVersionsButRejectsAMalformedPrompt() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let events = try await fixture.store.append(
            [2, 1].map { NewEvent(kind: "session.queueAppended", formatVersion: $0, payload: Data("{}".utf8)) },
            to: session.id
        )
        var state = TranscriptState()
        try state.apply(events[0])
        #expect(state.unsupportedEvents == 1)
        #expect(throws: DecodingError.self) { try state.apply(events[1]) }
        #expect(state.sequence == 1 && state.queuedPrompts.isEmpty)
    }

    @Test func accumulatesCommandOutputOutsideMeta() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        func chunk(_ key: String, _ data: String) -> ACP.Meta {
            [key: ["terminal_id": "x", "data": .string(data)]]
        }
        let updates: [ACP.SessionUpdate] = [
            // An update may precede its call; the call's own meta must survive output-only updates.
            .toolCallUpdate(.init(toolCallId: "t", meta: chunk("terminal_output_delta", "a\n"))),
            .toolCall(.init(toolCallId: "t", title: "Run", kind: .execute, meta: ["claudeCode": ["toolName": "Bash"]])),
            .toolCallUpdate(.init(toolCallId: "t", meta: chunk("terminal_output_delta", "b\n"))),
            .toolCallUpdate(.init(toolCallId: "t", meta: chunk("terminal_output", "c\n"))),
            .toolCallUpdate(.init(toolCallId: "t", meta: ["terminal_exit": ["exit_code": 2, "signal": .null]])),
            .toolCallUpdate(.init(toolCallId: "u", meta: ["terminal_exit": ["signal": "SIGTERM"]])),
            .toolCall(.init(toolCallId: "v", title: "Read", kind: .read, meta: ["terminal_output_delta": "bad"])),
        ]
        let events = try updates.map { NewEvent(kind: SessionEvent.updateKind, payload: try rawUpdate($0)) }
        var state = TranscriptState()
        for event in try await fixture.store.append(events, to: session.id) { try state.apply(event) }
        let run = try #require(state.items.first { $0.toolCall?.toolCallId == "t" })
        #expect(String(decoding: try #require(run.commandOutput).output.bytes, as: UTF8.self) == "a\nb\nc\n")
        #expect(run.commandOutput?.exit == .init(exitCode: 2, signal: nil))
        #expect(run.toolCall?.meta == ["claudeCode": ["toolName": "Bash"]])
        let killed = try #require(state.items.first { $0.toolCall?.toolCallId == "u" })
        #expect(killed.commandOutput?.exit == .init(exitCode: nil, signal: "SIGTERM"))
        // A malformed chunk adds nothing.
        #expect(state.items.first { $0.toolCall?.toolCallId == "v" }?.commandOutput?.output.bytes.isEmpty == true)
    }

    @Test func boundsCommandOutputToTheNewestBytes() {
        var output = TranscriptState.CommandOutput()
        let limit = TranscriptState.CommandOutput.byteLimit
        output.apply(["terminal_output_delta": ["data": .string(String(repeating: "a", count: limit))]])
        #expect(!output.output.truncated)
        output.apply(["terminal_output_delta": ["data": "bc"]])
        #expect(output.output.truncated && output.output.bytes.count == limit)
        #expect(output.output.bytes.suffix(3) == Data("abc".utf8).suffix(3))
        #expect(output.output.bytes.prefix(1) == Data("a".utf8))
    }

    @Test func aThoughtLastsUntilAnotherItemOrTheEndOfItsTurn() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        func at(_ seconds: TimeInterval, _ update: ACP.SessionUpdate) throws -> NewEvent {
            NewEvent(kind: SessionEvent.updateKind, payload: try rawUpdate(update), timestamp: start + seconds)
        }
        let turn = UUID()
        let events = [
            try SessionEvent.prompt(id: turn, content: [.init(text: "Hi")]).storedEvent(),
            try at(1, .agentThoughtChunk(.init(content: .init(text: "Plan")))),
            try at(3, .agentThoughtChunk(.init(content: .init(text: " more")))),
            // Updates that are not items do not end a thought.
            try at(5, .usage(.init(used: 10, size: 100))),
            try at(13, .agentMessageChunk(.init(content: .init(text: "Answer")))),
            try at(14, .agentThoughtChunk(.init(content: .init(text: "Again")))),
            NewEvent(
                kind: SessionEvent.kind,
                payload: try JSONEncoder().encode(SessionEvent.finished(id: turn, reason: .endTurn)),
                timestamp: start + 20
            ),
            // After its turn ended, nothing extends a thought.
            NewEvent(
                kind: SessionEvent.kind,
                payload: try JSONEncoder().encode(SessionEvent.queuePaused(true)),
                timestamp: start + 90
            ),
        ]
        var state = TranscriptState()
        for event in try await fixture.store.append(events, to: session.id) { try state.apply(event) }
        let messages = state.items.compactMap(\.message)
        #expect(messages.map(\.role) == [.user, .thought, .assistant, .thought])
        #expect(state.lastAgentMessage(in: turn) == "Answer")
        #expect(messages[1].thoughtStart == start + 1)
        #expect(messages.map(\.thoughtDuration) == [0, 12, 0, 6])
        #expect(messages[0].thoughtStart == nil && messages[2].thoughtEnd == nil)
    }

    @Test func aTurnThatEndsOnItsOwnKnowsHowLongItTook() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        func at(_ seconds: TimeInterval, _ event: SessionEvent) throws -> NewEvent {
            NewEvent(kind: SessionEvent.kind, payload: try JSONEncoder().encode(event), timestamp: start + seconds)
        }
        let (done, together, stopped, steered, failed) = (UUID(), UUID(), UUID(), UUID(), UUID())
        let prompt = QueuedPrompt(content: [.init(text: "Go")])
        let events = [
            try at(0, .prompt(id: done, content: [.init(text: "Hi")])),
            try at(63, .finished(id: done, reason: .endTurn)),
            // A turn of prompts sent together starts with the first of them.
            try at(100, .promptMessage(prompt: prompt, turnID: together, startsTurn: true, sentTogether: true)),
            try at(101, .promptMessage(prompt: prompt, turnID: together, startsTurn: false, sentTogether: true)),
            try at(112, .finished(id: together, reason: .endTurn)),
            try at(200, .prompt(id: stopped, content: [.init(text: "Hi")])),
            try at(201, .stopRequested(id: stopped)),
            try at(202, .finished(id: stopped, reason: .cancelled)),
            try at(300, .prompt(id: steered, content: [.init(text: "Hi")])),
            try at(301, .stopRequested(id: steered)),
            try at(301, .interrupted(id: steered)),
            try at(302, .finished(id: steered, reason: .cancelled)),
            try at(400, .prompt(id: failed, content: [.init(text: "Hi")])),
            try at(401, .failed(id: failed, message: "Overloaded")),
        ]
        var state = TranscriptState()
        for event in try await fixture.store.append(events, to: session.id) { try state.apply(event) }
        // Stopped, steered and failed turns have no time: their work never folds.
        #expect(state.finishedTurns == [done: 63, together: 12])
    }

    @Test func replayMessagesToolsAndMetadata() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let turn = UUID()
        let updates: [ACP.SessionUpdate] = [
            .agentThoughtChunk(.init(content: .init(text: "Thinking"))),
            .agentMessageChunk(.init(content: .init(text: "Hello "))),
            .agentMessageChunk(.init(content: .init(text: "world"))),
            .toolCall(.init(toolCallId: "t", title: "Read", kind: .read, status: .pending)),
            .toolCallUpdate(.init(toolCallId: "t", status: .completed, content: [])),
            .toolCallUpdate(.init(toolCallId: "orphan", status: .failed)),
            .sessionInfo(.init(title: "Title")),
            .sessionInfo(.init()),
            .usage(.init(used: 10, size: 100)),
            .unknown(["sessionUpdate": "future"]),
        ]
        var events = [try SessionEvent.prompt(id: turn, content: [.init(text: "Hi")]).storedEvent()]
        events += try updates.map { NewEvent(kind: SessionEvent.updateKind, payload: try rawUpdate($0)) }
        events.append(try SessionEvent.finished(id: turn, reason: .endTurn).storedEvent())
        events.append(NewEvent(kind: "future", formatVersion: 4, payload: Data("{}".utf8)))
        // An Unsettle is known and changes nothing in the transcript (ADR-0050).
        events.append(SessionUnsettled.storedEvent())
        let stored = try await fixture.store.append(events, to: session.id)
        var state = TranscriptState()
        for event in stored { try state.apply(event) }
        #expect(state.items.compactMap { $0.message?.text } == ["Hi", "Thinking", "Hello world"])
        #expect(state.items.compactMap(\.toolCall).map(\.status) == [.completed, .failed])
        #expect(state.items.compactMap(\.toolCall).first?.title == "Read")
        #expect(state.title == "Title")
        // The agent's title wins over the first prompt as the default merge message.
        #expect(state.mergeMessage == "Title")
        #expect(state.usage?.used == 10)
        #expect(state.lastStopReason == .endTurn)
        #expect(state.activeTurn == nil)
        #expect(state.unsupportedEvents == 2)
        #expect(throws: TranscriptState.ReplayError.self) { try state.apply(stored[0]) }
    }

    @Test func earlyToolUpdatesSurviveTheFullToolCall() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let location = ACP.ToolCallLocation(path: "/tmp/a.swift", line: 3)
        let updates: [ACP.SessionUpdate] = [
            .toolCallUpdate(.init(toolCallId: "t", status: .inProgress, locations: [location])),
            .toolCallUpdate(.init(toolCallId: "u", status: .failed)),
            .toolCall(.init(toolCallId: "t", title: "Read", kind: .read)),
            .toolCallUpdate(.init(toolCallId: "t", content: [.content(.init(content: .init(text: "body")))])),
        ]
        let stored = try await fixture.store.append(
            try updates.map { NewEvent(kind: SessionEvent.updateKind, payload: try rawUpdate($0)) },
            to: session.id
        )
        var state = TranscriptState()
        for event in stored { try state.apply(event) }
        let tools = state.items.compactMap(\.toolCall)
        #expect(tools.map(\.toolCallId) == ["t", "u"])
        #expect(tools[0].title == "Read")
        #expect(tools[0].kind == .read)
        #expect(tools[0].status == .inProgress)
        #expect(tools[0].locations == [location])
        #expect(tools[0].content == [.content(.init(content: .init(text: "body")))])
        // A call known only from updates has no title yet; the UI must not present its identifier as one.
        #expect(tools[1].title.isEmpty)
    }

    @Test func chunkBoundariesRespectRolesMessageIDsAndAttachments() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let updates: [ACP.SessionUpdate] = [
            .agentMessageChunk(.init(content: .init(text: "A"), messageId: "a")),
            .agentMessageChunk(.init(content: .init(text: "B"), messageId: "b")),
            .agentMessageChunk(.init(content: .init(text: "C"), messageId: "a")),
            .agentMessageChunk(.init(content: .image(.init(data: "AA==", mimeType: "image/png")), messageId: "a")),
            .userMessageChunk(.init(content: .init(text: "User "))),
            .userMessageChunk(.init(content: .init(text: "chunk"))),
            .agentThoughtChunk(.init(content: .init(text: "Thought"))),
        ]
        let events = try await fixture.store.append(
            try updates.map { NewEvent(kind: SessionEvent.updateKind, payload: try rawUpdate($0)) },
            to: session.id
        )
        var state = TranscriptState()
        for event in events { try state.apply(event) }
        #expect(state.items.compactMap { $0.message?.text } == ["AC", "B", "User chunk", "Thought"])
        #expect(state.items[0].message?.content.count == 2)
        #expect(state.items.map(\.id) == [1, 2, 5, 7])
    }
}

/// A suspended append makes interleavings deterministic without timing sleeps.
private actor Gate {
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

@MainActor @Suite(.timeLimit(.minutes(1))) struct SessionControllerTests {
    @Test func liveAndReplayMatchAfterEchoAndFailure() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        #expect(controller.status == .idle)
        #expect(controller.session.baseRevision == String(repeating: "b", count: 40))
        try await controller.send([.init(text: "hello")])
        #expect(controller.transcript.items.compactMap { $0.message?.text } == ["hello", "Echo: hello"])
        #expect(controller.transcript.lastStopReason == .endTurn)
        await #expect(throws: (any Error).self) { try await controller.send([.init(text: "fail")]) }
        try #require(controller.status == .idle)
        #expect(controller.errorMessage == nil)
        #expect(controller.queuePaused && controller.transcript.queuePaused)
        #expect(controller.completedTurns == 1)
        #expect(controller.transcript.activeTurn == nil)
        #expect(controller.transcript.items.last?.notice != nil)
        let agentID = controller.session.agentSessionID
        try await controller.send([.init(text: "after failure")])
        #expect(controller.session.agentSessionID == agentID)
        #expect(controller.transcript.items.last?.message?.text == "Echo: after failure")
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.status == .readOnly)
        #expect(replay.session.baseRevision == controller.session.baseRevision)
        #expect(replay.transcript == controller.transcript)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await replay.send([.init(text: "no")])
        }
        await controller.close()
    }

    @Test(arguments: [-32603, -32001, nil] as [Int?])
    func promptResponseErrorsRecoverButMalformedResultsFail(code: Int?) async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        var steps: [Scenario.Step] = [
            .expectRequest(method: "initialize", response: .result(["protocolVersion": 1])),
            .expectRequest(method: "session/new", response: .result(["sessionId": "s"])),
            .expectRequest(
                method: "session/prompt",
                response: code.map { .error(.init(code: $0, message: "Turn rejected")) }
                    ?? .result(["stopReason": 1])
            ),
        ]
        if code != nil {
            steps.append(.expectRequest(method: "session/prompt", response: .result(["stopReason": "end_turn"])))
        }
        let agent = ScenarioAgent(scenario: Scenario(steps), transport: server)
        let run = Task { await agent.run() }
        try await controller.start(
            connection: await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller),
            client: .init(name: "test", version: "1")
        )
        await #expect(throws: (any Error).self) { try await controller.send([.init(text: "first")]) }
        #expect(controller.status == (code == nil ? .failed : .idle))
        if code != nil { try await controller.send([.init(text: "second")]) }
        #expect(await run.value == nil)
        await controller.close()
    }

    @Test func theFirstPromptNamesAnUntitledSessionOnce() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        #expect(controller.session.title == nil)
        try await controller.send([.init(text: "\n  Fix the build\nand then the tests")])
        #expect(controller.session.title == "Fix the build")
        #expect(try await fixture.store.session(id: controller.session.id)?.title == "Fix the build")
        try await controller.send([.init(text: "Something else entirely")])
        #expect(controller.session.title == "Fix the build")
        let restored = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(restored.session.title == "Fix the build")
        await controller.close()
    }

    @Test func theAgentsTitleWinsOverThePromptAndIsStored() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let id = try #require(controller.session.agentSessionID)
        try await controller.send([.init(text: "Fix the build")])
        #expect(controller.session.title == "Fix the build")
        await controller.sessionUpdate(
            .sessionInfo(.init(title: "Repair CI")),
            in: id,
            rawNotification: try rawUpdate(.sessionInfo(.init(title: "Repair CI")), session: id)
        )
        #expect(controller.session.title == "Repair CI")
        #expect(try await fixture.store.session(id: controller.session.id)?.title == "Repair CI")
        try await controller.send([.init(text: "Next question")])
        #expect(controller.session.title == "Repair CI")
        await controller.close()

        // A title that arrives before any prompt is kept; whitespace-only titles are ignored.
        let earlyFixture = try Fixture()
        let early = try await earlyFixture.live()
        let earlyID = try #require(early.session.agentSessionID)
        for title in ["Early title", "  "] {
            await early.sessionUpdate(
                .sessionInfo(.init(title: title)),
                in: earlyID,
                rawNotification: try rawUpdate(.sessionInfo(.init(title: title)), session: earlyID)
            )
        }
        try await early.send([.init(text: "A prompt")])
        #expect(early.session.title == "Early title")
        await early.close()
    }

    @Test func attachmentOnlyPromptsLeaveTheSessionUntitled() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        try await controller.send([.resourceLink(.init(uri: "file:///tmp/a", name: "a"))])
        #expect(controller.session.title == nil)
        await controller.close()
    }

    @Test func recordsBytesExactlyAndPublishesOnlyAtFrameBoundary() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let id = try #require(controller.session.agentSessionID)
        let raw = Data(
            """
            { "jsonrpc":"2.0", "method":"session/update", "params":{"sessionId":"\(id)",
              "update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hi"},
              "future":9007199254740993.123456789},"vendor":true},"extra":"untouched" }
            """.utf8
        )
        let changed = Mutex(0)
        withObservationTracking {
            _ = controller.transcript
        } onChange: {
            changed.withLock { $0 += 1 }
        }
        for _ in 0..<3 {
            await controller.sessionUpdate(
                .agentMessageChunk(.init(content: .init(text: "Hi"))),
                in: id,
                rawNotification: raw
            )
        }
        #expect(controller.transcript.items.isEmpty)
        #expect(changed.withLock { $0 } == 0)
        controller.publishTranscript()
        #expect(changed.withLock { $0 } == 1)
        #expect(controller.transcript.items.first?.message?.text == "HiHiHi")
        let events = try await fixture.store.events(in: controller.session.id)
        #expect(events.dropFirst().allSatisfy { $0.event.payload == raw })
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func stopWhilePromptIsBeingCommittedNeverSendsIt() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.contains(where: {
                guard let local = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .prompt = local { return true }; return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let send = Task { try await controller.send([.init(text: "never sent")]) }
        await gate.waitUntilEntered()
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await controller.send([.init(text: "busy")])
        }
        let stop = Task { try await controller.stop() }
        // Let stop enter the controller before releasing the prompt write.
        while controller.status != .stopping { await Task.yield() }
        await gate.open()
        try await stop.value
        try await send.value
        #expect(controller.status == .idle)
        #expect(controller.transcript.lastStopReason == .cancelled)
        // The prompt, and the divider that ends the stopped turn.
        #expect(controller.transcript.items.count == 2 && controller.transcript.items[1].interruption == .stopped)
        let events = try await store.events(in: controller.session.id)
        #expect(events.map(\.sequence) == [1, 2, 3, 4, 5])
        #expect(controller.queuePaused && controller.transcript.queuePaused)
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func diskFailureStopsSessionWithoutPublishingUncommittedText() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let before = controller.transcript
        controller.appendEvents = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        await #expect(throws: (any Error).self) { try await controller.send([.init(text: "not saved")]) }
        #expect(controller.status == .failed)
        #expect(controller.errorMessage != nil)
        #expect(controller.transcript == before)
        #expect(try await fixture.store.events(in: controller.session.id).count == 1)
        await controller.close()
    }

    @Test func missingRawDataFailsInsteadOfReencoding() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        await controller.sessionUpdate(
            .agentMessageChunk(.init(content: .init(text: "lost fields"))),
            in: try #require(controller.session.agentSessionID)
        )
        #expect(controller.status == .failed)
        #expect(controller.transcript.items.isEmpty)
        await controller.close()
    }

    @Test func restoresMoreThanOnePageAndShowsUnfinishedTurn() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let id = UUID()
        let events =
            [try SessionEvent.prompt(id: id, content: [.init(text: "hello")]).storedEvent()]
            + (0..<1001).map { _ in NewEvent(kind: "future", payload: Data("{}".utf8)) }
        _ = try await fixture.store.append(events, to: session.id)
        let restored = try await SessionController.restore(id: session.id, store: fixture.store)
        #expect(restored.transcript.sequence == 1002)
        #expect(restored.transcript.activeTurn == id)
        #expect(restored.status == .readOnly)
        await #expect(throws: SessionController.SessionError.sessionNotFound) {
            try await SessionController.restore(id: UUID(), store: fixture.store)
        }
    }
}

extension SessionControllerTests {
    @Test func cancellationKeepsLateChunksAndForcesFinalPublication() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let update: @Sendable (String) -> JSONValue = { text in
            [
                "sessionId": "s",
                "update": [
                    "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)],
                ],
            ]
        }
        let agent = ScenarioAgent(
            scenario: Scenario([
                .expectRequest(method: "initialize", response: .result(["protocolVersion": 1])),
                .expectRequest(method: "session/new", response: .result(["sessionId": "s"])),
                .expectRequest(method: "session/prompt", response: nil, deferAs: "turn"),
                .sendNotification(method: "session/update", params: update("before")),
                .expectNotification(method: "session/cancel"),
                .sendNotification(method: "session/update", params: update("after")),
                .respond(to: "turn", response: .result(["stopReason": "cancelled"])),
            ]),
            transport: server
        )
        let agentRun = Task { await agent.run() }
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        let (notifications, received) = AsyncStream<Void>.makeStream()
        let store = fixture.store
        controller.appendEvents = { events, id in
            let stored = try await store.append(events, to: id)
            if events.contains(where: { $0.kind == SessionEvent.updateKind }) { received.yield(()) }
            return stored
        }
        let turn = Task { try await controller.send([.init(text: "go")]) }
        var iterator = notifications.makeAsyncIterator()
        _ = await iterator.next()
        try await controller.stop()
        try await turn.value
        #expect(await agentRun.value == nil)
        #expect(controller.status == .idle)
        // Late chunks join the message before the divider that ends the stopped turn.
        #expect(controller.transcript.items.dropLast().last?.message?.text == "beforeafter")
        #expect(controller.transcript.items.last?.interruption == .stopped)
        #expect(controller.transcript.lastStopReason == .cancelled)
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func toolCallsUpdateInPlaceAndReplayIdentically() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        try await controller.send([.init(text: "tools")])
        let items = controller.transcript.items
        let tools = items.compactMap(\.toolCall)
        #expect(tools.map(\.toolCallId) == ["search", "test", "edit"])
        #expect(tools.map(\.status) == [.completed, .failed, .completed])
        #expect(tools[0].title == "Search for TODO")
        let test = try #require(items.first { $0.toolCall?.toolCallId == "test" })
        #expect(
            String(decoding: try #require(test.commandOutput).output.bytes, as: UTF8.self).hasSuffix(
                "FAILED testParse\n"
            )
        )
        #expect(test.commandOutput?.exit == .init(exitCode: 1, signal: nil))
        #expect(tools[0].locations == [.init(path: "Sources")])
        #expect(tools[2].content?.contains(.unknown(["type": "future", "value": 1])) == true)
        // Cards keep their position while the answer streams after them.
        let firstTool = try #require(items.firstIndex { $0.toolCall != nil })
        #expect(firstTool < (try #require(items.firstIndex { $0.message?.role == .assistant })))
        #expect(items.filter { $0.message?.role == .assistant }.count == 1)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func failingStreamWriteDoesNotPublishFailedChunk() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.contains(where: { $0.kind == SessionEvent.updateKind }) { throw CocoaError(.fileWriteOutOfSpace) }
            return try await store.append(events, to: id)
        }
        await #expect(throws: (any Error).self) { try await controller.send([.init(text: "hello")]) }
        #expect(controller.status == .failed)
        #expect(controller.transcript.items.compactMap { $0.message?.text } == ["hello"])
        #expect(controller.transcript.activeTurn != nil)
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func startupNotificationsAndNormalizedSettingsSurviveReplay() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let scenario = Scenario([
            .expectRequest(method: "initialize", response: .result(["protocolVersion": 1])),
            .expectRequest(method: "session/new", response: nil, deferAs: "new"),
            .sendNotification(
                method: "session/update",
                params: [
                    "sessionId": "s", "update": ["sessionUpdate": "session_info_update", "title": "Early title"],
                ]
            ),
            .respond(
                to: "new",
                response: .result([
                    "sessionId": "s",
                    "modes": [
                        "currentModeId": "ask",
                        "availableModes": [
                            ["id": "ask", "name": "Ask"], ["id": "code", "name": "Code"],
                        ],
                    ],
                ])
            ),
            .expectRequest(method: "session/prompt", response: nil, deferAs: "turn"),
            .sendNotification(
                method: "session/update",
                params: [
                    "sessionId": "s", "update": ["sessionUpdate": "current_mode_update", "currentModeId": "code"],
                ]
            ),
            .respond(to: "turn", response: .result(["stopReason": "end_turn"])),
        ])
        let agent = ScenarioAgent(scenario: scenario, transport: server)
        let run = Task { await agent.run() }
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        #expect(controller.transcript.title == "Early title")
        #expect(controller.title == "Early title")
        try await controller.send([.init(text: "go")])
        #expect(await run.value == nil)
        #expect(controller.transcript.currentModeID == "code")
        guard case .select(let mode, _) = controller.transcript.configOptions.first?.value else {
            Issue.record("Expected mode option"); return
        }
        #expect(mode == "code")
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func realMockAgentProcessRoundTrip() async throws {
        let fixture = try Fixture()
        let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let candidates = [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"].map {
            package.appending(path: $0)
        }
        let binary = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path()) })
        var environment = ProcessInfo.processInfo.environment
        if environment["LLVM_PROFILE_FILE"] == nil {
            environment["LLVM_PROFILE_FILE"] = fixture.directory.appending(path: "mock-%p.profraw").path()
        }
        let process = try AgentProcess(launching: .init(executable: binary.path(), environment: environment))
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let connection = await ACP.V1.AgentConnectionAdapter(transport: process.transport, delegate: controller)
        do {
            try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
            try await controller.send([.init(text: "hello process")])
            #expect(controller.transcript.items.last?.message?.text == "Echo: hello process")
            let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
            #expect(replay.transcript == controller.transcript)
        } catch {
            await controller.close()
            _ = await process.terminate()
            throw error
        }
        await controller.close()
        #expect(await process.waitForExit() == .exited(0))
    }
}

extension SessionControllerTests {
    @Test func cancellingAWaitingUITaskDoesNotCancelItsOwnedTurn() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.contains(where: {
                guard let local = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .prompt = local { return true }; return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let waiter = Task { try await controller.send([.init(text: "still running")]) }
        await gate.waitUntilEntered()
        waiter.cancel()
        await gate.open()
        try await waiter.value
        #expect(controller.status == .idle)
        #expect(controller.transcript.items.last?.message?.text == "Echo: still running")
        await controller.close()
    }

    @Test func closeWaitsForAPromptWriteAndKeepsReplayConsistent() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.contains(where: {
                guard let local = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .prompt = local { return true }; return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let send = Task { try await controller.send([.init(text: "closing")]) }
        await gate.waitUntilEntered()
        let closing = Task { await controller.close() }
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        await gate.open()
        await closing.value
        await #expect(throws: (any Error).self) { try await send.value }
        #expect(controller.status == .closed)
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript == controller.transcript)
        #expect(replay.transcript.activeTurn == nil)
    }
}

extension SessionControllerTests {
    @Test func undecodableUpdateIsPersistedAndReplayContinues() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let raw = Data(
            """
            { "jsonrpc":"2.0", "method":"session/update", "params":{"sessionId":"s", "update":{
            "sessionUpdate":"agent_message_chunk", "content":{"type":"text","text":123},
            "future":9007199254740993.123456789}} }
            """.utf8
        )
        var router = Router()
        router.on(ACP.V1.Method.Initialize.self) { _ in .init(protocolVersion: 1) }
        router.on(ACP.V1.Method.NewSession.self) { _ in .init(sessionId: "s") }
        router.on(ACP.V1.Method.Prompt.self) { _ in
            try await server.send(raw)
            try await server.send(rawUpdate(.agentMessageChunk(.init(content: .init(text: "Still here")))))
            return .init(stopReason: .endTurn)
        }
        let peer = Connection(transport: server)
        await peer.start(handler: router)
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        try await controller.send([.init(text: "go")])
        #expect(controller.status == .idle)
        #expect(controller.transcript.unsupportedEvents == 1)
        #expect(controller.transcript.items.last?.message?.text == "Still here")
        let events = try await fixture.store.events(in: controller.session.id)
        #expect(events[2].event.payload == raw)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func closingARunningTurnRecordsCancellation() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let (updates, received) = AsyncStream<Void>.makeStream()
        let store = fixture.store
        controller.appendEvents = { events, id in
            let stored = try await store.append(events, to: id)
            if events.contains(where: { $0.kind == SessionEvent.updateKind }) { received.yield(()) }
            return stored
        }
        let turn = Task { try await controller.send([.init(text: "slow")]) }
        var iterator = updates.makeAsyncIterator()
        _ = await iterator.next()
        await controller.close()
        await #expect(throws: CancellationError.self) { try await turn.value }
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript.lastStopReason == .cancelled)
        #expect(replay.transcript.activeTurn == nil)
        #expect(!replay.transcript.items.contains { $0.notice != nil })
        #expect(controller.errorMessage == nil)
    }

    @Test func closeDuringInitializationCancelsStartup() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let gate = Gate()
        var router = Router()
        router.on(ACP.V1.Method.Initialize.self) { _ in
            await gate.suspend()
            return .init(protocolVersion: 1)
        }
        let peer = Connection(transport: server)
        await peer.start(handler: router)
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        let start = Task {
            try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        }
        await gate.waitUntilEntered()
        await controller.close()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(controller.status == .closed)
        #expect(controller.errorMessage == nil)
        await peer.close()
    }

    @Test(arguments: [false, true]) func sessionCreationFailureSurvivesClose(closing: Bool) async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let gate = Gate()
        let diskError = CocoaError(.fileWriteOutOfSpace)
        controller.createSession = { _ in
            await gate.suspend()
            throw diskError
        }
        controller.appendEvents = { _, _ in
            Issue.record("Startup events must not be written after session creation fails")
            return []
        }
        let (server, client) = InMemoryTransport.pair()
        Task { await EchoAgent().serve(server) }
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        let start = Task {
            try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        }
        await gate.waitUntilEntered()
        if closing { await controller.close() }
        await gate.open()
        do {
            try await start.value
            Issue.record("Expected the session creation error")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
            #expect(controller.errorMessage == String(describing: error))
        }
        #expect(controller.status == (closing ? .closed : .failed))
        #expect(controller.transcript.sequence == 0)
        #expect(try await fixture.store.session(id: controller.session.id) == nil)
        await controller.close()
    }

    @Test(arguments: [false, true]) func closeDuringStartupWritePreservesDiskFailure(failing: Bool) async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let store = fixture.store
        let gate = Gate()
        controller.appendEvents = { events, id in
            await gate.suspend()
            if failing { throw CocoaError(.fileWriteOutOfSpace) }
            return try await store.append(events, to: id)
        }
        let (server, client) = InMemoryTransport.pair()
        Task { await EchoAgent().serve(server) }
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        let start = Task {
            try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        }
        await gate.waitUntilEntered()
        let closing = Task { await controller.close() }
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        await gate.open()
        await closing.value
        do {
            try await start.value
            Issue.record("Expected startup to throw after close")
        } catch {
            if failing {
                #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
            } else {
                #expect(error is CancellationError)
            }
        }
        #expect(controller.status == .closed)
        #expect((controller.errorMessage != nil) == failing)
    }

    @Test func startupRethrowsTheFirstFailure() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let entered = Gate()
        var router = Router()
        router.on(ACP.V1.Method.Initialize.self) { _ in
            await entered.suspend()
            return .init(protocolVersion: 1)
        }
        let peer = Connection(transport: server)
        await peer.start(handler: router)
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        let start = Task {
            try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        }
        await entered.waitUntilEntered()
        await controller.sessionUpdate(.agentMessageChunk(.init(content: .init(text: "missing raw"))), in: "s")
        await entered.open()
        await #expect(throws: SessionController.SessionError.missingRawNotification) { try await start.value }
        #expect(controller.status == .failed)
        await controller.close()
    }

    @Test func streamWriteRethrowsDiskErrorRatherThanConnectionClosed() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.contains(where: { $0.kind == SessionEvent.updateKind }) { throw CocoaError(.fileWriteOutOfSpace) }
            return try await store.append(events, to: id)
        }
        do {
            try await controller.send([.init(text: "hello")])
            Issue.record("Expected a disk error")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
        }
        await controller.close()
    }

}

extension SessionControllerTests {
    @Test(arguments: [false, true])
    func diskFailureRacingWithCloseIsNotReportedAsCancellation(failOnFinish: Bool) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            let local = try JSONDecoder().decode(SessionEvent.self, from: events[0].payload)
            if case .prompt = local { await gate.suspend() }
            if !failOnFinish { throw CocoaError(.fileWriteOutOfSpace) }
            if case .finished = local { throw CocoaError(.fileWriteOutOfSpace) }
            return try await store.append(events, to: id)
        }
        let turn = Task { try await controller.send([.init(text: "hello")]) }
        await gate.waitUntilEntered()
        let closing = Task { await controller.close() }
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        await gate.open()
        await closing.value
        do {
            try await turn.value
            Issue.record("Expected disk error")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
        }
        #expect(controller.errorMessage != nil)
    }
}

private let choices: [ACP.PermissionOption] = [
    .init(optionId: "allow", name: "Allow", kind: .allowOnce),
    .init(optionId: "reject", name: "Reject", kind: .rejectOnce),
]

@MainActor private func pending(
    _ controller: SessionController,
    count: Int = 1
) async -> [SessionController
    .PendingPermission]
{
    while controller.pendingPermissions.count < count { await Task.yield() }
    return controller.pendingPermissions
}

private func resolution(_ event: NewEvent) -> ACP.PermissionOutcome? {
    guard let local = try? JSONDecoder().decode(SessionEvent.self, from: event.payload),
        case .permissionResolved(_, let outcome) = local
    else { return nil }
    return outcome
}

extension TranscriptTests {
    @MainActor @Test func legacyDecisionsAndUnansweredRequestsReplayReadOnly() async throws {
        let fixture = try Fixture()
        let session = try await fixture.seed()
        try await fixture.store.createSession(session)
        let id = UUID()
        let events = [
            try SessionEvent.permission(toolCall: .init(toolCallId: "old", title: "Old"), outcome: .selected("reject"))
                .storedEvent(),
            NewEvent(
                kind: SessionEvent.updateKind,
                payload: try rawUpdate(.toolCall(.init(toolCallId: "new", title: "New", kind: .edit)))
            ),
            try SessionEvent.permissionRequested(
                id: id,
                toolCall: .init(toolCallId: "new", status: .pending),
                options: choices
            ).storedEvent(),
            // A resolution of an unknown request changes nothing.
            try SessionEvent.permissionResolved(id: UUID(), outcome: .selected("allow")).storedEvent(),
        ]
        _ = try await fixture.store.append(events, to: session.id)
        let restored = try await SessionController.restore(id: session.id, store: fixture.store)
        let items = restored.transcript.items
        let rows = items.compactMap(\.permission)
        #expect(rows.count == 2)
        #expect(rows[0].requestID == nil)
        #expect(rows[0].toolCall.title == "Old")
        #expect(rows[0].outcome == .selected("reject"))
        #expect(rows[0].selectedOption == nil)
        #expect(rows[1].requestID == id)
        #expect(rows[1].toolCall.title == "New")
        #expect(rows[1].toolCall.kind == .edit)
        #expect(rows[1].outcome == nil)
        // The request patched the existing tool row; the legacy decision did not invent one.
        #expect(items.compactMap(\.toolCall).map(\.toolCallId) == ["new"])
        #expect(items.compactMap(\.toolCall).first?.status == .pending)
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(restored.pendingPermissions.isEmpty)
        #expect(!restored.answerPermission(id, with: "allow"))
        await restored.close()
    }
}

extension SessionControllerTests {
    @Test(arguments: ["allow", "reject"]) func permissionWaitsForAnExplicitOfferedAnswer(option: String) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        let request = try #require(await pending(controller).first)
        #expect(request.options == choices)
        let row = try #require(controller.transcript.items.last?.permission)
        #expect(row.requestID == request.id)
        #expect(row.outcome == nil)
        #expect(row.toolCall.title == "Write /tmp/unwritten.txt")
        #expect(!controller.answerPermission(request.id, with: "missing"))
        #expect(!controller.answerPermission(UUID(), with: option))
        #expect(controller.answerPermission(request.id, with: option))
        #expect(!controller.answerPermission(request.id, with: option))
        #expect(controller.pendingPermissions.isEmpty)
        try await turn.value
        let permission = try #require(controller.transcript.items.compactMap(\.permission).first)
        #expect(permission.outcome == .selected(option))
        #expect(permission.selectedOption?.name == option.capitalized)
        // The client offers no fs capability, so even an allowed write fails instead of happening.
        #expect(controller.transcript.items.compactMap(\.toolCall).first?.status == .failed)
        #expect(controller.transcript.lastStopReason == .endTurn)
        #expect(controller.status == .idle)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func concurrentRequestsStayDistinctAndWrongSessionsAreIgnored() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        let agentRequest = try #require(await pending(controller).first)
        let agentID = try #require(controller.session.agentSessionID)
        let sequence = controller.transcript.sequence
        #expect(
            await controller.requestPermission(for: .init(toolCallId: "t"), options: choices, in: "other") == .cancelled
        )
        #expect(controller.transcript.sequence == sequence)
        let first = Task {
            await controller.requestPermission(
                for: .init(toolCallId: "t", title: "First"),
                options: choices,
                in: agentID
            )
        }
        _ = await pending(controller, count: 2)
        let second = Task {
            await controller.requestPermission(
                for: .init(toolCallId: "t", title: "Second"),
                options: choices,
                in: agentID
            )
        }
        let requests = await pending(controller, count: 3)
        #expect(Set(requests.map(\.id)).count == 3)
        #expect(controller.answerPermission(requests[2].id, with: "reject"))
        #expect(await second.value == .selected("reject"))
        #expect(controller.pendingPermissions.map(\.id) == [agentRequest.id, requests[1].id])
        #expect(controller.answerPermission(requests[1].id, with: "allow"))
        #expect(await first.value == .selected("allow"))
        #expect(controller.answerPermission(agentRequest.id, with: "reject"))
        try await turn.value
        let items = controller.transcript.items
        let rows = items.compactMap(\.permission)
        #expect(rows.map(\.toolCall.title) == ["Write /tmp/unwritten.txt", "First", "Second"])
        #expect(rows.map(\.outcome) == [.selected("reject"), .selected("allow"), .selected("reject")])
        #expect(Set(items.map(\.id)).count == items.count)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func overlappingOperationWritesHoldOnlyTheirOwnPermissionUntilBothAreApplied() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let path = fixture.directory.appending(path: "proposed.txt").path
        let turn = Task { try await controller.send([.init(text: "write \(path) content")]) }
        let request = try #require(await pending(controller).first)
        let agent = try #require(controller.session.agentSessionID)
        let other = Task {
            await controller.requestPermission(for: .init(toolCallId: "other"), options: choices, in: agent)
        }
        let independent = await pending(controller, count: 2)[1]
        let call = request.toolCall.toolCallId
        let first = ACP.SessionUpdate.toolCall(.init(toolCallId: call, title: "Edit", locations: [.init(path: "a")]))
        let second = ACP.SessionUpdate.toolCallUpdate(.init(toolCallId: call, locations: [.init(path: "b")]))
        let firstRaw = try rawUpdate(first, session: agent)
        let secondRaw = try rawUpdate(second, session: agent)
        let firstGate = Gate()
        let secondGate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.first?.payload == firstRaw { await firstGate.suspend() }
            if events.first?.payload == secondRaw { await secondGate.suspend() }
            return try await store.append(events, to: id)
        }
        let firstWrite = Task { await controller.sessionUpdate(first, in: agent, rawNotification: firstRaw) }
        await firstGate.waitUntilEntered()
        let tail = controller.log.tail
        let secondWrite = Task { await controller.sessionUpdate(second, in: agent, rawNotification: secondRaw) }
        await eventually { controller.log.tail != tail }
        #expect(!controller.answerPermission(request.id, with: "allow"))
        #expect(controller.answerPermission(independent.id, with: "reject"))
        await firstGate.open()
        await firstWrite.value
        await secondGate.waitUntilEntered()
        #expect(controller.pendingPermissions.first?.toolCall.locations?.first?.path == "a")
        #expect(!controller.answerPermission(request.id, with: "allow"))
        await secondGate.open()
        await secondWrite.value
        #expect(controller.pendingPermissions.first?.toolCall.locations?.first?.path == "b")
        #expect(controller.answerPermission(request.id, with: "reject"))
        #expect(await other.value == .selected("reject"))
        try await turn.value
        let restored = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        let record = restored.transcript.items.compactMap(\.permission).first
        #expect(record?.toolCall.locations?.first?.path == "b" && record?.outcome == .selected("reject"))
        await controller.close()
    }

    @Test func aFailedOperationWriteCancelsTheRequest() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let path = fixture.directory.appending(path: "proposed.txt").path
        let turn = Task { try await controller.send([.init(text: "write \(path) content")]) }
        let request = try #require(await pending(controller).first)
        let agent = try #require(controller.session.agentSessionID)
        let update = ACP.SessionUpdate.toolCallUpdate(.init(toolCallId: request.toolCall.toolCallId, kind: .edit))
        controller.appendEvents = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        await controller.sessionUpdate(update, in: agent, rawNotification: try rawUpdate(update, session: agent))
        #expect(controller.status == .failed && controller.pendingPermissions.isEmpty)
        #expect(!controller.answerPermission(request.id, with: "allow"))
        _ = await turn.result
        await controller.close()
    }

    @Test func aPendingRequestFollowsLaterUpdatesOfItsCall() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        let agentRequest = try #require(await pending(controller).first)
        let agentID = try #require(controller.session.agentSessionID)
        let answer = Task {
            await controller.requestPermission(
                for: .init(toolCallId: "run", title: "Bash", kind: .execute),
                options: choices,
                in: agentID
            )
        }
        let request = await pending(controller, count: 2)[1]
        #expect(PermissionCommand.of(request.toolCall) == "Bash")
        // An Overview window has no display link publishing this session's transcript.
        let sequence = controller.transcript.sequence
        let update = ACP.SessionUpdate.toolCallUpdate(.init(toolCallId: "run", rawInput: ["command": "ls -la"]))
        await controller.sessionUpdate(update, in: agentID, rawNotification: try rawUpdate(update, session: agentID))
        #expect(controller.transcript.sequence == sequence)
        let followed = try #require(controller.pendingPermissions.last)
        #expect(followed.id == request.id && PermissionCommand.of(followed.toolCall) == "ls -la")
        #expect(followed.toolCall.title == "Bash" && followed.toolCall.kind == .execute)
        #expect(controller.pendingPermissions.first == agentRequest)
        #expect(controller.answerPermission(request.id, with: "allow"))
        #expect(await answer.value == .selected("allow"))
        // Reusing the call after the answer must not rewrite the operation the user approved.
        let later = ACP.SessionUpdate.toolCallUpdate(.init(toolCallId: "run", rawInput: ["command": "pwd"]))
        await controller.sessionUpdate(later, in: agentID, rawNotification: try rawUpdate(later, session: agentID))
        let diff = ACP.ToolCallContent.diff(.init(path: "other.txt", oldText: nil, newText: "new"))
        let edit = ACP.SessionUpdate.toolCallUpdate(
            .init(toolCallId: agentRequest.toolCall.toolCallId, content: [diff])
        )
        await controller.sessionUpdate(edit, in: agentID, rawNotification: try rawUpdate(edit, session: agentID))
        #expect(controller.pendingPermissions.first?.toolCall.content == [diff])
        #expect(controller.answerPermission(agentRequest.id, with: "reject"))
        try await turn.value
        let rows = controller.transcript.items.compactMap(\.permission)
        #expect(rows.first?.toolCall.content == [diff])
        #expect(rows.last?.toolCall == followed.toolCall)
        #expect(controller.transcript.toolCall("run")?.rawInput == ["command": "pwd"])
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript.items.compactMap(\.permission) == rows)
        await controller.close()
    }

    /// MockAgent's `run` asks for a shell command and sends its `rawInput` a second later, as some agents do; the
    /// running-app check of the permission cards uses it.
    @Test func mockAgentsRunSendsTheCommandAfterItAsks() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "run swift test --parallel")]) }
        let request = try #require(await pending(controller).first)
        #expect(request.toolCall.kind == .execute && request.toolCall.rawInput == nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while controller.pendingPermissions.first?.toolCall.rawInput == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let followed = try #require(controller.pendingPermissions.first)
        #expect(PermissionCommand.of(followed.toolCall) == "swift test --parallel")
        // The new command can be visible just before the write releases its decision guard.
        try await waitUntil { controller.answerPermission(followed.id, with: "reject") }
        try await turn.value
        await controller.close()
    }

    @Test(arguments: ["stop", "close", "withdraw"]) func pendingRequestsSettleWithoutHanging(
        ending: String
    ) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        let agentRequest = try #require(await pending(controller).first)
        let agentID = try #require(controller.session.agentSessionID)
        let extra = Task {
            await controller.requestPermission(for: .init(toolCallId: "t"), options: choices, in: agentID)
        }
        let extraRequest = await pending(controller, count: 2)[1]
        switch ending {
        case "stop":
            try await controller.stop()
            try await turn.value
            #expect(controller.transcript.lastStopReason == .cancelled)
        case "close":
            await controller.close()
            _ = try? await turn.value
        default:
            // The agent withdraws one request with `$/cancel_request`; the other remains answerable.
            extra.cancel()
            #expect(await extra.value == .cancelled)
            #expect(controller.pendingPermissions.map(\.id) == [agentRequest.id])
            #expect(controller.answerPermission(agentRequest.id, with: "reject"))
            try await turn.value
        }
        #expect(await extra.value == .cancelled)
        #expect(controller.pendingPermissions.isEmpty)
        #expect(!controller.answerPermission(extraRequest.id, with: "allow"))
        let outcomes = controller.transcript.items.compactMap(\.permission).map(\.outcome)
        #expect(outcomes == (ending == "withdraw" ? [.selected("reject"), .cancelled] : [.cancelled, .cancelled]))
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript.items == controller.transcript.items)
        await controller.close()
    }

    @Test(arguments: ["stop", "close", "withdraw"])
    func cancellationDuringDecisionWriteSupersedesTheDecision(ending: String) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let gated = Mutex(false)
        let written = Mutex<[ACP.PermissionOutcome]>([])
        let store = fixture.store
        controller.appendEvents = { events, id in
            let outcomes = events.compactMap(resolution)
            if outcomes.contains(where: { $0 != .cancelled }),
                gated.withLock({ value in
                    if value { return false }; value = true; return true
                })
            {
                await gate.suspend()
            }
            written.withLock { $0 += outcomes }
            return try await store.append(events, to: id)
        }
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        let agentRequest = try #require(await pending(controller).first)
        let agentID = try #require(controller.session.agentSessionID)
        let request = Task {
            await controller.requestPermission(for: .init(toolCallId: "t"), options: choices, in: agentID)
        }
        let id = await pending(controller, count: 2)[1].id
        #expect(controller.answerPermission(id, with: "allow"))
        await gate.waitUntilEntered()
        var closing: Task<Void, Never>?
        switch ending {
        case "stop":
            let stop = Task { try await controller.stop() }
            while controller.status != .stopping { await Task.yield() }
            await gate.open()
            try await stop.value
        case "close":
            closing = Task { await controller.close() }
            while controller.status != .closed, !Task.isCancelled { await Task.yield() }
            await gate.open()
        default:
            request.cancel()
            await gate.open()
        }
        // The decision was committed, but cancellation won: the agent must not receive the approval.
        #expect(await request.value == .cancelled)
        if ending == "withdraw" { #expect(controller.answerPermission(agentRequest.id, with: "reject")) }
        _ = try? await turn.value
        await closing?.value
        #expect(written.withLock { $0 }.prefix(2) == [.selected("allow"), .cancelled])
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        let row = replay.transcript.items.compactMap(\.permission).first { $0.requestID == id }
        #expect(row?.outcome == .cancelled)
        await controller.close()
    }

    @Test(arguments: [false, true]) func storageFailureNeverSendsAnApproval(failDecision: Bool) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        _ = await pending(controller)
        let agentID = try #require(controller.session.agentSessionID)
        let store = fixture.store
        controller.appendEvents = { events, id in
            let failing = events.contains {
                guard let local = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                switch local {
                case .permissionRequested: return !failDecision
                case .permissionResolved(_, let outcome): return failDecision && outcome != .cancelled
                default: return false
                }
            }
            if failing { throw CocoaError(.fileWriteOutOfSpace) }
            return try await store.append(events, to: id)
        }
        let request = Task {
            await controller.requestPermission(for: .init(toolCallId: "t"), options: choices, in: agentID)
        }
        if failDecision {
            let id = await pending(controller, count: 2)[1].id
            #expect(controller.answerPermission(id, with: "allow"))
        }
        #expect(await request.value == .cancelled)
        #expect(controller.status == .failed)
        #expect(controller.pendingPermissions.isEmpty)
        await #expect(throws: CocoaError.self) { try await turn.value }
        await controller.close()
    }

    @Test(arguments: [false, true]) func requestsDuringStopOrWithoutOptionsAreCancelled(stopping: Bool) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            if events.contains(where: {
                guard let event = try? JSONDecoder().decode(SessionEvent.self, from: $0.payload) else { return false }
                if case .prompt = event { return true }; return false
            }) {
                await gate.suspend()
            }
            return try await store.append(events, to: id)
        }
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        await gate.waitUntilEntered()
        let stop = stopping ? Task { try await controller.stop() } : nil
        if stopping { while controller.status != .stopping { await Task.yield() } }
        let permission = Task {
            await controller.requestPermission(
                for: .init(toolCallId: "t"),
                options: stopping ? choices : [],
                in: try #require(controller.session.agentSessionID)
            )
        }
        await gate.open()
        if !stopping {
            // Nothing can be chosen, so the request waits until the turn is stopped.
            while !controller.pendingPermissions.contains(where: \.options.isEmpty) { await Task.yield() }
            try await controller.stop()
        }
        #expect(try await permission.value == .cancelled)
        try await stop?.value
        try await turn.value
        let outcomes = controller.transcript.items.compactMap(\.permission).map(\.outcome)
        #expect(!outcomes.isEmpty)
        #expect(outcomes.allSatisfy { $0 == .cancelled })
        await controller.close()
    }
}

@MainActor private func reopen(_ id: UUID, store: PersistenceStore, agent: EchoAgent) async throws -> SessionController
{
    let controller = try await SessionController.history(id: id, store: store)
    let (server, client) = InMemoryTransport.pair()
    Task { await agent.serve(server) }
    let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
    try await controller.reopen(connection: connection, client: .init(name: "test", version: "1"))
    return controller
}

private func reopenMethods(_ events: [StoredEvent]) -> [SessionEvent.ReopenMethod] {
    events.compactMap {
        guard let local = try? JSONDecoder().decode(SessionEvent.self, from: $0.event.payload),
            case .reopened(_, let method) = local
        else { return nil }
        return method
    }
}

extension SessionControllerTests {
    @Test(arguments: [SessionEvent.ReopenMethod.resume, .load])
    func reopenContinuesAfterTheSavedHistory(method: SessionEvent.ReopenMethod) async throws {
        let fixture = try Fixture()
        var options = EchoAgent.Options()
        options.resumeSession = method == .resume
        // The same agent keeps the session, so loading replays it; the replay must not be recorded again.
        let agent = EchoAgent(options: options)
        let first = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        Task { await agent.serve(server) }
        try await first.start(
            connection: await ACP.V1.AgentConnectionAdapter(transport: client, delegate: first),
            client: .init(name: "test", version: "1")
        )
        try await first.send([.init(text: "hello")])
        await first.close()

        let controller = try await reopen(first.session.id, store: fixture.store, agent: agent)
        #expect(controller.status == .idle)
        #expect(controller.transcript.items.prefix(first.transcript.items.count).elementsEqual(first.transcript.items))
        #expect(controller.transcript.items.last?.reopenedAt != nil)
        #expect(controller.transcript.configOptions.isEmpty == false)
        try await controller.send([.init(text: "again")])
        #expect(
            controller.transcript.items.compactMap { $0.message?.text } == [
                "hello", "Echo: hello", "again", "Echo: again",
            ]
        )
        await controller.close()
        let events = try await fixture.store.events(in: first.session.id)
        #expect(reopenMethods(events) == [method])
        let replay = try await SessionController.restore(id: first.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
    }

    @Test func reopenClosesWhatACrashLeftOpen() async throws {
        let fixture = try Fixture()
        let seeded = try await fixture.seed()
        let session = SessionRecord(
            id: seeded.id,
            projectID: seeded.projectID,
            agentInstallID: seeded.agentInstallID,
            agentSessionID: "saved",
            workingDirectory: seeded.workingDirectory
        )
        try await fixture.store.createSession(session)
        let turn = UUID()
        let request = UUID()
        _ = try await fixture.store.append(
            [
                try SessionEvent.started(configOptions: []).storedEvent(),
                try SessionEvent.prompt(id: turn, content: [.init(text: "write")]).storedEvent(),
                try SessionEvent.permissionRequested(id: request, toolCall: .init(toolCallId: "w"), options: choices)
                    .storedEvent(),
            ],
            to: session.id
        )
        let saved = try await SessionController.restore(id: session.id, store: fixture.store)
        #expect(saved.transcript.activeTurn == turn)
        #expect(saved.transcript.unansweredPermissions == [request])

        var options = EchoAgent.Options()
        options.reopensUnknownSessions = true
        let controller = try await reopen(session.id, store: fixture.store, agent: EchoAgent(options: options))
        let transcript = controller.transcript
        #expect(transcript.activeTurn == nil)
        #expect(transcript.unansweredPermissions.isEmpty)
        #expect(transcript.items.compactMap(\.permission).map(\.outcome) == [.cancelled])
        #expect(transcript.items.contains { $0.notice?.hasPrefix("Interrupted") == true })
        #expect(transcript.items.last?.reopenedAt != nil)
        try await controller.send([.init(text: "hello")])
        #expect(controller.transcript.items.last?.message?.text == "Echo: hello")
        await controller.close()
    }

    @Test(arguments: [false, true]) func failedReopenWritesNothing(knownSession: Bool) async throws {
        let fixture = try Fixture()
        let first = try await fixture.live()
        try await first.send([.init(text: "hello")])
        await first.close()
        let before = try await fixture.store.events(in: first.session.id)
        var options = EchoAgent.Options()
        if knownSession {
            // The agent cannot continue sessions at all.
            options.resumeSession = false
            options.loadSession = false
        }  // Otherwise a fresh agent does not know the session.
        let controller = try await SessionController.history(id: first.session.id, store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        Task { await EchoAgent(options: options).serve(server) }
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        if knownSession {
            await #expect(throws: SessionController.SessionError.cannotReopen) {
                try await controller.reopen(connection: connection, client: .init(name: "test", version: "1"))
            }
        } else {
            await #expect(throws: (any Error).self) {
                try await controller.reopen(connection: connection, client: .init(name: "test", version: "1"))
            }
        }
        #expect(controller.status == .failed)
        #expect(try await fixture.store.events(in: first.session.id) == before)
        await controller.close()
    }

    @Test func continueBoundsInitializationAndLeavesHistoryReadable() async throws {
        let fixture = try Fixture()
        let first = try await fixture.live()
        try await first.send([.init(text: "saved")])
        await first.close()
        let controller = try await SessionController.history(id: first.session.id, store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        controller.startupTimeout = .milliseconds(100)
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        let timeout = await #expect(throws: AgentLaunch.Timeout.self) {
            try await controller.reopen(connection: connection, client: .init(name: "test", version: "1"))
        }
        #expect(timeout?.method == "initialize")
        #expect(controller.transcript == first.transcript)
        await server.close()
        await controller.close()
    }

    @Test func onlyAReadySavedSessionCanBeReopened() async throws {
        let fixture = try Fixture()
        let live = try await fixture.live()
        let (_, client) = InMemoryTransport.pair()
        let connection = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: live)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await live.reopen(connection: connection, client: .init(name: "test", version: "1"))
        }
        let readOnly = try await SessionController.restore(id: live.session.id, store: fixture.store)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await readOnly.reopen(connection: connection, client: .init(name: "test", version: "1"))
        }
        await live.close()
        let draft = SessionController(
            session: SessionRecord(
                projectID: live.session.projectID,
                agentInstallID: live.session.agentInstallID,
                workingDirectory: live.session.workingDirectory
            ),
            store: fixture.store
        )
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await draft.reopen(connection: connection, client: .init(name: "test", version: "1"))
        }
    }
}

extension SessionControllerTests {
    @Test func configChangesWaitForDurableConfirmationAndReplay() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let before = controller.transcript.configOptions
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            await gate.suspend()
            return try await store.append(events, to: id)
        }
        let change = Task { try await controller.setConfigOption("model", to: .select("large")) }
        await gate.waitUntilEntered()
        #expect(controller.isChangingConfig)
        #expect(controller.transcript.configOptions == before)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await controller.send([.init(text: "cannot overtake")])
        }
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await controller.setConfigOption("model", to: .select("small"))
        }
        await gate.open()
        try await change.value
        #expect(!controller.isChangingConfig)
        #expect(controller.status == .idle)
        #expect(
            controller.transcript.configOptions.first { $0.id == "model" }?.value
                == .select(
                    currentValue: "large",
                    options: .flat([
                        .init(value: "small", name: "Small"), .init(value: "large", name: "Large"),
                    ])
                )
        )
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript == controller.transcript)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await replay.setConfigOption("model", to: .select("small"))
        }
        await controller.close()
    }

    @Test func rejectedConfigKeepsConfirmedSettingsAndSessionUsable() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let before = controller.transcript
        await #expect(throws: (any Error).self) {
            try await controller.setConfigOption("missing", to: .boolean(true))
        }
        #expect(controller.transcript == before)
        #expect(controller.status == .idle)
        #expect(!controller.isChangingConfig)
        try await controller.send([.init(text: "still usable")])
        await controller.close()
    }

    @Test func configStorageFailureDoesNotPublishUncommittedSettings() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let before = controller.transcript
        controller.appendEvents = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        await #expect(throws: CocoaError.self) {
            try await controller.setConfigOption("model", to: .select("large"))
        }
        #expect(controller.transcript == before)
        #expect(controller.status == .failed)
        #expect(!controller.isChangingConfig)
        await controller.close()
    }

    @Test func legacyModeChangesUseNormalizedConfig() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        try await controller.setConfigOption(ACP.V1.AgentConnectionAdapter.modeOptionID, to: .select("code"))
        let mode = try #require(controller.transcript.configOptions.first { $0.category == .mode })
        guard case .select(let current, _) = mode.value else { Issue.record("Missing mode choices"); return }
        #expect(current == "code")
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }
}

extension SessionControllerTests {
    @Test func configResponseOverridesEarlierNotificationsWithAgentReturnedOptions() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let confirmed: [ACP.ConfigOption] = [
            .init(id: "thinking", name: "Thinking", value: .boolean(currentValue: false)),
            .init(
                id: "effort",
                name: "Effort",
                category: .thoughtLevel,
                value: .select(
                    currentValue: "medium",
                    options: .grouped([
                        .init(group: "balanced", name: "Balanced", options: [.init(value: "medium", name: "Medium")])
                    ])
                )
            ),
        ]
        let notification = ACP.SessionUpdate.configOptions(
            .init(configOptions: [
                .init(id: "thinking", name: "Thinking", value: .boolean(currentValue: true))
            ])
        )
        let agent = ScenarioAgent(
            scenario: Scenario([
                .expectRequest(method: "initialize", response: .result(["protocolVersion": 1])),
                .expectRequest(method: "session/new", response: .result(["sessionId": "s"])),
                .expectRequest(method: "session/set_config_option", response: nil, deferAs: "config"),
                .sendNotification(
                    method: "session/update",
                    params: try JSONValue(
                        encoding:
                            ACP.V1.SessionNotification(sessionId: "s", update: notification)
                    )
                ),
                .respond(
                    to: "config",
                    response: .result(
                        try JSONValue(
                            encoding:
                                ACP.V1.SetConfigOptionResponse(configOptions: confirmed)
                        )
                    )
                ),
            ]),
            transport: server
        )
        let run = Task { await agent.run() }
        try await controller.start(
            connection: await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller),
            client: .init(name: "test", version: "1")
        )
        try await controller.setConfigOption("thinking", to: .boolean(true))
        #expect(await run.value == nil)
        #expect(controller.transcript.configOptions == confirmed)
        let events = try await fixture.store.events(in: controller.session.id)
        #expect(events.count == 3)
        #expect(events[1].event.kind == SessionEvent.updateKind)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript == controller.transcript)
        await controller.close()
    }

    @Test func closeWaitsForAcceptedConfigWriteAndPreventsFurtherChanges() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            await gate.suspend()
            return try await store.append(events, to: id)
        }
        let change = Task { try await controller.setConfigOption("model", to: .select("large")) }
        await gate.waitUntilEntered()
        let close = Task { await controller.close() }
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        var secondCloseFinished = false
        let secondClose = Task {
            await controller.close()
            secondCloseFinished = true
        }
        await Task.yield()
        #expect(!secondCloseFinished)
        await #expect(throws: SessionController.SessionError.invalidState) {
            try await controller.setConfigOption("model", to: .select("small"))
        }
        await gate.open()
        _ = try? await change.value
        await close.value
        await secondClose.value
        #expect(secondCloseFinished)
        #expect(!controller.isChangingConfig)
        let final = controller.transcript
        await Task.yield()
        #expect(controller.transcript == final)
        let replay = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(replay.transcript == final)
    }
}

extension SessionControllerTests {
    @Test func closeDuringConfigRequestDiscardsLateResponse() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let gate = Gate()
        var router = Router()
        router.on(ACP.V1.Method.Initialize.self) { _ in .init(protocolVersion: 1) }
        router.on(ACP.V1.Method.NewSession.self) { _ in .init(sessionId: "s") }
        router.on(ACP.V1.Method.SetConfigOption.self) { _ in
            await gate.suspend()
            return .init(configOptions: [.init(id: "flag", name: "Flag", value: .boolean(currentValue: true))])
        }
        let serverConnection = Connection(transport: server)
        await serverConnection.start(handler: router)
        try await controller.start(
            connection: await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller),
            client: .init(name: "test", version: "1")
        )
        let before = controller.transcript
        let change = Task { try await controller.setConfigOption("flag", to: .boolean(true)) }
        await gate.waitUntilEntered()
        let close = Task { await controller.close() }
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        await gate.open()
        _ = try? await change.value
        await close.value
        #expect(controller.transcript == before)
        #expect(!controller.isChangingConfig)
        #expect(try await fixture.store.events(in: controller.session.id).count == 1)
        await serverConnection.close()
    }

    @Test func runningTurnKeepsAModelChangeForTheNextTurn() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            await gate.suspend()
            return try await store.append(events, to: id)
        }
        let turn = Task { try await controller.send([.init(text: "hello")]) }
        await gate.waitUntilEntered()
        try await controller.setConfigOption("model", to: .select("large"))
        #expect(controller.pendingConfig == ["model": .select("large")])
        // Only the prompt write is gated; allow the remaining turn writes normally.
        controller.appendEvents = { try await store.append($0, to: $1) }
        await gate.open()
        try await turn.value
        try await waitUntil { controller.pendingConfig.isEmpty && !controller.isChangingConfig }
        #expect(controller.transcript.configOptions.first { $0.id == "model" }?.isCurrent(.select("large")) == true)
        await controller.close()
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct InputLifecycleTests {
    private func form(_ controller: SessionController) throws -> ACP.ElicitationRequest {
        let sessionID = try #require(controller.session.agentSessionID)
        return .init(
            message: "Your name",
            mode: .form(.init(properties: ["name": .string(.init(minLength: 2))], required: ["name"])),
            scope: .session(sessionID, toolCallId: nil)
        )
    }
    private func pending(_ controller: SessionController, count: Int = 1) async -> [SessionController.PendingInput] {
        while controller.pendingInputs.count < count { await Task.yield() }
        return controller.pendingInputs
    }
    @Test func concurrentRequestsValidateResolveOnceAndReplay() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let request = try form(controller)
        let first = Task { await controller.requestInput(request) }
        let second = Task { await controller.requestInput(request) }
        let requests = await pending(controller, count: 2)
        #expect(!controller.answerInput(requests[0].id, with: .init(action: .accept([:]))))
        #expect(controller.answerInput(requests[0].id, with: .init(action: .accept(["name": "Ada"]))))
        #expect(!controller.answerInput(requests[0].id, with: .init(action: .decline)))
        #expect(controller.answerInput(requests[1].id, with: .init(action: .decline)))
        let responses = [await first.value, await second.value]
        #expect(responses.contains(.init(action: .accept(["name": "Ada"]))))
        #expect(responses.contains(.init(action: .decline)))
        let restored = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(restored.pendingInputs.isEmpty)
        #expect(restored.transcript.items.compactMap(\.input).count == 2)
        #expect(restored.transcript.unansweredInputs.isEmpty)
        await controller.close()
    }
    @Test(arguments: [false, true]) func withdrawalAndCloseCancelCommittedAnswers(close: Bool) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            for event in events {
                if case .inputResolved(_, let response) = try JSONDecoder().decode(
                    SessionEvent.self,
                    from: event.payload
                ), case .accept = response.action {
                    await gate.suspend()
                }
            }
            return try await store.append(events, to: id)
        }
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        let id = await pending(controller)[0].id
        #expect(controller.answerInput(id, with: .init(action: .accept(["name": "Ada"]))))
        await gate.waitUntilEntered()
        var closing: Task<Void, Never>?
        if close {
            closing = Task { await controller.close() }
            while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        } else {
            task.cancel()
        }
        await gate.open()
        #expect(await task.value.action == .cancel)
        await closing?.value
        let restored = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(restored.transcript.items.compactMap(\.input).first?.response?.action == .cancel)
        await controller.close()
    }
    @Test func declinesRequestScopeAndRejectsOtherSessionsAndURL() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        var request = try form(controller)
        request.scope = .request(.int(1))
        #expect(await controller.requestInput(request).action == .decline)
        request.scope = .session("other", toolCallId: nil)
        #expect(await controller.requestInput(request).action == .cancel)
        request = try form(controller)
        request.mode = .url(elicitationId: "url", url: "https://example.com")
        #expect(await controller.requestInput(request).action == .cancel)
        #expect(controller.transcript.items.compactMap(\.input).isEmpty)
        await controller.close()
    }
}

extension InputLifecycleTests {
    @Test func requestIsDurableBeforeDisplayAndWithdrawnRequestSettles() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            for event in events {
                if case .inputRequested = try JSONDecoder().decode(SessionEvent.self, from: event.payload) {
                    await gate.suspend()
                }
            }
            return try await store.append(events, to: id)
        }
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        await gate.waitUntilEntered()
        #expect(controller.pendingInputs.isEmpty)
        #expect(controller.transcript.items.compactMap(\.input).isEmpty)
        task.cancel()
        await gate.open()
        #expect(await task.value.action == .cancel)
        #expect(controller.pendingInputs.isEmpty)
        let restored = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(restored.transcript.items.compactMap(\.input).first?.response?.action == .cancel)
        await controller.close()
    }

    @Test(arguments: [false, true]) func storageFailureSettlesCaller(failResponse: Bool) async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let store = fixture.store
        controller.appendEvents = { events, id in
            for event in events {
                let local = try JSONDecoder().decode(SessionEvent.self, from: event.payload)
                if case .inputRequested = local, !failResponse { throw CocoaError(.fileWriteUnknown) }
                if case .inputResolved = local, failResponse { throw CocoaError(.fileWriteUnknown) }
            }
            return try await store.append(events, to: id)
        }
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        if failResponse {
            let id = await pending(controller)[0].id
            #expect(controller.answerInput(id, with: .init(action: .decline)))
        }
        #expect(await task.value.action == .cancel)
        #expect(controller.status == .failed)
        #expect(controller.pendingInputs.isEmpty)
        await controller.close()
    }

    @Test func stopSettlesPendingForms() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let turn = Task { try await controller.send([.init(text: "write /tmp/unwritten.txt content")]) }
        while controller.pendingPermissions.isEmpty { await Task.yield() }
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        let id = await pending(controller)[0].id
        try await controller.stop()
        #expect(await task.value.action == .cancel)
        #expect(!controller.answerInput(id, with: .init(action: .decline)))
        _ = try? await turn.value
        await controller.close()
    }

    @Test func restoreIsReadOnlyAndContinueClosesInterruptedForms() async throws {
        let fixture = try Fixture()
        let first = try await fixture.live()
        let request = try form(first)
        await first.close()
        let id = UUID()
        _ = try await fixture.store.append(
            [try SessionEvent.inputRequested(id: id, request: request).storedEvent()],
            to: first.session.id
        )
        let before = try await fixture.store.events(in: first.session.id)
        let saved = try await SessionController.restore(id: first.session.id, store: fixture.store)
        #expect(saved.pendingInputs.isEmpty)
        #expect(saved.transcript.unansweredInputs == [id])
        #expect(try await fixture.store.events(in: first.session.id) == before)
        var options = EchoAgent.Options()
        options.reopensUnknownSessions = true
        let continued = try await reopen(first.session.id, store: fixture.store, agent: EchoAgent(options: options))
        #expect(continued.transcript.unansweredInputs.isEmpty)
        #expect(continued.transcript.items.compactMap(\.input).last?.response?.action == .cancel)
        #expect(continued.pendingInputs.isEmpty)
        await continued.close()
    }
}

extension InputLifecycleTests {
    @Test func turnCompletionCancelsUnansweredForm() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        _ = await pending(controller)
        try await controller.send([.init(text: "hello")])
        #expect(await task.value.action == .cancel)
        #expect(controller.pendingInputs.isEmpty)
        await controller.close()
    }
}

extension InputLifecycleTests {
    @Test func closeDrainsRequestWhoseInitialCommitIsSuspended() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            for event in events {
                if case .inputRequested = try JSONDecoder().decode(SessionEvent.self, from: event.payload) {
                    await gate.suspend()
                }
            }
            return try await store.append(events, to: id)
        }
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        await gate.waitUntilEntered()
        let closing = Task { await controller.close() }
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        let repeated = Task { await controller.close() }
        await gate.open()
        await closing.value
        await repeated.value
        #expect(controller.pendingInputs.isEmpty)
        let eventsAtClose = try await store.events(in: controller.session.id)
        #expect(await task.value.action == .cancel)
        #expect(try await store.events(in: controller.session.id) == eventsAtClose)
        let restored = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(restored.transcript.items.compactMap(\.input).last?.response?.action == .cancel)
        #expect(restored.transcript.unansweredInputs.isEmpty)
    }

    @Test func idleStopCancelsPendingForm() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        let id = await pending(controller)[0].id
        try await controller.stop()
        #expect(await task.value.action == .cancel)
        #expect(!controller.answerInput(id, with: .init(action: .decline)))
        await controller.close()
    }
}

extension InputLifecycleTests {
    @Test func idleStopDuringInitialCommitNeverPublishesStaleForm() async throws {
        let fixture = try Fixture()
        let controller = try await fixture.live()
        let gate = Gate()
        let store = fixture.store
        controller.appendEvents = { events, id in
            for event in events {
                if case .inputRequested = try JSONDecoder().decode(SessionEvent.self, from: event.payload) {
                    await gate.suspend()
                }
            }
            return try await store.append(events, to: id)
        }
        let request = try form(controller)
        let task = Task { await controller.requestInput(request) }
        await gate.waitUntilEntered()
        let stopping = Task { try await controller.stop() }
        while !controller.queuePaused { await Task.yield() }
        await gate.open()
        try await stopping.value
        #expect(await task.value.action == .cancel)
        #expect(controller.pendingInputs.isEmpty)
        await controller.close()
    }
}

/// Widens the suspension between a wire response and its caller observing the decoded result.
/// Notifications continue through the real adapter while the response continuation is suspended.
private struct GatedConfigResponse: ACP.AgentConnection {
    let base: any ACP.AgentConnection
    let gate: Gate

    func initialize(client: ACP.Implementation) async throws -> ACP.AgentProfile {
        try await base.initialize(client: client)
    }
    func authenticate(methodId: ACP.AuthMethodID) async throws { try await base.authenticate(methodId: methodId) }
    func logout() async throws { try await base.logout() }
    func newSession(
        cwd: String,
        additionalDirectories: [String],
        mcpServers: [ACP.MCPServer]
    ) async throws
        -> ACP.SessionState
    {
        try await base.newSession(cwd: cwd, additionalDirectories: additionalDirectories, mcpServers: mcpServers)
    }
    func reopenSession(
        _ id: ACP.SessionID,
        cwd: String,
        additionalDirectories: [String],
        mcpServers: [ACP.MCPServer]
    )
        async throws -> ACP.ReopenedSession
    {
        try await base.reopenSession(id, cwd: cwd, additionalDirectories: additionalDirectories, mcpServers: mcpServers)
    }
    func listSessions(cwd: String?) async throws -> [ACP.SessionInfo] { try await base.listSessions(cwd: cwd) }
    func closeSession(_ id: ACP.SessionID) async throws { try await base.closeSession(id) }
    func deleteSession(_ id: ACP.SessionID) async throws { try await base.deleteSession(id) }
    func prompt(_ content: [ACP.ContentBlock], in id: ACP.SessionID) async throws -> ACP.StopReason {
        try await base.prompt(content, in: id)
    }
    func cancel(_ id: ACP.SessionID) async throws { try await base.cancel(id) }
    func setConfigOption(
        _ id: ACP.ConfigOptionID,
        to value: ACP.ConfigValue,
        in session: ACP.SessionID
    ) async throws
        -> [ACP.ConfigOption]
    {
        let options = try await base.setConfigOption(id, to: value, in: session)
        await gate.suspend()
        return options
    }
    func setConfigOption(
        _ id: ACP.ConfigOptionID,
        to value: ACP.ConfigValue,
        in session: ACP.SessionID,
        applying: @escaping @Sendable ([ACP.ConfigOption]) async throws -> Void
    ) async throws {
        try await base.setConfigOption(id, to: value, in: session, applying: applying)
        await gate.suspend()
    }
    func close() async { await base.close() }
}

extension SessionControllerTests {
    @Test func configNotificationFollowingResponseRemainsAuthoritative() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let earlier: [ACP.ConfigOption] = [
            .init(id: "thinking", name: "Thinking", value: .boolean(currentValue: false))
        ]
        let later: [ACP.ConfigOption] = [
            .init(id: "thinking", name: "Thinking", value: .boolean(currentValue: true))
        ]
        let agent = ScenarioAgent(
            scenario: Scenario([
                .expectRequest(method: "initialize", response: .result(["protocolVersion": 1])),
                .expectRequest(method: "session/new", response: .result(["sessionId": "s"])),
                .expectRequest(
                    method: "session/set_config_option",
                    response: .result(
                        try JSONValue(encoding: ACP.V1.SetConfigOptionResponse(configOptions: earlier))
                    )
                ),
                .sendNotification(
                    method: "session/update",
                    params: try JSONValue(
                        encoding:
                            ACP.V1.SessionNotification(
                                sessionId: "s",
                                update: .configOptions(.init(configOptions: later))
                            )
                    )
                ),
            ]),
            transport: server
        )
        let run = Task { await agent.run() }
        let gate = Gate()
        let adapter = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        let connection = GatedConfigResponse(base: adapter, gate: gate)
        try await controller.start(connection: connection, client: .init(name: "test", version: "1"))
        let change = Task { try await controller.setConfigOption("thinking", to: .boolean(false)) }
        await gate.waitUntilEntered()
        #expect(await run.value == nil)
        // Suspend method completion while the following notification commits. Response application must
        // occur inside ordered dispatch, rather than after this caller resumes.
        while controller.transcript.sequence < 3 {
            controller.publishTranscript()
            await Task.yield()
        }
        #expect(controller.transcript.configOptions == later)
        await gate.open()
        try await change.value
        #expect(controller.transcript.configOptions == later)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript.configOptions == later)
        await controller.close()
    }
}

extension SessionControllerTests {
    @Test func legacyModeNotificationFollowingResponseRemainsAuthoritative() async throws {
        let fixture = try Fixture()
        let controller = SessionController(session: try await fixture.seed(), store: fixture.store)
        let (server, client) = InMemoryTransport.pair()
        let modes = ACP.V1.SessionModeState(
            currentModeId: "ask",
            availableModes: [
                .init(id: "ask", name: "Ask"), .init(id: "code", name: "Code"),
            ]
        )
        let agent = ScenarioAgent(
            scenario: Scenario([
                .expectRequest(method: "initialize", response: .result(["protocolVersion": 1])),
                .expectRequest(
                    method: "session/new",
                    response: .result(
                        try JSONValue(
                            encoding:
                                ACP.V1.NewSessionResponse(sessionId: "s", modes: modes)
                        )
                    )
                ),
                .expectRequest(method: "session/set_mode", response: .result([:])),
                .sendNotification(
                    method: "session/update",
                    params: try JSONValue(
                        encoding:
                            ACP.V1.SessionNotification(
                                sessionId: "s",
                                update: .currentMode(.init(currentModeId: "ask"))
                            )
                    )
                ),
            ]),
            transport: server
        )
        let run = Task { await agent.run() }
        let gate = Gate()
        let adapter = await ACP.V1.AgentConnectionAdapter(transport: client, delegate: controller)
        try await controller.start(
            connection: GatedConfigResponse(base: adapter, gate: gate),
            client: .init(name: "test", version: "1")
        )
        let before = controller.transcript.configOptions
        let change = Task {
            try await controller.setConfigOption(ACP.V1.AgentConnectionAdapter.modeOptionID, to: .select("code"))
        }
        await gate.waitUntilEntered()
        #expect(await run.value == nil)
        while controller.transcript.sequence < 4 {
            controller.publishTranscript()
            await Task.yield()
        }
        await gate.open()
        try await change.value
        #expect(controller.transcript.configOptions == before)
        let replay = try await SessionController.restore(id: controller.session.id, store: fixture.store)
        #expect(replay.transcript.configOptions == before)
        await controller.close()
    }
}

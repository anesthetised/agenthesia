import ACP
import Foundation
import Persistence
import TestSupport
import Testing

@testable import AgenthesiaCore

@MainActor private final class RecordingSink: AttentionSink {
    private(set) var live: [String: AttentionNotice] = [:]
    private(set) var posts: [AttentionNotice] = []
    private(set) var badge = 0
    private(set) var liveSessions = 0
    private(set) var authorizations = 0

    /// While set, `requestAuthorization` waits, as it does while the system prompt is open.
    var holdAuthorization = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func requestAuthorization() async {
        authorizations += 1
        if holdAuthorization { await withCheckedContinuation { held.append($0) } }
    }
    func answerPrompt() {
        holdAuthorization = false
        held.forEach { $0.resume() }
        held = []
    }
    func post(_ notice: AttentionNotice) {
        posts.append(notice)
        live[notice.id] = notice
    }
    func remove(ids: [String]) { for id in ids { live[id] = nil } }
    func setDock(badge: Int, live: Int) {
        self.badge = badge
        liveSessions = live
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct SessionAttentionTests {
    private func fixture() throws -> (URL, SessionManager, AgentInstallRecord) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "session-attention-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manager = SessionManager(
            library: SessionLibrary(databaseURL: directory.appending(path: "data/history.sqlite"))
        )
        manager.environment = { (ProcessInfo.processInfo.environment, nil) }
        let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let binary = try #require(
            [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"]
                .map { package.appending(path: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        )
        return (directory, manager, AgentInstallRecord(name: "Mock", executable: binary.path))
    }

    private func option(_ id: String, _ kind: ACP.PermissionOptionKind) -> ACP.PermissionOption {
        .init(optionId: id, name: id, kind: kind)
    }

    @Test func aPermissionRequestPostsOnceAndAnsweringItRemovesTheNotice() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("write /tmp/attention.txt content") }
        await eventually { !controller.pendingPermissions.isEmpty }
        await eventually { sink.badge == 1 }
        let request = try #require(controller.pendingPermissions.first)
        let notice = try #require(sink.live.values.first)
        #expect(sink.posts.count == 1)
        #expect(notice.kind == .permission(requestID: request.id, rejectOperationID: request.operationID))
        #expect(notice.sessionID == controller.session.id)
        #expect(notice.body == "Permission needed")
        #expect(notice.title == controller.session.title && notice.title != "Agent session")

        let session = controller.session.id
        #expect(!attention.reject(requestID: UUID(), operationID: request.operationID, in: session))
        #expect(!attention.reject(requestID: request.id, operationID: request.operationID, in: UUID()))
        #expect(attention.reject(requestID: request.id, operationID: request.operationID, in: session))
        #expect(!attention.reject(requestID: request.id, operationID: request.operationID, in: session))
        await turn.value
        await eventually { sink.badge == 0 && !sink.live.keys.contains(notice.id) }
        #expect(controller.transcript.items.compactMap(\.permission).first?.outcome == .selected("reject"))
        await manager.closeAll()
    }

    @Test func theNoticeNamesTheToolAndKeepsOnlyOfferedActions() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let agentID = try #require(controller.session.agentSessionID)
        let turn = Task { await owner.send("slow") }
        await eventually { controller.status == .running }
        let answer = Task {
            await controller.requestPermission(
                for: .init(toolCallId: "t", title: "Run swift test"),
                options: [option("always", .allowAlways), option("no", .rejectOnce)],
                in: agentID
            )
        }
        await eventually { !sink.live.isEmpty }
        let request = try #require(controller.pendingPermissions.first)
        let notice = try #require(sink.live.values.first)
        #expect(notice.body == "Permission needed: Run swift test")
        #expect(notice.kind == .permission(requestID: request.id, rejectOperationID: request.operationID))
        let window = NSObject()
        manager.setShown(controller.session.id, in: window)
        try await waitUntil { sink.live.isEmpty }
        let update = ACP.SessionUpdate.toolCallUpdate(.init(toolCallId: "t", title: "Run swift build"))
        await controller.sessionUpdate(update, in: agentID, rawNotification: try rawUpdate(update, session: agentID))
        manager.setShown(nil, in: window)
        try await waitUntil { !sink.live.isEmpty }
        let repost = try #require(sink.live.values.first)
        let current = try #require(controller.pendingPermissions.first)
        #expect(current.callTitle == "Run swift build" && current.operationID != request.operationID)
        #expect(repost.body == "Permission needed")
        #expect(repost.kind == .permission(requestID: request.id, rejectOperationID: current.operationID))
        #expect(attention.reject(requestID: request.id, operationID: current.operationID, in: controller.session.id))
        #expect(await answer.value == .selected("no"))
        await owner.stop()
        await turn.value
        await manager.closeAll()
    }

    @Test func aLateOperationInvalidatesTheBannerWithoutPostingAnother() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let session = controller.session.id
        let agentID = try #require(controller.session.agentSessionID)
        let turn = Task { await owner.send("write attention.txt content") }
        try await waitUntil { !sink.live.isEmpty }
        let request = try #require(controller.pendingPermissions.first)
        let banner = try #require(sink.live.values.first)
        #expect(banner.kind == .permission(requestID: request.id, rejectOperationID: request.operationID))
        let call = request.toolCall.toolCallId
        let update = ACP.SessionUpdate.toolCallUpdate(
            .init(toolCallId: call, title: "Shell", kind: .execute, rawInput: ["command": "ls -la"])
        )
        await controller.sessionUpdate(update, in: agentID, rawNotification: try rawUpdate(update, session: agentID))
        #expect(owner.reason == "Allow? Shell")
        #expect(!attention.reject(requestID: request.id, operationID: request.operationID, in: session))
        let changed = try #require(controller.pendingPermissions.first)
        #expect(changed.id == request.id && changed.operationID != request.operationID)

        // Showing and leaving the session makes a new banner eligible under the same request ID.
        let window = NSObject()
        manager.setShown(session, in: window)
        try await waitUntil { sink.live.isEmpty }
        #expect(sink.posts == [banner])
        manager.setShown(nil, in: window)
        try await waitUntil { !sink.live.isEmpty }
        let repost = try #require(sink.live.values.first)
        #expect(repost.id == banner.id && repost.body == "Permission needed")
        #expect(repost.kind == .permission(requestID: request.id, rejectOperationID: changed.operationID))
        #expect(!attention.reject(requestID: request.id, operationID: request.operationID, in: session))
        #expect(attention.reject(requestID: request.id, operationID: changed.operationID, in: session))
        await turn.value
        await manager.closeAll()
    }

    @Test(arguments: [false, true])
    func rememberedOrAmbiguousRejectionsNeverBecomeNotificationActions(ambiguous: Bool) async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let agentID = try #require(controller.session.agentSessionID)
        let turn = Task { await owner.send("slow") }
        try await waitUntil { controller.status == .running }
        var choices = [option("yes", .allowOnce), option("never", .rejectAlways)]
        if ambiguous { choices += [option("no", .rejectOnce), option("skip", .rejectOnce)] }
        let call = ACP.ToolCallUpdate(toolCallId: "t", title: "Edit")
        let answer = Task {
            await controller.requestPermission(for: call, options: choices, in: agentID)
        }
        try await waitUntil { !sink.live.isEmpty }
        let request = try #require(controller.pendingPermissions.first)
        #expect(sink.live.values.first?.kind == .permission(requestID: request.id, rejectOperationID: nil))
        #expect(!attention.reject(requestID: request.id, operationID: request.operationID, in: controller.session.id))
        #expect(controller.pendingPermissions.first?.id == request.id)
        await owner.stop()
        _ = await answer.value
        await turn.value
        await manager.closeAll()
    }

    @Test func aSessionShownInTheKeyWindowIsNotNotifiedAndLeavingItNotifies() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let window = NSObject()
        manager.setShown(controller.session.id, in: window)
        let turn = Task { await owner.send("write /tmp/attention.txt content") }
        await eventually { !controller.pendingPermissions.isEmpty }
        // The badge counts what waits whether or not it is in front.
        await eventually { sink.badge == 1 }
        #expect(sink.live.isEmpty)

        manager.setShown(nil, in: window)
        await eventually { sink.live.count == 1 }
        manager.setShown(controller.session.id, in: window)
        await eventually { sink.live.isEmpty }
        manager.setShown(nil, in: window)
        await eventually { sink.live.count == 1 }
        #expect(sink.posts.count == 2)

        let request = try #require(controller.pendingPermissions.first)
        controller.answerPermission(request.id, with: "allow")
        await turn.value
        await manager.closeAll()
    }

    @Test func aFinishedTurnNotifiesUntilItIsSeen() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("hello")
        await eventually { sink.live.count == 1 }
        let notice = try #require(sink.live.values.first)
        #expect(notice.kind == .finished)
        #expect(notice.body == "The agent finished its turn")
        #expect(sink.badge == 0)

        owner.markSeen()
        await eventually { sink.live.isEmpty }
        await owner.send("again")
        await eventually { sink.live.count == 1 }
        #expect(sink.live.values.first?.id != notice.id)
        await manager.closeAll()
    }

    @Test func aFailedSessionNotifiesWithItsError() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("exit")
        await eventually { sink.live.values.contains { $0.kind == .failure } }
        let notice = try #require(sink.live.values.first { $0.kind == .failure })
        #expect(!notice.body.isEmpty)
        await manager.end(owner)
        await eventually { sink.live.isEmpty }
    }

    @Test func aFormRequestPostsAndCountsTowardTheBadge() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let request = ACP.ElicitationRequest(
            message: "Choose a name",
            mode: .form(.init(properties: ["name": .string(.init())])),
            scope: .session(try #require(controller.session.agentSessionID), toolCallId: nil)
        )
        let answer = Task { await controller.requestInput(request) }
        await eventually { !controller.pendingInputs.isEmpty }
        let pending = try #require(controller.pendingInputs.first)
        await eventually { sink.badge == 1 }
        let notice = try #require(sink.live.values.first)
        #expect(notice.kind == .input(requestID: pending.id))
        #expect(notice.body == "Choose a name")

        controller.answerInput(pending.id, with: .init(action: .decline))
        _ = await answer.value
        await eventually { sink.badge == 0 && !sink.live.keys.contains(notice.id) }
        await manager.closeAll()
    }

    @Test func aSessionWaitingForSignInNotifiesAndCountsTowardTheBadge() async throws {
        let (directory, manager, mock) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let agent = AgentInstallRecord(
            name: mock.name,
            executable: mock.executable,
            arguments: ["--auth", "--auth-file", directory.appending(path: "signed-in").path(percentEncoded: false)]
        )
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await eventually { sink.badge == 1 }
        let notice = try #require(sink.live.values.first)
        #expect(notice.kind == .signIn)
        #expect(notice.body == "Sign-in needed")
        #expect(notice.sessionID == owner.sessionID)

        await owner.signIn(with: "mock-login")
        await eventually { sink.badge == 0 && sink.live.isEmpty }
        await manager.closeAll()
    }

    @Test func authorizationIsRequestedOnceWhenTheFirstSessionStarts() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        try await Task.sleep(for: .milliseconds(50))
        #expect(sink.authorizations == 0)
        let first = manager.start(directory: directory, agent: agent)
        await eventually { sink.authorizations == 1 }
        let second = manager.start(directory: directory, agent: agent)
        await first.startup?.value
        await second.startup?.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(sink.authorizations == 1)
        await manager.closeAll()
    }

    @Test func nothingIsPostedBeforeTheSystemHasAnswered() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        sink.holdAuthorization = true
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("write /tmp/attention.txt content") }
        await eventually { !controller.pendingPermissions.isEmpty }
        await eventually { sink.badge == 1 }
        #expect(sink.authorizations == 1 && sink.posts.isEmpty)

        sink.answerPrompt()
        await eventually { sink.live.count == 1 }
        #expect(sink.posts.count == 1)
        let request = try #require(controller.pendingPermissions.first)
        controller.answerPermission(request.id, with: "allow")
        await turn.value
        await manager.closeAll()
    }

    private func failedResume(_ directory: URL, _ manager: SessionManager) async throws -> (LiveSession, SessionRecord)
    {
        let store = try await manager.library.store()
        let project = ProjectRecord(name: "Test", rootPath: directory.path)
        let agent = AgentInstallRecord(name: "Missing", executable: "/does-not-exist")
        let record = SessionRecord(
            projectID: project.id,
            agentInstallID: agent.id,
            agentSessionID: "saved",
            title: "Saved session",
            workingDirectory: directory.path
        )
        try await store.createProject(project)
        try await store.createAgentInstall(agent)
        try await store.createSession(record)
        let owner = try #require(manager.resume(record))
        await owner.startup?.value
        return (owner, record)
    }

    @Test func aFailureMovesFromTheLiveCountToTheBadge() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        #expect(sink.liveSessions == 0)
        let first = manager.start(directory: directory, agent: agent)
        let second = manager.start(directory: directory, agent: agent)
        await first.startup?.value
        await second.startup?.value
        await eventually { sink.liveSessions == 2 }
        await second.send("exit")
        await eventually { sink.liveSessions == 1 && sink.badge == 1 }
        await manager.end(first)
        await manager.end(second)
        await eventually { sink.liveSessions == 0 && sink.badge == 0 }
    }

    @Test func aStartupThatFailedBeforeHavingAControllerStillNotifies() async throws {
        let (directory, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let (owner, record) = try await failedResume(directory, manager)
        #expect(owner.controller == nil && owner.activity == .failed)
        await eventually { sink.live.count == 1 }
        let notice = try #require(sink.live.values.first)
        #expect(notice.kind == .failure && notice.sessionID == record.id && notice.title == "Saved session")
        #expect(notice.body.contains("/does-not-exist"))

        await manager.end(owner)
        await eventually { sink.live.isEmpty }
    }

    @Test func aFailureSeenInTheWindowIsNotAnnouncedAgainWhenTheUserLeaves() async throws {
        let (directory, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = RecordingSink()
        let attention = SessionAttention(sessions: manager, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        let (owner, record) = try await failedResume(directory, manager)
        await eventually { sink.live.count == 1 }

        let window = NSObject()
        manager.setShown(record.id, in: window)
        await eventually { sink.live.isEmpty }
        manager.setShown(nil, in: window)
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.live.isEmpty && sink.posts.count == 1)
        await manager.end(owner)
    }
}

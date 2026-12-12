import ACP
import ACPTesting
import Foundation
import Persistence
import TestSupport
import Testing

@testable import AgenthesiaCore
@testable import Workspace

/// A session started from the draft holds its first message until it is idle (ADR-0040).
@MainActor @Suite(.timeLimit(.minutes(1))) struct InitialPromptTests {
    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "initial-prompt-\(UUID())")
        let library: SessionLibrary
        var project: URL { directory.appending(path: "project") }

        init() throws {
            library = SessionLibrary(databaseURL: directory.appending(path: "data/history.sqlite"))
            try FileManager.default.createDirectory(
                at: directory.appending(path: "project"),
                withIntermediateDirectories: true
            )
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        func mock(_ arguments: [String] = []) throws -> AgentInstallRecord {
            let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
            let binary = try #require(
                [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"]
                    .map { package.appending(path: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
            )
            return AgentInstallRecord(name: "Mock", executable: binary.path, arguments: arguments)
        }

        @MainActor func owner() -> LiveSession {
            let owner = LiveSession(library: library)
            owner.environment = { (ProcessInfo.processInfo.environment, nil) }
            return owner
        }
    }

    private func userContent(_ controller: SessionController) -> [ACP.ContentBlock]? {
        controller.transcript.items.compactMap(\.message).first { $0.role == .user }?.content
    }

    @Test func theDraftIsSubmittedAtTheFirstIdleStateWithItsAttachments() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = fixture.project.appending(path: "notes.txt")
        try "notes".write(to: file, atomically: true, encoding: .utf8)
        let owner = fixture.owner()
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        owner.turnEnded = { continuation.yield($0) }
        await owner.start(
            directory: fixture.project,
            agent: try fixture.mock(),
            initialPrompt: PromptDraft(text: "hello", attachments: [file])
        )
        let controller = try #require(owner.controller)
        #expect(owner.initialPrompt == nil)
        #expect(owner.errorMessage == nil)
        var ends = stream.makeAsyncIterator()
        #expect(await ends.next(isolation: #isolation)?.reason == .finished(.endTurn))
        let content = try #require(userContent(controller))
        #expect(content.count == 2)
        guard case .text(let text) = content.first, case .resourceLink(let link) = content.last else {
            Issue.record("Unexpected content \(content)")
            return
        }
        #expect(text.text == "hello")
        #expect(link.uri == file.absoluteString)
        #expect(controller.transcript.items.last?.message?.text.hasPrefix("Echo: hello") == true)
        #expect(controller.queuedPrompts.isEmpty)
        await owner.close()
        // The prompt is part of the session's history like a typed one.
        let restored = try await SessionController.restore(id: controller.session.id, store: fixture.library.store())
        #expect(restored.transcript == controller.transcript)
    }

    @Test func theStartLineNamesWhereTheSessionWorksOnceItsPlaceIsKnown() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = fixture.owner()
        #expect(owner.startLine == nil)
        await owner.start(directory: fixture.project, agent: try fixture.mock(), initialPrompt: PromptDraft(text: "hi"))
        #expect(owner.startPlace == .projectFolder && owner.fetching == nil)
        #expect(owner.startLine == "Starting Mock in the project folder…")
        await owner.close()
    }

    @Test func aSessionThatNeedsSignInSubmitsTheDraftAfterSignIn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let signInFile = fixture.directory.appending(path: "signed-in")
        let owner = fixture.owner()
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        owner.turnEnded = { continuation.yield($0) }
        await owner.start(
            directory: fixture.project,
            agent: try fixture.mock(["--auth", "--auth-file", signInFile.path(percentEncoded: false)]),
            initialPrompt: PromptDraft(text: "hello")
        )
        #expect(owner.signIn != nil)
        #expect(owner.initialPrompt == PromptDraft(text: "hello"))
        let controller = try #require(owner.controller)
        #expect(userContent(controller) == nil)
        await owner.signIn(with: "mock-login")
        #expect(owner.signIn == nil)
        #expect(owner.initialPrompt == nil)
        var ends = stream.makeAsyncIterator()
        #expect(await ends.next(isolation: #isolation)?.reason == .finished(.endTurn))
        #expect(userContent(controller) == [.init(text: "hello")])
        await owner.close()
    }

    enum ImageFailure: CaseIterable { case collision, beforeAppend, afterAppend, replaced }

    @Test(arguments: ImageFailure.allCases)
    func failedImageSubmissionRollsBackOnlyItsOwnUncommittedCopies(_ failure: ImageFailure) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = fixture.project.appending(path: "external.txt")
        let external = Data("external".utf8)
        try external.write(to: file)
        var draft = PromptDraft(text: "hello", attachments: [file])
        let images = [Data("first".utf8), Data("second".utf8)]
        for image in images { try draft.attachImage(image, extension: "png", in: nil) }
        let owner = fixture.owner()
        // Pause after choosing the working directory but before the first prompt.
        let signInFile = fixture.directory.appending(path: "signed-in")
        await owner.start(
            directory: nil,
            agent: try fixture.mock(["--auth", "--auth-file", signInFile.path]),
            scratchRoot: fixture.directory.appending(path: "scratch"),
            initialPrompt: draft
        )
        try #require(owner.signIn != nil)
        let controller = try #require(owner.controller)
        let folder = try #require(owner.workingDirectory)
        let copies = draft.attachments.dropFirst().map { folder.appending(component: $0.lastPathComponent) }
        let store = try await fixture.library.store()
        if failure == .collision {
            try external.write(to: copies[1])
        } else {
            controller.appendEvents = { events, id in
                for event in events where event.kind == SessionEvent.kind {
                    if case .promptMessage = try JSONDecoder().decode(SessionEvent.self, from: event.payload) {
                        if failure == .afterAppend { _ = try await store.append(events, to: id) }
                        if failure == .replaced { try external.write(to: copies[0], options: .atomic) }
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                }
                return try await store.append(events, to: id)
            }
        }
        await owner.signIn(with: "mock-login")
        await owner.close()
        #expect(owner.errorMessage != nil)
        #expect(owner.initialPrompt == draft)
        #expect(try Data(contentsOf: file) == external)
        #expect(try draft.attachments.dropFirst().map { try Data(contentsOf: $0) } == images)
        let saved = try await SessionController.restore(id: controller.session.id, store: store)
        #expect(saved.transcript.sequence > 0)
        if failure == .afterAppend {
            #expect(userContent(saved) == LiveSession.content("hello", attachments: [file] + copies, checkout: nil))
            #expect(try copies.map { try Data(contentsOf: $0) } == images)
        } else {
            #expect(userContent(saved) == nil)
            for (index, copy) in copies.enumerated() {
                if (failure == .collision && index == 1) || (failure == .replaced && index == 0) {
                    #expect(try Data(contentsOf: copy) == external)
                } else {
                    #expect(!FileManager.default.fileExists(atPath: copy.path))
                }
            }
        }
    }

    @Test(arguments: ["initialize", "session/new", "retry"])
    func startupTimeoutNamesTheRequestAndKeepsTheDraft(stage: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = fixture.owner()
        #expect(owner.startupTimeout == .seconds(20))
        owner.startupTimeout = .seconds(2)
        let draft = PromptDraft(text: "hello", attachments: [fixture.project])
        let method = stage == "retry" ? "session/new" : stage
        var steps: [Scenario.Step] = []
        if stage != "initialize" {
            steps.append(
                .expectRequest(
                    method: "initialize",
                    response: .result(["protocolVersion": 1, "authMethods": [["id": "login", "name": "Sign in"]]])
                )
            )
        }
        if stage == "retry" {
            steps.append(.expectRequest(method: "session/new", response: .error(.init(code: -32000, message: "Login"))))
            steps.append(.expectRequest(method: "authenticate", response: .result([:])))
        }
        steps.append(.expectRequest(method: method, response: nil, deferAs: "pending"))
        steps.append(.delay(milliseconds: 30_000))
        let script = fixture.directory.appending(path: "silent.json")
        try JSONEncoder().encode(Scenario(steps)).write(to: script)
        await owner.start(
            directory: fixture.project,
            agent: try fixture.mock(["--scenario", script.path]),
            initialPrompt: draft
        )
        if stage == "retry" {
            #expect(owner.state == .signingIn)
            await owner.signIn(with: "login")
        }
        #expect(owner.state == .ended(.failed))
        #expect(owner.errorMessage == "The command did not answer ACP \(method) within 2 seconds.")
        #expect(owner.initialPrompt == draft)
        #expect(try await fixture.library.history().isEmpty)
        await owner.close()
    }

    @Test func aFailedStartKeepsTheDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = fixture.owner()
        let draft = PromptDraft(text: "hello", attachments: [fixture.project])
        await owner.start(
            directory: fixture.project,
            agent: AgentInstallRecord(name: "Missing", executable: "/does-not-exist"),
            initialPrompt: draft
        )
        #expect(owner.errorMessage != nil)
        #expect(!owner.isLive)
        #expect(owner.initialPrompt == draft)
        await owner.close()
        #expect(try await fixture.library.history().isEmpty)
    }

    @Test func cancellingTheStartKeepsTheDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = fixture.owner()
        let gate = AsyncStream<Void>.makeStream()
        // Startup waits for the login shell; closing then cancels it before the agent runs.
        owner.environment = {
            for await _ in gate.stream {}
            return (ProcessInfo.processInfo.environment, nil)
        }
        owner.begin(
            .new(directory: fixture.project, agent: try fixture.mock(), worktreesRoot: nil, additionalDirectories: []),
            initialPrompt: PromptDraft(text: "hello")
        )
        #expect(owner.isStarting)
        let closing = Task { await owner.close() }
        try await waitUntil { owner.isClosed }
        gate.continuation.finish()
        await closing.value
        #expect(!owner.isLive)
        #expect(owner.errorMessage == nil)
        #expect(owner.initialPrompt == PromptDraft(text: "hello"))
        #expect(owner.controller == nil)
        #expect(try await fixture.library.history().isEmpty)
    }

    @Test func theCheckoutNamesTheWorktreeBaseOrTheFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(await DraftCheckout.of(fixture.project) == .folder)
        for inProjectFolder in [false, true] {
            #expect(DraftCheckout.folder.title(inProjectFolder: inProjectFolder) == "Project folder")
            #expect(
                DraftCheckout.folder.help(inProjectFolder: inProjectFolder)
                    == "Not a Git repository: the session works in the folder itself."
            )
        }
        let main = DraftCheckout.worktree(from: "main", checkout: "main")
        #expect(main.title(inProjectFolder: false) == "New worktree from main")
        #expect(
            DraftCheckout.worktree(from: "origin/main", checkout: "main").title(inProjectFolder: false)
                == "New worktree from origin/main"
        )
        #expect(main.help(inProjectFolder: false).contains("Uncommitted and untracked files are not copied"))
        // The project folder of a Git project (ADR-0043).
        #expect(main.title(inProjectFolder: true) == "Project folder")
        #expect(
            DraftCheckout.worktree(from: "origin/main", checkout: "main").help(inProjectFolder: true)
                == "The agent works in your checkout. Edits land on main directly and are not isolated from your own changes."
        )
        try await SessionWorkspace.git(["init", "-q", "-b", "main"], in: fixture.project)
        #expect(await DraftCheckout.of(fixture.project) == .worktree(from: "main", checkout: "main"))
    }

    @Test func emptyDraftsHaveNothingToSend() {
        #expect(PromptDraft().isEmpty)
        #expect(PromptDraft(text: " \n").isEmpty)
        #expect(!PromptDraft(text: "hi").isEmpty)
        #expect(!PromptDraft(attachments: [URL(filePath: "/tmp")]).isEmpty)
    }

    @Test func projectsAreOrderedByTheirNewestSession() {
        let old = ProjectRecord(name: "Old", rootPath: "/old")
        let new = ProjectRecord(name: "New", rootPath: "/new")
        let unused = ProjectRecord(name: "Unused", rootPath: "/unused")
        let agent = UUID()
        func session(_ project: ProjectRecord, _ time: TimeInterval) -> SessionRecord {
            SessionRecord(
                projectID: project.id,
                agentInstallID: agent,
                workingDirectory: project.rootPath,
                createdAt: Date(timeIntervalSince1970: time)
            )
        }
        let scratch = ProjectRecord(name: "No project", rootPath: "/scratch")
        let history = [session(old, 1), session(new, 2), session(old, 0), session(scratch, 3)]
        #expect(
            ProjectRecord.recent([unused, old, new, scratch], history: history, scratchPath: "/scratch").map(\.name)
                == ["New", "Old", "Unused"]
        )
        #expect(
            ProjectRecord.recent([unused, old], history: [], scratchPath: "/scratch").map(\.name) == ["Unused", "Old"]
        )
    }
}

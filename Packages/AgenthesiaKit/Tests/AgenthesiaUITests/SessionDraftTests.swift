import ACP
import AppKit
import Foundation
import Persistence
import SwiftUI
import TestSupport
import Testing

@testable import AgentRuntime
@testable import AgenthesiaCore
@testable import AgenthesiaUI

/// The draft screen's model: defaults, Send, and the draft coming back after a failed or cancelled start (ADR-0040).
@MainActor @Suite(.timeLimit(.minutes(1))) struct SessionDraftTests {
    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "session-draft-\(UUID())")
        let sessions: SessionManager
        let model: SessionWindowModel

        @MainActor init(catalog: AgentCatalog? = nil) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            sessions = SessionManager(
                library: SessionLibrary(databaseURL: directory.appending(path: "history.sqlite")),
                worktreesRoot: directory.appending(path: "trees"),
                scratchRoot: directory.appending(path: "scratch")
            )
            sessions.environment = { (ProcessInfo.processInfo.environment, nil) }
            model = SessionWindowModel(sessions: sessions, catalog: catalog)
        }

        @MainActor func remove() async {
            model.close()
            await sessions.closeAll()
            try? FileManager.default.removeItem(at: directory)
        }

        func mock(_ arguments: [String] = []) throws -> AgentCatalog.Choice {
            let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
            let binary = try #require(
                [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"]
                    .map { package.appending(path: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
            )
            return .custom(.init(executable: binary.path, arguments: arguments))
        }
    }

    @Test func theDraftDefaultsToTheNewestProjectAndAnEmptyDraftStartsNothing() async throws {
        let fixture = try Fixture()
        let store = try await fixture.sessions.library.store()
        let agent = AgentInstallRecord(name: "Test", executable: "unused")
        try await store.createAgentInstall(agent)
        var projects: [ProjectRecord] = []
        for (index, name) in ["Older", "Newer"].enumerated() {
            let project = ProjectRecord(name: name, rootPath: fixture.directory.appending(path: name).path)
            try await store.createProject(project)
            try await store.createSession(
                SessionRecord(
                    projectID: project.id,
                    agentInstallID: agent.id,
                    workingDirectory: project.rootPath,
                    createdAt: Date(timeIntervalSince1970: Double(index))
                )
            )
            projects.append(project)
        }
        let model = fixture.model
        await model.refresh()
        #expect(model.recentProjects.map(\.name) == ["Newer", "Older"])
        #expect(model.selectedDirectory?.path(percentEncoded: false).hasSuffix("/Newer/") == true)
        model.draftDirectory = URL(filePath: projects[0].rootPath)
        #expect(model.selectedDirectory == URL(filePath: projects[0].rootPath))
        // Without a catalog only a custom command can start a session.
        #expect(model.selectedAgent == nil && !model.canStartDraft)
        model.draftAgent = try fixture.mock()
        #expect(model.selectedAgent == model.draftAgent)
        #expect(!model.canStartDraft)
        model.draft.text = " \n"
        model.startDraft()
        #expect(model.owner == nil && fixture.sessions.owners.isEmpty && model.showingSetup)
        model.draft.text = "hello"
        #expect(model.canStartDraft)
        await fixture.remove()
    }

    @Test func theHeadingAsksWhatToBuildInTheProjectOrToChooseOne() {
        let heading = DraftHeading(project: "agenthesia")
        #expect(heading.lead == "What should we build in" && heading.menu == "agenthesia" && heading.end == "?")
        #expect(heading.text == "What should we build in agenthesia?")
        let none = DraftHeading(project: nil)
        #expect(none.lead == nil && none.menu == "Choose a project to start" && none.end.isEmpty)
        #expect(none.text == "Choose a project to start")
    }

    @Test func aDraftWithoutAProjectAsksWhatToWorkOnAndOffersTheWayBack() {
        let heading = DraftHeading(project: "agenthesia", withoutProject: true)
        #expect(heading.lead == "What should we work on?" && heading.menu == nil && heading.end.isEmpty)
        #expect(heading.text == "What should we work on?" && heading.alternative == "in a project")
        #expect(DraftHeading(project: "agenthesia").alternative == "or start without a project")
        #expect(DraftHeading(project: nil).alternative == "or start without a project")
    }

    @Test func startingWithoutAProjectNeedsNoProjectAndIsPerDraft() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        model.draftAgent = try fixture.mock()
        model.draft = PromptDraft(text: "Plan a trip")
        // No project in history and none picked.
        #expect(model.selectedDirectory == nil && !model.canStartDraft)
        model.draftWithoutProject = true
        #expect(model.canStartDraft)
        model.draftWithoutProject = false
        #expect(!model.canStartDraft)
        model.draftWithoutProject = true
        model.startDraft()
        // Send clears the choice with the text: the next draft is in a project again.
        #expect(!model.draftWithoutProject && model.draft.isEmpty)
        let owner = try #require(model.owner)
        await owner.startup?.value
        let session = try #require(owner.controller?.session)
        let scratch = fixture.sessions.scratchPath
        #expect(session.workingDirectory.hasPrefix(scratch + "/plan-a-trip-"))
        #expect(session.baseRevision == nil && session.branch == nil)
        // Known at once, before the history has been read (the session may still be starting).
        #expect(owner.startPlace == .newFolder && model.displaysSessionWithoutProject)
        await model.refresh()
        let project = try #require(model.projects.first { $0.id == session.projectID })
        #expect(project.name == "No project" && model.isScratch(project))
        // The project menu never offers it, so it is not the next draft's default either.
        #expect(model.recentProjects.isEmpty && model.selectedDirectory == nil)
        let row = try #require(model.sidebar.rows.first { $0.project?.id == project.id })
        #expect(model.isScratch(row.project))
        model.sidebarQuery = "no proj"
        #expect(model.sidebar.rows.count == 1)
        model.sidebarQuery = ""
        // Nothing to review in a session without a project.
        #expect(model.displaysSessionWithoutProject && !model.canReview && !model.canDiscard && !model.canMerge)
        // New Session in Project on its row opens a draft without a project.
        model.newSession(in: project)
        #expect(model.showingSetup && model.draftWithoutProject)
        await fixture.remove()
    }

    @Test func aFailedStartWithoutAProjectReturnsToADraftWithoutOne() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        model.draftAgent = .custom(.init(executable: "/does-not-exist", arguments: []))
        model.draft = PromptDraft(text: "hello")
        model.draftWithoutProject = true
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        model.prepareRetry()
        #expect(model.inDraft && model.draftWithoutProject && model.draftError != nil)
        // The executable was checked first, so no folder was made.
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: "scratch").path))
        await fixture.remove()
    }

    @Test func theProjectMenuListsRecentProjectsAndMarksTheDrafts() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        // No history and nothing picked: the heading asks for a project.
        #expect(model.draftProjectName == nil && model.recentProjects.isEmpty)
        let store = try await fixture.sessions.library.store()
        let agent = AgentInstallRecord(name: "Test", executable: "unused")
        try await store.createAgentInstall(agent)
        var projects: [ProjectRecord] = []
        for (index, name) in ["Older", "Newer"].enumerated() {
            let project = ProjectRecord(name: name, rootPath: fixture.directory.appending(path: "dir-\(name)").path)
            try await store.createProject(project)
            try await store.createSession(
                SessionRecord(
                    projectID: project.id,
                    agentInstallID: agent.id,
                    workingDirectory: project.rootPath,
                    createdAt: Date(timeIntervalSince1970: Double(index))
                )
            )
            projects.append(project)
        }
        await model.refresh()
        // The default is the newest project, named as recorded rather than by its folder.
        #expect(model.recentProjects.map(\.name) == ["Newer", "Older"])
        #expect(model.recentProjects.map(model.isDraftProject) == [true, false])
        #expect(model.draftProjectName == "Newer")
        // A folder panel's URL has no trailing slash; it still marks the known project.
        model.draftDirectory = URL(filePath: projects[0].rootPath)
        #expect(model.recentProjects.map(model.isDraftProject) == [false, true])
        #expect(model.draftProjectName == "Older")
        // An unknown folder marks nothing and is named after itself.
        model.draftDirectory = fixture.directory.appending(path: "elsewhere")
        #expect(model.recentProjects.map(model.isDraftProject) == [false, false])
        #expect(model.draftProjectName == "elsewhere")
        await fixture.remove()
    }

    @Test func newSessionInProjectOpensTheDraftWithThatProject() async throws {
        let fixture = try Fixture()
        let store = try await fixture.sessions.library.store()
        let agent = AgentInstallRecord(name: "Test", executable: "unused")
        try await store.createAgentInstall(agent)
        var records: [SessionRecord] = []
        for (index, name) in ["Older", "Newer"].enumerated() {
            let project = ProjectRecord(name: name, rootPath: fixture.directory.appending(path: name).path)
            try await store.createProject(project)
            let record = SessionRecord(
                projectID: project.id,
                agentInstallID: agent.id,
                workingDirectory: project.rootPath,
                createdAt: Date(timeIntervalSince1970: Double(index))
            )
            try await store.createSession(record)
            records.append(record)
        }
        let model = fixture.model
        await model.refresh()
        await model.showHistory(records[1])
        #expect(!model.showingSetup)
        #expect(model.windowTitle == records[1].title ?? "New Session" && model.windowSubtitle == "Newer")
        model.draft.text = "keep me"
        // The row of the older session names its project, and the newest one is the draft's default.
        let row = try #require(
            model.sidebar.sections.flatMap(\.rows).first { $0.id == AnyHashable(records[0].id) }
        )
        let project = try #require(row.project)
        model.newSession(in: project)
        #expect(model.showingSetup && model.sidebarSelection == nil)
        #expect(model.selectedDirectory == URL(filePath: project.rootPath, directoryHint: .isDirectory))
        #expect(project.name == "Older" && model.draft.text == "keep me")
        // The previous session stays displayed behind the draft, but the window does not name it.
        #expect(model.windowTitle == "New Session" && model.windowSubtitle.isEmpty)
        await fixture.remove()
    }

    /// Two live MockAgent sessions in one window, both idle; the second is displayed.
    private func twoSessions(_ fixture: Fixture) async throws -> (first: LiveSession, second: LiveSession) {
        let model = fixture.model
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock()
        var owners: [LiveSession] = []
        for text in ["first", "second"] {
            model.draft = PromptDraft(text: text)
            model.showingSetup = true
            model.startDraft()
            let owner = try #require(model.owner)
            await owner.startup?.value
            let controller = try #require(owner.controller)
            try await waitUntil { controller.status == .idle && controller.transcript.items.count > 1 }
            owners.append(owner)
        }
        return (owners[0], owners[1])
    }

    @Test func eachSessionKeepsItsComposerDraft() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, second) = try await twoSessions(fixture)
        let file = fixture.directory.appending(path: "notes.txt")

        model.show(first)
        #expect(model.composer == ComposerDraft())
        model.composer.message = PromptDraft(text: "for the first", attachments: [file])
        model.show(second)
        #expect(model.composer == ComposerDraft())
        model.composer.message.text = "for the second"
        model.show(first)
        #expect(model.composer.message == PromptDraft(text: "for the first", attachments: [file]))
        model.show(second)
        #expect(model.composer.message.text == "for the second")

        // The window's draft for a new session is separate, and an emptied composer is not kept.
        model.showingSetup = true
        #expect(model.draft.isEmpty)
        model.show(second)
        model.composer.message.text = ""
        #expect(model.composerDrafts.count == 1)
        await fixture.remove()
    }

    /// Starts a turn in `owner` that waits for a permission answer, and queues `texts` behind it.
    private func queue(_ texts: [String], in owner: LiveSession) async throws -> [QueuedPrompt] {
        let controller = try #require(owner.controller)
        #expect(await owner.submit("/write note.txt hello", attachments: [], intent: .whenReady))
        try await waitUntil { controller.status == .running && controller.pendingPermissions.isEmpty == false }
        for text in texts { #expect(await owner.submit(text, attachments: [], intent: .whenReady)) }
        return controller.queuedPrompts
    }

    /// Ends the turn `queue(_:in:)` started.
    private func endTurn(_ controller: SessionController) async throws {
        controller.answerPermission(try #require(controller.pendingPermissions.first).id, with: "reject")
        try await waitUntil { controller.status == .idle }
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func aQueueEditSurvivesSwitchingAndBecomesADraftOnceItsMessageIsGone() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, second) = try await twoSessions(fixture)
        model.show(first)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["queued"], in: first).first)

        model.composer.message.text = "typed"
        model.composer.edit(entry)
        model.settleQueueEdit()
        #expect(model.composer.message.text == "queued" && model.composer.editingQueueID == entry.id)
        model.show(second)
        model.settleQueueEdit()
        model.show(first)
        model.settleQueueEdit()
        #expect(model.composer.message.text == "queued" && model.composer.editingQueueID == entry.id)

        // The typed text is kept with the draft it replaced; nothing is lost and no error shows.
        try await controller.removeQueuedPrompt(entry.id)
        model.show(second)
        model.show(first)
        model.settleQueueEdit()
        #expect(model.composer.message.text == "queued\n\ntyped" && model.composer.editingQueueID == nil)
        #expect(model.composer.editLeftQueue == .removed && model.errorMessage == nil && controller.queueEdits == 0)
        // An emptied draft forgets the line; a new edit starts without it.
        model.composer.message.text = ""
        #expect(model.composerDrafts[controller.session.id] == nil)
        await fixture.remove()
    }

    /// A turn that ends while a queued message is edited must not send its old text (#390).
    @Test func aTurnThatEndsDuringAnEditLeavesTheMessageQueued() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["queued"], in: first).first)

        model.composer.edit(entry)
        model.settleQueueEdit()
        try await endTurn(controller)
        // Still idle after the yields: no drain started a turn.
        #expect(controller.status == .idle && controller.queuedPrompts.map(\.id) == [entry.id])
        #expect(controller.queueEdits == 1)

        // Save writes the new text and releases the hold; the queue drains as the turn's end would have.
        model.composer.message.text = "edited"
        await model.saveQueueEdit(model.composer, in: controller)
        #expect(model.composer.editingQueueID == nil && model.errorMessage == nil)
        model.settleQueueEdit()
        #expect(controller.queueEdits == 0)
        try await waitUntil { controller.queuedPrompts.isEmpty }
        let sent = controller.transcript.items.compactMap(\.message).last { $0.localPromptID == entry.id }
        #expect(sent?.text == "edited")
        await fixture.remove()
    }

    @Test func switchingAwayFromAnUnchangedEditReleasesTheHold() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, second) = try await twoSessions(fixture)
        model.show(first)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["queued"], in: first).first)
        model.composer.edit(entry)
        model.settleQueueEdit()
        #expect(controller.queueEdits == 1)
        model.settleQueueEdit()
        #expect(controller.queueEdits == 1)

        // Another session in the window releases it; coming back while the message is queued holds again.
        model.show(second)
        model.settleQueueEdit()
        #expect(controller.queueEdits == 0)
        model.show(first)
        model.settleQueueEdit()
        #expect(controller.queueEdits == 1)
        // So does New Session, which keeps the session behind the draft; coming back holds again.
        model.showingSetup = true
        model.settleQueueEdit()
        #expect(model.showingSetup && controller.queueEdits == 0)
        model.show(first)
        model.settleQueueEdit()
        #expect(controller.queueEdits == 1)
        model.close()
        #expect(controller.queueEdits == 0)
        await fixture.remove()

        let cancelling = try Fixture()
        let (owner, _) = try await twoSessions(cancelling)
        cancelling.model.show(owner)
        let session = try #require(owner.controller)
        cancelling.model.composer.edit(try #require(try await queue(["queued"], in: owner).first))
        cancelling.model.settleQueueEdit()
        try await endTurn(session)
        #expect(session.queuedPrompts.count == 1)
        cancelling.model.composer.finishEditing()
        cancelling.model.settleQueueEdit()
        #expect(session.queueEdits == 0)
        try await waitUntil { session.queuedPrompts.isEmpty }
        await cancelling.remove()
    }

    @Test func settlingChecksOnlyTheAffectedSessionFromBothTheRowAndTheToolbar() async throws {
        let fixture = try Fixture()
        let (first, second) = try await twoSessions(fixture)
        let editor = fixture.model
        let other = SessionWindowModel(sessions: fixture.sessions)
        let controller = try #require(first.controller)
        editor.show(first)
        editor.composer.edit(try #require(try await queue(["first draft"], in: first).first))
        editor.composer.message.text = "keep this edit"
        try await controller.stop()
        try await waitUntil { controller.status == .idle }
        editor.showBoard()
        other.show(second)
        try #require(other.canSettle(first))
        await other.settle(first)
        #expect(other.alertTitle == "Unsaved Queue Edit" && first.isLive)
        other.alertMessage = nil
        await other.endSession()
        #expect(!second.isLive && other.alertMessage == nil)
        other.show(first)
        await other.toggleSettled()
        #expect(other.alertMessage != nil && first.isLive)
        editor.show(first)
        #expect(editor.composer.message.text == "keep this edit")
        editor.composer.finishEditing()
        await other.endSession()
        #expect(!first.isLive)
        other.close()
        await fixture.remove()
    }

    @Test func anotherWindowCannotFinishASessionWithAnUnsavedQueueEdit() async throws {
        let fixture = try await MergeWindowTests().fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let model = fixture.model
        let editor = SessionWindowModel(sessions: model.sessions)
        editor.show(fixture.owner)
        let controller = try #require(fixture.owner.controller)
        let entry = try #require(try await queue(["original"], in: fixture.owner).first)
        try await controller.stop()
        try await waitUntil { controller.status == .idle }
        try #require(controller.queuePaused && controller.queuedPrompts.first?.id == entry.id)
        let file = URL(filePath: fixture.record.workingDirectory).appending(path: "file")
        try "edited".write(to: file, atomically: true, encoding: .utf8)

        // Both confirmations were prepared before the edit.
        await model.requestMerge()
        let merge = try #require(model.merge)
        merge.message = "Update file"
        try #require(merge.canMerge)
        model.merge = nil
        await model.requestDiscard(fixture.record)
        let discard = try #require(model.pendingDiscard)
        editor.composer.edit(entry)
        editor.composer.message.text = "corrected"
        editor.showBoard()
        await model.confirmMerge(merge)
        #expect(merge.failure?.localizedDescription.contains("queued message edit") == true)
        await model.confirmDiscard(discard)
        #expect(model.alertMessage?.contains("queued message edit") == true)
        #expect(fixture.owner.isLive && model.outcomes.isEmpty && FileManager.default.fileExists(atPath: file.path))
        await model.requestMerge()
        await model.requestDiscard(fixture.record)
        #expect(model.merge == nil && model.pendingDiscard == nil)

        editor.show(fixture.owner)
        #expect(editor.composer.message.text == "corrected")
        await editor.saveQueueEdit(editor.composer, in: controller)
        #expect(controller.queuedPrompts.first?.text == "corrected")
        await model.requestDiscard(fixture.record)
        #expect(model.pendingDiscard != nil)
        editor.close()
        model.close()
        await model.sessions.closeAll()
    }

    @Test func changedEditsHoldTheirOwnQueuesOffscreenUntilSaveOrCancel() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, second) = try await twoSessions(fixture)
        let a = try #require(first.controller)
        let b = try #require(second.controller)
        _ = NSApplication.shared
        let window = OffscreenWindow(size: .init(width: 1000, height: 700))
        window.contentView = NSHostingView(rootView: RootView(model: model))
        window.orderFront(nil)
        defer { window.close() }

        model.show(first)
        let entry = try #require(try await queue(["original"], in: first).first)
        model.composer.edit(entry)
        model.composer.message.text = "corrected"
        try await waitUntil { a.queueEdits == 1 }
        try await endTurn(a)
        #expect(model.hasUnsavedQueueEdits && model.reason(of: first) == "Queue waiting for edit")
        model.show(second)
        model.composer.edit(try #require(try await queue(["another"], in: second).first))
        model.composer.message.text = "second edit"
        try await waitUntil { b.queueEdits == 1 }
        #expect(a.queueEdits == 1 && a.queuedPrompts.first?.id == entry.id)
        model.showBoard()
        try await endTurn(b)
        #expect(model.hasUnsavedQueueEdits && b.queueEdits == 1 && b.queuedPrompts.count == 1)

        model.show(first)
        await model.saveQueueEdit(model.composer, in: a)
        try await waitUntil { a.queueEdits == 0 && a.queuedPrompts.isEmpty }
        #expect(a.transcript.items.compactMap(\.message).last { $0.localPromptID == entry.id }?.text == "corrected")
        #expect(b.queueEdits == 1)
        model.show(second)
        model.composer.finishEditing()
        try await waitUntil { b.queueEdits == 0 && b.queuedPrompts.isEmpty }
        #expect(!model.hasUnsavedQueueEdits)
        await fixture.remove()
    }

    @Test(arguments: [false, true])
    func aDisconnectedQueueEditCanBeCopiedOrCancelledWithoutTheAgent(missingAgent: Bool) async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let choice = try fixture.mock()
        let mock = try #require(model.record(for: choice))
        let executable = fixture.directory.appending(path: "mock")
        try FileManager.default.createSymbolicLink(atPath: executable.path, withDestinationPath: mock.executable)
        model.start(directory: fixture.directory, executable: executable.path, arguments: ["--reopen"])
        let owner = try #require(model.owner)
        await owner.startup?.value
        let session = try #require(owner.controller)
        let entry = try #require(try await queue(["original"], in: owner).first)
        let previous = PromptDraft(text: "previous", attachments: [fixture.directory])
        let text = "unsaved **literal**\nsecond line"
        let other = SessionWindowModel(sessions: fixture.sessions)
        defer { other.close() }
        other.show(owner)
        _ = NSApplication.shared
        let window = OffscreenWindow(size: .init(width: 1000, height: 700))
        window.contentView = NSHostingView(rootView: RootView(model: model))
        window.orderFront(nil)
        defer { window.close() }
        model.composer.message = previous
        model.composer.edit(entry)
        model.composer.message.text = text
        try await waitUntil { session.queueEdits == 1 }
        #expect(QueueEditRecovery(model: model, saving: false) == nil)
        if !missingAgent {
            other.composer.edit(entry)
            other.composer.message.text = "other window"
            other.settleQueueEdit()
            #expect(session.queueEdits == 2)
        }
        await owner.close()
        await model.refresh()
        let recovery = try #require(QueueEditRecovery(model: model, saving: false))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        recovery.copy(to: board)
        #expect(board.string(forType: .string) == text && model.hasUnsavedQueueEdits)
        model.showBoard()
        recovery.cancel()
        #expect(QueueEditRecovery(model: model, saving: false) == nil && model.hasUnsavedQueueEdits)
        await model.showHistory(session.session)
        #expect(QueueEditRecovery(model: model, saving: false)?.text == text)

        if missingAgent {
            // The new owner cannot even load a controller. The previous draft must still be recoverable.
            try FileManager.default.removeItem(at: executable)
            model.continueRestored()
            await model.owner?.startup?.value
            #expect(model.owner?.state == .ended(.failed) && model.displayed == nil)
            let failed = try #require(QueueEditRecovery(model: model, saving: false))
            #expect(failed.text == text)
            failed.cancel()
            #expect(model.composerDrafts[session.session.id]?.message == previous)
            await model.endSession()
            #expect(fixture.sessions.settledIDs.contains(session.session.id))
        } else {
            await other.refresh()
            try #require(other.canContinue)
            other.continueRestored()
            await other.owner?.startup?.value
            let resumed = try #require(other.displayed)
            try #require(resumed.status == .idle && resumed !== session)
            other.settleQueueEdit()
            try await waitUntil { resumed.queueEdits == 2 }
            #expect(resumed.queuedPrompts.first?.text == "original" && resumed.queuePaused)
            #expect(other.composer.message.text == "other window" && other.composer.editingQueueID == entry.id)
            let saved = try #require(QueueEditRecovery(model: model, saving: false))
            saved.cancel()
            try await waitUntil { resumed.queueEdits == 1 }
            #expect(model.composer.message == previous && other.hasUnsavedQueueEdits)
        }
        #expect(!model.hasUnsavedQueueEdits && QueueEditRecovery(model: model, saving: false) == nil)
        await fixture.remove()
    }

    @Test func closeAndQuitProtectOnlyUnsavedQueueEditsEvenWhileShowingTheDraft() async throws {
        let fixture = try Fixture()
        let (first, second) = try await twoSessions(fixture)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["original"], in: first).first)
        let other = SessionWindowModel(sessions: fixture.sessions)
        other.show(first)
        other.composer.edit(entry)
        other.settleQueueEdit()
        #expect(!other.hasUnsavedQueueEdits)
        other.composer.message.text = "unsaved"
        #expect(other.hasUnsavedQueueEdits && !fixture.model.hasUnsavedQueueEdits)
        other.composer.message.text = entry.text
        #expect(!other.hasUnsavedQueueEdits)
        other.composer.message.text = "unsaved"
        other.showingSetup = true
        other.settleQueueEdit()
        // Confirming a discard releases only the closing window's hold.
        fixture.model.show(first)
        fixture.model.composer.edit(entry)
        fixture.model.composer.message.text = "another correction"
        fixture.model.settleQueueEdit()
        #expect(controller.queueEdits == 2 && fixture.model.hasUnsavedQueueEdits)
        fixture.model.close()
        #expect(!fixture.model.hasUnsavedQueueEdits && controller.queueEdits == 1)
        try await endTurn(controller)
        #expect(other.hasUnsavedQueueEdits && controller.queueEdits == 1)
        let delegate = SessionApplicationDelegate()
        delegate.sessions = fixture.sessions
        delegate.confirmQuit = { active, edits in
            #expect(active == 0 && edits)
            return false
        }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(controller.queuedPrompts.first?.id == entry.id && controller.queueEdits == 1)
        other.show(first)
        #expect(other.composer.message.text == "unsaved")
        other.show(second)
        try await controller.removeQueuedPrompt(entry.id)
        other.settleQueueEdit()
        #expect(!other.hasUnsavedQueueEdits && controller.queueEdits == 0)
        other.show(first)
        #expect(other.composer.message.text == "unsaved" && other.composer.editLeftQueue == .removed)
        other.close()
        #expect(!SessionWindowModel.hasUnsavedQueueEdits(in: fixture.sessions))
        await fixture.remove()
    }

    @Test func anotherWindowSavingWhileAwayPreservesBothCorrectionsUntilExplicitRecovery() async throws {
        let fixture = try Fixture()
        let (owner, _) = try await twoSessions(fixture)
        let session = try #require(owner.controller)
        let entry = try #require(try await queue(["original"], in: owner).first)
        let model = fixture.model
        let other = SessionWindowModel(sessions: fixture.sessions)
        model.show(owner)
        model.composer.message.text = "earlier draft"
        model.composer.edit(entry)
        model.composer.message.text = "my edit"
        model.showBoard()
        model.settleQueueEdit()
        other.show(owner)
        other.composer.edit(entry)
        other.composer.message.text = "other edit"
        other.settleQueueEdit()
        await other.saveQueueEdit(other.composer, in: session)
        other.settleQueueEdit()
        other.close()
        try await endTurn(session)
        model.show(owner)
        #expect(model.composer.conflicts(with: session.queuedPrompts))
        await model.saveQueueEdit(model.composer, in: session)
        model.settleQueueEdit()
        #expect(model.composer.message.text == "my edit" && model.composer.editingQueueID == entry.id)
        #expect(session.queueEdits == 1 && session.queuedPrompts.first?.text == "other edit")
        model.composer.keepEditAsDraft(.changed)
        model.settleQueueEdit()
        #expect(model.composer.editLeftQueue == .changed && model.composer.message.text == "my edit\n\nearlier draft")
        try await waitUntil { session.queuedPrompts.isEmpty }
        #expect(
            session.transcript.items.compactMap(\.message).last { $0.localPromptID == entry.id }?.text == "other edit"
        )
        await fixture.remove()
    }

    @Test func anIdleQuestionTakesPrecedenceOverTheQueueEditInTheSidebar() async throws {
        let fixture = try Fixture()
        let (owner, _) = try await twoSessions(fixture)
        let session = try #require(owner.controller)
        let entry = try #require(try await queue(["original"], in: owner).first)
        fixture.model.show(owner)
        fixture.model.composer.edit(entry)
        fixture.model.settleQueueEdit()
        try await endTurn(session)
        #expect(fixture.model.reason(of: owner) == "Queue waiting for edit")
        let id = try #require(session.session.agentSessionID)
        let request = ACP.ElicitationRequest(
            message: "Name",
            mode: .form(.init(properties: ["name": .string(.init())])),
            scope: .session(id, toolCallId: nil)
        )
        let asking = Task { await session.requestInput(request) }
        try await waitUntil { !session.pendingInputs.isEmpty }
        #expect(session.status == .idle && owner.activity == .needsInput)
        #expect(fixture.model.reason(of: owner) == "Question")
        let form = try #require(fixture.model.dockedInput(session))
        #expect(form.decline())
        _ = await asking.value
        #expect(fixture.model.reason(of: owner) == "Queue waiting for edit")
        await fixture.remove()
    }

    @Test func twoWindowsEditingTwoMessagesHoldTheQueueUntilBothFinish() async throws {
        let fixture = try Fixture()
        let (first, _) = try await twoSessions(fixture)
        let other = SessionWindowModel(sessions: fixture.sessions, catalog: nil)
        defer { other.close() }
        let controller = try #require(first.controller)
        let entries = try await queue(["one", "two"], in: first)
        for (model, entry) in zip([fixture.model, other], entries) {
            model.show(first)
            model.composer.edit(entry)
            model.settleQueueEdit()
        }
        #expect(controller.queueEdits == 2)
        try await endTurn(controller)
        fixture.model.composer.finishEditing()
        fixture.model.settleQueueEdit()
        for _ in 0..<20 { await Task.yield() }
        #expect(controller.queueEdits == 1 && controller.queuedPrompts.count == 2)
        other.composer.finishEditing()
        other.settleQueueEdit()
        try await waitUntil { controller.queuedPrompts.isEmpty }
        await fixture.remove()
    }

    @Test func aMessageSentFromAnotherWindowTurnsTheEditIntoADraft() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["queued"], in: first).first)
        model.composer.edit(entry)
        model.settleQueueEdit()
        model.composer.message.text = "corrected"

        // Send Queue Now in another window: the hold does not block an explicit send.
        #expect(await first.submit("", attachments: [], intent: .now))
        try await waitUntil { controller.queuedPrompts.isEmpty }
        model.settleQueueEdit()
        #expect(model.composer.message == PromptDraft(text: "corrected"))
        #expect(model.composer.editingQueueID == nil && model.composer.editLeftQueue == .sent)
        #expect(controller.queueEdits == 0 && model.errorMessage == nil)
        model.composer.edit(entry)
        #expect(model.composer.editLeftQueue == nil)
        await fixture.remove()
    }

    /// A Save that comes after the message was sent makes the same draft instead of an error; an empty one is dropped.
    @Test(arguments: ["corrected", ""]) func aSaveAfterTheMessageWasSentKeepsTheEditAsADraft(text: String) async throws
    {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["queued"], in: first).first)
        model.composer.edit(entry)
        model.settleQueueEdit()
        model.composer.message.text = text
        let draft = model.composer
        #expect(await first.submit("", attachments: [], intent: .now))
        try await waitUntil { controller.queuedPrompts.isEmpty }

        await model.saveQueueEdit(draft, in: controller)
        #expect(model.errorMessage == nil)
        if text.isEmpty {
            #expect(model.composerDrafts[controller.session.id] == nil)
        } else {
            #expect(model.composer.message.text == text && model.composer.editLeftQueue == .sent)
        }
        model.settleQueueEdit()
        #expect(controller.queueEdits == 0)
        await fixture.remove()
    }

    @Test func theWindowHoldsTheQueueWhileItsComposerEdits() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, second) = try await twoSessions(fixture)
        model.show(first)
        let controller = try #require(first.controller)
        let entry = try #require(try await queue(["queued"], in: first).first)
        _ = NSApplication.shared
        let window = OffscreenWindow(size: .init(width: 1000, height: 700))
        window.contentView = NSHostingView(rootView: RootView(model: model))
        window.orderFront(nil)
        defer { window.close() }

        model.composer.edit(entry)
        try await waitUntil { controller.queueEdits == 1 }
        model.show(second)
        try await waitUntil { controller.queueEdits == 0 }
        model.show(first)
        try await waitUntil { controller.queueEdits == 1 }
        model.composer.finishEditing()
        try await waitUntil { controller.queueEdits == 0 }

        // A message removed under the edit turns it into a draft through the same observation.
        model.composer.edit(entry)
        try await waitUntil { controller.queueEdits == 1 }
        try await controller.removeQueuedPrompt(entry.id)
        try await waitUntil { model.composer.editLeftQueue == .removed && controller.queueEdits == 0 }
        await fixture.remove()
    }

    /// The queue takes the height of its rows, up to its cap, not a share of the column's height: no blank area between
    /// its last row and the edit line, and no scrolling while the rows fit (#416).
    @Test(arguments: [1, 3, 8]) func theQueueTakesTheHeightOfItsRows(count: Int) async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        let entry = try #require(try await queue((1...count).map { "queued \($0)" }, in: first).first)
        _ = NSApplication.shared
        let view = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 900))
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        model.composer.edit(entry)

        func all(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(all)
        }
        func composer(_ view: NSView) -> NSTextView? {
            if let text = view as? FileTextView { return text }
            return view.subviews.lazy.compactMap(composer).first
        }
        /// SwiftUI's `ScrollView` is an `NSScrollView`; the queue's is the nearest one above the composer's text.
        func frames() -> (queue: CGRect, content: CGFloat, composer: CGRect)? {
            guard let text = composer(view)?.enclosingScrollView else { return nil }
            let below = text.convert(text.bounds, to: nil)
            let queue = all(view).map { ($0, $0.convert($0.bounds, to: nil)) }
                .filter { $0.1.minY > below.maxY && $0.1.minX < below.maxX && $0.1.maxX > below.minX }
                .min { $0.1.minY < $1.1.minY }
            guard let (scroll, frame) = queue, let content = scroll.documentView?.frame.height else { return nil }
            return (frame, content, below)
        }
        try await waitUntil { frames() != nil }
        for _ in 0..<20 { await Task.yield() }
        let (queue, content, text) = try #require(frames())
        if content <= 180 {
            #expect(abs(queue.height - content) < 1)
        } else {
            #expect(queue.height <= 180)
        }
        // Window coordinates grow upwards; between the queue and the text sits only the edit line and its spacing.
        #expect(queue.minY - text.maxY < 50)
        await fixture.remove()
    }

    @Test func theComposerShowsTheDisplayedSessionsDraftAndSendingClearsOnlyThat() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, second) = try await twoSessions(fixture)
        model.show(first)
        _ = NSApplication.shared
        let view = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 700))
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        func composer() -> NSTextView? {
            func find(_ view: NSView) -> NSTextView? {
                if let text = view as? FileTextView { return text }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(view)
        }
        func showing(_ text: String) async throws {
            try await waitUntil { composer()?.string == text }
        }

        try await waitUntil { composer() != nil }
        try #require(composer()).insertText("typed in the first", replacementRange: NSRange(location: 0, length: 0))
        #expect(model.composer.message.text == "typed in the first")
        model.show(second)
        try await showing("")
        try #require(composer()).insertText("typed in the second", replacementRange: NSRange(location: 0, length: 0))
        model.show(first)
        try await showing("typed in the first")

        // Return sends the draft of the session shown; the other session's draft stays.
        let controller = try #require(first.controller)
        let messages = controller.transcript.items.count
        try #require(composer()).doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil { controller.transcript.items.count > messages }
        try await showing("")
        #expect(model.composerDrafts[controller.session.id] == nil)
        model.show(second)
        try await showing("typed in the second")
        await fixture.remove()
    }

    @Test func theFindBarAppearsAndAStepSelectsTheMatchInTheTranscript() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        _ = NSApplication.shared
        let view = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 700))
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        func table() -> NSTableView? {
            func find(_ view: NSView) -> NSTableView? {
                if let table = view as? TranscriptTableView { return table }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(view)
        }
        try await waitUntil { (table()?.numberOfRows ?? 0) > 1 }
        model.openFind()
        model.find.query = "first"
        model.findNext()
        try await waitUntil { table()?.selectedRowIndexes.isEmpty == false }
        await fixture.remove()
    }

    @Test func theWindowFindsInTheDisplayedSessionAndForgetsOnClose() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        #expect(!model.canFind)
        let (first, second) = try await twoSessions(fixture)
        model.show(first)
        #expect(model.canFind)
        model.openFind()
        model.find.query = "first"
        model.updateFindMatches()
        #expect(model.find.matches.isEmpty == false)
        model.findNext()
        let item = try #require(model.find.reveal?.item)
        #expect(model.find.current == model.find.matches.firstIndex(of: item))
        // Another session is searched on its own.
        model.show(second)
        model.updateFindMatches()
        #expect(model.find.status == "No matches")
        model.closeFind()
        #expect(!model.find.isOpen && model.find.query.isEmpty && model.find.reveal == nil)
        model.showingSetup = true
        #expect(!model.canFind)
        await fixture.remove()
    }

    @Test func jumpToLatestNeedsATranscriptAwayFromItsEnd() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        model.endPosition = .scrolledUp
        model.jumpToLatest()
        #expect(!model.canJumpToLatest && model.jumpRequests == 0)
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        // At the end, there is nothing to jump to.
        model.endPosition = .following
        #expect(!model.canJumpToLatest)
        model.jumpToLatest()
        #expect(model.jumpRequests == 0)
        for position in [EndPosition.scrolledUp, .newBelow] {
            model.endPosition = position
            #expect(model.canJumpToLatest)
            model.jumpToLatest()
        }
        #expect(model.jumpRequests == 2)
        model.showingSetup = true
        #expect(!model.canJumpToLatest)
        await fixture.remove()
    }

    @Test func aReplyWhileScrolledUpShowsTheCapsuleAndTheJumpFollowsTheEndAgain() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        // Finish the first turn before mounting the table. The prompt alone is tall enough to scroll,
        // and a late frame of its reply would look like a new response after scrolling up.
        let mock = try fixture.mock()
        let agent = try #require(model.record(for: mock))
        let owner = fixture.sessions.start(directory: fixture.directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let long = (1...60).map { "Paragraph \($0)." }.joined(separator: "\n\n")
        try await controller.send([.text(.init(text: long))])
        model.show(owner)
        _ = NSApplication.shared
        let view = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 700), drivesDisplayLink: true)
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        func table() -> TranscriptTableView? {
            func find(_ view: NSView) -> TranscriptTableView? {
                if let table = view as? TranscriptTableView { return table }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(view)
        }
        func atEnd() -> Bool {
            guard let table = table(), let clip = table.enclosingScrollView?.contentView else { return false }
            return TranscriptTableController.followsBottom(documentHeight: table.frame.height, visibleRect: clip.bounds)
        }
        try await waitUntil { (table()?.frame.height ?? 0) > window.frame.height && atEnd() }
        #expect(model.endPosition == .following && !model.canJumpToLatest)

        // Scrolling up alone leaves the capsule out; the reader may still jump.
        let scroll = try #require(table()?.enclosingScrollView)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitUntil { model.endPosition != .following }
        #expect(model.endPosition == .scrolledUp)
        #expect(model.canJumpToLatest)

        // A reply puts the capsule up, and the jump, as ⌥⌘↓ and the capsule's click ask for it, follows the end.
        let items = controller.transcript.items.count
        try await controller.submit([.text(.init(text: "another"))])
        try await waitUntil { controller.transcript.items.count > items && controller.status == .idle }
        try await waitUntil { model.endPosition == .newBelow }
        #expect(!atEnd())
        model.jumpToLatest()
        try await waitUntil { model.endPosition == .following && atEnd() }
        #expect(!model.canJumpToLatest)
        await fixture.remove()
    }

    @Test func focusComposerNeedsTheComposerCardAndCountsRequests() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        model.focusComposer()
        #expect(!model.canFocusComposer && model.composerFocusRequests == 0)
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        #expect(model.canFocusComposer)
        model.focusComposer()
        model.focusComposer()
        #expect(model.composerFocusRequests == 2)
        model.showingSetup = true
        #expect(!model.canFocusComposer)
        model.focusComposer()
        #expect(model.composerFocusRequests == 2)
        await fixture.remove()
    }

    @Test func focusComposerMovesKeyboardFocusBackToTheText() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let (first, _) = try await twoSessions(fixture)
        model.show(first)
        _ = NSApplication.shared
        let view = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 700))
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        func composer() -> NSTextView? {
            func find(_ view: NSView) -> NSTextView? {
                if let text = view as? FileTextView { return text }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(view)
        }
        try await waitUntil { composer() != nil }
        let text = try #require(composer())
        window.makeFirstResponder(nil)
        #expect(window.firstResponder !== text)
        model.focusComposer()
        try await waitUntil { window.firstResponder === text }
        await fixture.remove()
    }

    @Test func sendStartsTheSessionWithTheDraftAndClearsIt() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let file = fixture.directory.appending(path: "notes.txt")
        try "notes".write(to: file, atomically: true, encoding: .utf8)
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock()
        model.draft = PromptDraft(text: "hello", attachments: [file])
        #expect(model.inDraft)
        model.startDraft()
        let owner = try #require(model.owner)
        // The draft with its centered card gives way to the session, whose composer sits at the bottom edge.
        #expect(!model.inDraft && !model.showingSetup && model.draft.isEmpty && model.draftError == nil)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        try await waitUntil { controller.status == .idle && controller.transcript.items.count > 1 }
        let sent = controller.transcript.items.compactMap(\.message).first { $0.role == .user }
        #expect(sent?.content.count == 2)
        #expect(model.abandonedStart == nil)
        await fixture.remove()
    }

    @Test func removingADraftImageCleansUpOnlyTheTemporaryFile() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let png = try ComposerAttachmentTests.data(.png)
        let original = fixture.directory.appending(path: "photo.png")
        try png.write(to: original)
        model.attach([.file(original), .image(png, extension: "png"), .file(original)])
        #expect(model.draft.attachments.count == 2)
        let image = try #require(model.draft.attachments.last)
        #expect(try Data(contentsOf: image) == png)
        model.draft.attachments.removeAll()
        #expect(!FileManager.default.fileExists(atPath: image.path))
        #expect(try Data(contentsOf: original) == png)
        await fixture.remove()
    }

    @Test func aSymlinkInPlaceOfTheImageFolderDoesNotRedirectAPasteOrDelete() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock()
        model.draft.text = "hello"
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let session = controller.session
        let folder = fixture.sessions.imageFolder(for: session, withoutProject: false)
        let outside = fixture.directory.appending(path: "outside")
        let fm = FileManager.default
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder, withDestinationURL: outside)
        model.attach([.image(try ComposerAttachmentTests.data(.png), extension: "png")], to: controller)
        #expect(model.errorMessage?.contains("Cannot attach") == true && model.composer.message.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
        await fixture.sessions.end(owner)
        fixture.sessions.trash = { _ in Issue.record("Unexpected Trash operation") }
        try await fixture.sessions.delete(session)
        #expect(fm.fileExists(atPath: outside.path))
        await fixture.remove()
    }

    @Test(arguments: [false, true])
    func aCancelledImageDraftRetriesInItsOwnScratchFolder(withoutProject: Bool) async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let project = fixture.directory.appending(path: "project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let original = project.appending(path: "original.png")
        let png = try ComposerAttachmentTests.data(.png)
        try png.write(to: original)
        model.draftDirectory = project
        model.draftWithoutProject = withoutProject
        model.draftAgent = try fixture.mock(["--auth", "--auth-file", fixture.directory.appending(path: "auth").path])
        model.attach([.image(png, extension: "png"), .file(original)])
        let staged = try #require(model.draft.attachments.first)
        #expect(model.canStartDraft && model.draft.text.isEmpty)
        model.startDraft()
        let cancelled = try #require(model.owner)
        await cancelled.startup?.value
        #expect(model.signIn != nil)
        await model.endSession()
        model.prepareRetry()
        #expect(model.draft.attachments == [staged, original])
        #expect(try Data(contentsOf: staged) == png)

        model.draftAgent = try fixture.mock(["--reopen"])
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        try await waitUntil { controller.status == .idle && controller.transcript.items.count > 1 }
        let prompt = try #require(controller.transcript.items.compactMap(\.message).first { $0.role == .user })
        let session = controller.session
        let folder = fixture.sessions.imageFolder(for: session, withoutProject: withoutProject)
        let saved = folder.appending(component: staged.lastPathComponent)
        #expect(prompt.content == [.resourceLink(.file(saved)), .resourceLink(.file(original))])
        #expect(try Data(contentsOf: saved) == png)
        let root = fixture.directory.appending(path: "scratch").resolvingSymlinksInPath()
        #expect(folder.deletingLastPathComponent().resolvingSymlinksInPath().path == root.path)
        #expect((session.workingDirectory == folder.path) == withoutProject)
        #expect(try FileManager.default.contentsOfDirectory(atPath: project.path) == ["original.png"])

        model.composer.editingQueueID = UUID()
        model.attach([.image(png, extension: "png")], to: controller)
        #expect(model.composer.message.isEmpty && SessionManager.fileCount(in: folder) == 1)
        model.composer.editingQueueID = nil
        model.attach([.image(png, extension: "png")], to: controller)
        let second = try #require(model.composer.message.attachments.first)
        #expect(second != saved && second.deletingLastPathComponent().path == folder.path)
        #expect(try Data(contentsOf: second) == png)
        #expect(await owner.submit("", attachments: [second]))
        try await waitUntil { controller.status == .idle && controller.transcript.items.count >= 4 }
        await fixture.sessions.end(owner)
        try await fixture.sessions.library.store().setArchived(.now, of: session.id)
        #expect(try Data(contentsOf: saved) == png)
        let resumed = try #require(fixture.sessions.resume(session))
        await resumed.startup?.value
        #expect(resumed.isLive)
        #expect(try Data(contentsOf: second) == png)
        await fixture.sessions.end(resumed)
        await model.refresh()
        await model.requestDelete(session)
        let pending = try #require(model.pendingDelete)
        #expect(pending.message.contains("image attachment folder") == !withoutProject)
        fixture.sessions.trash = { try FileManager.default.removeItem(at: $0) }
        try await fixture.sessions.delete(session)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try Data(contentsOf: original) == png)
        await fixture.remove()
    }

    @MainActor private final class FailureSink: AttentionSink {
        var notices: [String: AttentionNotice] = [:]
        var badge = 0

        func requestAuthorization() async {}
        func post(_ notice: AttentionNotice) { notices[notice.id] = notice }
        func remove(ids: [String]) { for id in ids { notices[id] = nil } }
        func setDock(badge: Int, live: Int) { self.badge = badge }
    }

    @Test func aFailedStartKeepsItsOwnEditableRowUntilDiscarded() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let draft = PromptDraft(text: "hello", attachments: [fixture.directory])
        model.draftDirectory = fixture.directory
        model.draftAgent = .custom(.init(executable: "/does-not-exist", arguments: []))
        model.draft = draft
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        #expect(model.abandonedStart === owner)
        model.prepareRetry()
        #expect(model.inDraft && !model.showingSetup && model.owner === owner)
        #expect(model.windowTitle == "Retry Session")
        #expect(model.sidebarSelection == model.sidebar.rows.first?.id && model.sidebar.rows.first?.title == "hello")
        #expect(!model.canEnd && !model.canSettle(owner) && model.toolbarSettle == nil)
        #expect(model.draft == draft)
        #expect(model.draftError?.contains("does-not-exist") == true)
        #expect(model.draftAgent == .custom(.init(executable: "/does-not-exist", arguments: [])))
        await model.discardFailedStart(owner)
        #expect(model.showingSetup && model.owner == nil && model.draft.isEmpty)
        #expect(fixture.sessions.owners.isEmpty)
        #expect(model.abandonedStart == nil)
        await fixture.remove()
    }

    @Test(arguments: [false, true])
    func aFailedStartReturnsItsOwnProjectAndAgentWithoutReplacingANewerDraft(inOtherWindow: Bool) async throws {
        let fixture = try Fixture()
        let gate = AsyncStream<Void>.makeStream()
        fixture.sessions.environment = {
            for await _ in gate.stream {}
            return (ProcessInfo.processInfo.environment, nil)
        }
        defer { gate.continuation.finish() }
        let model = inOtherWindow ? SessionWindowModel(sessions: fixture.sessions) : fixture.model
        _ = NSApplication.shared
        let window = OffscreenWindow(size: .init(width: 1040, height: 670))
        let view = NSHostingView(rootView: RootView(model: model))
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<10 { await Task.yield(); view.layoutSubtreeIfNeeded() }

        let atlas = fixture.directory.appending(path: "Atlas")
        let orbit = fixture.directory.appending(path: "Orbit")
        for folder in [atlas, orbit] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let missing = AgentCatalog.Choice.custom(.init(executable: "/does-not-exist", arguments: []))
        let original = PromptDraft(text: "Describe Atlas", attachments: [atlas])
        fixture.model.draftDirectory = atlas
        fixture.model.draftInProjectFolder = true
        fixture.model.draftAgent = missing
        fixture.model.draft = original
        fixture.model.startDraft()
        let owner = try #require(fixture.model.owner)
        let startup = owner.startup

        model.showingSetup = true
        let mock = try fixture.mock()
        let newer = PromptDraft(text: "Describe Orbit", attachments: [orbit])
        model.draftDirectory = orbit
        model.draftAgent = mock
        model.draft = newer
        gate.continuation.finish()
        await startup?.value
        #expect(owner.activity == .failed && model.draft == newer)
        model.sidebarSelection = try #require(model.sidebar.rows.first).id
        try await waitUntil {
            view.layoutSubtreeIfNeeded(); return model.inDraft && model.draftError != nil
        }
        #expect(model.draft == original && model.selectedDirectory == atlas)
        #expect(model.selectedAgent == missing && model.draftInProjectFolder)
        #expect(model.sidebarSelection == model.sidebar.rows.first?.id)
        model.draft.text = "Corrected Atlas"
        model.draftAgent = mock
        model.showingSetup = true
        #expect(model.draft == newer && model.selectedDirectory == orbit)
        #expect(model.selectedAgent == mock && !model.draftInProjectFolder && model.draftError == nil)
        model.show(owner)
        #expect(model.draft.text == "Corrected Atlas" && model.draft.attachments == [atlas])
        #expect(model.selectedAgent == mock && model.selectedDirectory == atlas)
        model.startDraft()
        let retry = try #require(model.owner)
        await retry.startup?.value
        try await waitUntil { retry.controller?.status == .idle && retry.initialPrompt == nil }
        #expect(retry.controller?.transcript.items.compactMap(\.message).first?.text == "Corrected Atlas")
        try await waitUntil { fixture.sessions.owners.count == 1 }
        model.showingSetup = true
        #expect(model.draft == newer && model.selectedDirectory == orbit && model.selectedAgent == mock)
        model.close()
        await fixture.remove()
    }

    @Test(arguments: [false, true])
    func retryCannotRedirectANewDraftUsingDefaults(attachmentOnly: Bool) async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        let atlas = fixture.directory.appending(path: "Atlas")
        let orbit = fixture.directory.appending(path: "Orbit")
        for directory in [atlas, orbit] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let initial = try fixture.mock()
        let replacement = try fixture.mock(["--reopen"])
        let model = SessionWindowModel(sessions: fixture.sessions, catalog: catalog)
        defer { model.close() }
        let agent = try #require(model.record(for: initial))
        let seed = fixture.sessions.start(directory: orbit, agent: agent)
        await seed.startup?.value
        catalog.remember(initial)
        await model.refresh()
        #expect(model.draftDirectory == nil && model.draftAgent == nil)
        #expect(model.selectedDirectory?.lastPathComponent == "Orbit" && model.selectedAgent == initial)

        fixture.model.draftDirectory = atlas
        fixture.model.draftAgent = .custom(.init(executable: "/does-not-exist", arguments: []))
        fixture.model.draft.text = "Describe Atlas"
        fixture.model.startDraft()
        let failed = try #require(fixture.model.owner)
        await failed.startup?.value
        let pending = attachmentOnly ? PromptDraft(attachments: [orbit]) : PromptDraft(text: "Describe Orbit")
        model.draft = pending
        model.show(failed)
        model.draftAgent = replacement
        model.startDraft()
        let retry = try #require(model.owner)
        await retry.startup?.value
        await model.refresh()
        model.showingSetup = true
        #expect(model.recentProjects.first?.name == "Atlas" && catalog.defaultChoice == replacement)
        #expect(model.draft == pending && model.selectedDirectory?.lastPathComponent == "Orbit")
        #expect(model.selectedAgent == initial)
        model.draft = PromptDraft()
        #expect(model.selectedDirectory?.lastPathComponent == "Atlas" && model.selectedAgent == replacement)
        await fixture.remove()
    }

    @Test(arguments: [false, true])
    func retryAfterInitializeTimeoutSendsTheReturnedDraftOnce(git: Bool) async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let choice = try fixture.mock()
        let mock = try #require(model.record(for: choice))
        // The same custom command runs a silent MockAgent once, then the ordinary echo agent on retry.
        let scenario = fixture.directory.appending(path: "silent.json")
        try #"""
        {"steps":[{"step":"expectRequest","method":"initialize","deferAs":"pending"},
                  {"step":"delay","milliseconds":30000}]}
        """#.write(to: scenario, atomically: true, encoding: .utf8)
        let command = #"if [ -f "$1" ]; then exec "$2" --scenario "$1"; fi; exec "$2""#
        let agent = AgentCatalog.Choice.custom(
            .init(executable: "/bin/sh", arguments: ["-c", command, "mock", scenario.path, mock.executable])
        )
        model.draftAgent = agent
        if git {
            let repo = fixture.directory.appending(path: "retry-repo")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try await SessionInspectorTests().shell(
                "git init -q -b main && git -c user.name=T -c user.email=t@example.com -c commit.gpgSign=false "
                    + "-c core.hooksPath=/dev/null commit -qm Initial --allow-empty",
                in: repo
            )
            model.draftDirectory = repo
        } else {
            model.draftWithoutProject = true
        }
        let draft = PromptDraft(text: "hello")
        model.draft = draft
        model.startDraft()
        let failed = try #require(model.owner)
        failed.startupTimeout = .seconds(2)
        await failed.startup?.value
        model.prepareRetry()
        #expect(model.draftError == "The command did not answer ACP initialize within 2 seconds.")
        #expect(model.draft == draft && model.draftAgent == agent && model.draftWithoutProject == !git)
        if git {
            let record = try #require(failed.controller?.session)
            let project = try #require(try await fixture.sessions.library.project(id: record.projectID))
            #expect(fixture.sessions.worktree(of: record, project: project) != nil)
            #expect(!fixture.sessions.canDiscard(record, project: project))
            await #expect(throws: SessionManager.DiscardError.notRemovable) {
                try await fixture.sessions.discard(record)
            }
        }
        #expect(model.canStartDraft && fixture.sessions.owners.first === failed)
        #expect(model.displayed == nil && model.filesSession == nil && !model.canContinue)

        // The menu and notifications route through the window target even before history has a record.
        let sink = FailureSink()
        let attention = SessionAttention(sessions: fixture.sessions, sink: sink)
        defer { withExtendedLifetime(attention) {} }
        try await waitUntil { sink.notices.count == 1 }
        let notice = try #require(sink.notices.values.first)
        #expect(notice.kind == .failure && notice.sessionID == failed.sessionID)
        let badgeBeforeOpening = sink.badge
        let target = WindowTarget.session(notice.sessionID)
        let other = SessionWindowModel(sessions: fixture.sessions)
        await other.activate(target, isBlank: true, windowCount: 1) { _ in Issue.record("Opened a second window") }
        #expect(other.history.isEmpty && other.abandonedStart === failed && other.draft == draft)
        #expect(other.shownSessionID(appearsActive: false) == nil)
        fixture.sessions.setShown(other.shownSessionID(appearsActive: true), in: other)
        try await waitUntil { sink.notices.isEmpty }
        #expect(sink.badge == badgeBeforeOpening)
        other.close()

        try FileManager.default.removeItem(at: scenario)
        let (stream, continuation) = AsyncStream<TurnEnd>.makeStream()
        fixture.sessions.onTurnEnded = { continuation.yield($0) }
        model.startDraft()
        let retry = try #require(model.owner)
        #expect(retry !== failed && model.draftError == nil)
        await retry.startup?.value
        try #require(retry.state == .connected)
        var ends = stream.makeAsyncIterator()
        let end = try #require(await ends.next(isolation: #isolation))
        #expect(end.lastAgentMessage == "Echo: hello" && end.reason == .finished(.endTurn))
        #expect(retry.controller?.transcript.items.compactMap(\.message).map(\.text) == ["hello", "Echo: hello"])
        #expect(try await fixture.sessions.library.history().count == 1)
        await fixture.remove()
    }

    @Test func aFailedStartBringsBackThePicksAndDropsOnesTheAgentNoLongerOffers() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        fixture.sessions.catalog = catalog
        let model = fixture.model
        let modeID = ACP.V1.AgentConnectionAdapter.modeOptionID
        let options = [
            selectOption(modeID, .mode, "ask", ["ask", "code"]),
            selectOption("model", .model, "large", ["small", "large"]),
        ]
        // The executable is missing, so the start fails before any hint is applied and the cache stays as it was.
        let missing = AgentCatalog.Choice.custom(.init(executable: "/does-not-exist", arguments: []))
        catalog.rememberHints(options, for: missing)
        model.draftDirectory = fixture.directory
        model.draftAgent = missing
        model.draft = PromptDraft(text: "hello")
        model.draftConfig = [modeID: "code", "model": "small"]
        model.startDraft()
        #expect(model.draftConfig.isEmpty)
        let owner = try #require(model.owner)
        await owner.startup?.value
        model.prepareRetry()
        #expect(model.draft == PromptDraft(text: "hello"))
        #expect(model.draftConfig == [modeID: "code", "model": "small"])
        #expect(model.draftHints.map(\.id) == [modeID, "model"])

        // The agent says it does not offer the picked mode any more: the pick is dropped and the next Send works.
        let agent = try fixture.mock(["--no-config"])
        catalog.rememberHints(options, for: agent)
        model.draftAgent = agent
        model.draftConfig = [modeID: "code"]
        model.startDraft()
        let stale = try #require(model.owner)
        await stale.startup?.value
        #expect(stale.errorMessage?.contains("any more") == true)
        model.prepareRetry()
        #expect(model.draftConfig.isEmpty && model.draftHints.isEmpty)
        #expect(model.draftError?.contains("any more") == true)
        await fixture.remove()
    }

    @Test func cancellingTheStartAtSignInReturnsTheDraft() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let signInFile = fixture.directory.appending(path: "signed-in").path(percentEncoded: false)
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock(["--auth", "--auth-file", signInFile])
        model.draft = PromptDraft(text: "hello")
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        #expect(model.signIn != nil)
        #expect(model.abandonedStart == nil)
        let observer = SessionWindowModel(sessions: fixture.sessions)
        observer.show(owner)
        await model.endSession()
        observer.prepareRetry()
        #expect(observer.abandonedStart == nil && observer.draft.isEmpty)
        observer.close()
        #expect(model.showingSetup && model.draft == PromptDraft(text: "hello"))
        #expect(model.draftError == nil)
        #expect(fixture.sessions.owners.isEmpty)
        await fixture.remove()
    }

    @Test func cancellingStartupKeepsANewerDraftIntact() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let signInFile = fixture.directory.appending(path: "signed-in").path(percentEncoded: false)
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock(["--auth", "--auth-file", signInFile])
        model.draft.text = "First"
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        try #require(model.signIn != nil)
        model.showingSetup = true
        model.draft.text = "Second"
        model.show(owner)
        let observer = SessionWindowModel(sessions: fixture.sessions)
        observer.show(owner)
        await model.endSession()
        observer.prepareRetry()
        #expect(observer.abandonedStart === owner && observer.draft.text == "First")
        observer.showingSetup = true
        #expect(observer.draft.isEmpty)
        observer.close()
        model.prepareRetry()
        #expect(model.abandonedStart === owner && model.draft.text == "First")
        #expect(model.sidebarSelection == model.sidebar.rows.first?.id)
        await model.discardFailedStart(owner)
        #expect(model.showingSetup && model.draft.text == "Second")
        await fixture.remove()
    }

    @Test func onlyAStartedSessionRemembersItsAgentAndPickingAnotherClearsTheError() async throws {
        let suite = "session-draft-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = AgentCatalog(
            registry: AgentRegistry.Client(cacheDirectory: root) { _ in .init(status: 404, data: Data()) },
            installer: AgentInstaller(root: root.appending(path: "Agents"), download: { _, _ in }),
            defaults: defaults,
            environment: { _ in [:] },
            probe: { _ in throw AgentProbe.Failure.timedOut(seconds: 20) },
            checkNode: { _ in throw NodeRuntime.Failure.missingNode }
        )
        let fixture = try Fixture(catalog: catalog)
        let started = try fixture.mock()
        let model = fixture.model
        model.draftDirectory = fixture.directory
        model.draftAgent = started
        model.draft = PromptDraft(text: "hello")
        model.startDraft()
        await model.owner?.startup?.value
        #expect(catalog.lastChoice == started)
        // A second window's start fails: the agent that started a session stays the default.
        let other = SessionWindowModel(sessions: fixture.sessions, catalog: catalog)
        let missing = AgentCatalog.Choice.custom(.init(executable: "/does-not-exist", arguments: []))
        other.draftDirectory = fixture.directory
        other.draftAgent = missing
        other.draft = PromptDraft(text: "hello")
        other.startDraft()
        await other.owner?.startup?.value
        other.prepareRetry()
        #expect(catalog.lastChoice == started && other.draftError != nil)
        other.draftAgent = started
        #expect(other.draftError == nil)
        other.close()
        await fixture.remove()
    }

    @Test func removingTheLastAgentKeepsPasteAndDropAvailableOnlyOnRetry() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        let model = fixture.model
        catalog.addCustom(name: "Missing", executable: "/does-not-exist", arguments: [])
        model.draftDirectory = fixture.directory
        model.draft.text = "keep"
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        catalog.remove(try #require(catalog.localAgents.first))
        #expect(model.abandonedStart === owner && model.selectedAgent == nil && !model.canStartDraft)
        _ = NSApplication.shared
        let host = NSHostingView(rootView: SessionDraftView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 600))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return !views(FileTextView.self, in: host).isEmpty
        }
        let editor = try #require(views(FileTextView.self, in: host).first)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try ComposerAttachmentTests.data(.png)
        board.setData(png, forType: .png)
        model.attach([.file(fixture.directory)])
        #expect(editor.readSelection(from: board))
        #expect(model.draft.attachments.count == 2 && model.draft.attachments.first == fixture.directory)
        let image = try #require(model.draft.attachments.last)
        #expect(try Data(contentsOf: image) == png)
        model.showingSetup = true
        model.attach([.file(fixture.directory), .image(png, extension: "png")])
        #expect(model.draftNeedsAgent && model.draft.attachments.isEmpty)
        model.show(owner)
        #expect(model.draft.text == "keep" && model.draft.attachments == [fixture.directory, image])
        await fixture.remove()
    }

    @Test func withoutAnyAgentTheDraftAsksToAddOneUntilThereIsAChoice() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        let model = fixture.model
        model.draftDirectory = fixture.directory
        model.draft.text = "hello"
        await catalog.reloadInstallations()
        // Nothing installed or listed: the card offers Add Agent… instead of the editor, and nothing starts.
        #expect(model.draftNeedsAgent && !model.canStartDraft)
        // A custom command is a choice of its own.
        model.draftAgent = try fixture.mock()
        #expect(!model.draftNeedsAgent && model.canStartDraft)
        model.draftAgent = nil
        #expect(model.draftNeedsAgent)
        // An agent added in Settings brings the editor back as the default choice.
        catalog.addCustom(name: "Mock", executable: "/usr/bin/true", arguments: [])
        #expect(!model.draftNeedsAgent && model.selectedAgent != nil)
        await fixture.remove()
    }

    /// Without a catalog (tests, a custom command only) there is no list to be empty.
    @Test func withoutACatalogTheDraftKeepsItsEditor() throws {
        let fixture = try Fixture()
        #expect(!fixture.model.draftNeedsAgent)
    }

    /// A catalog with no registry and no installed agents, on a throwaway defaults suite.
    private func isolatedCatalog() throws -> (catalog: AgentCatalog, cleanUp: () -> Void) {
        let suite = "session-draft-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let catalog = AgentCatalog(
            registry: AgentRegistry.Client(cacheDirectory: root) { _ in .init(status: 404, data: Data()) },
            installer: AgentInstaller(root: root.appending(path: "Agents"), download: { _, _ in }),
            defaults: defaults,
            environment: { _ in [:] },
            probe: { _ in throw AgentProbe.Failure.timedOut(seconds: 20) },
            checkNode: { _ in throw NodeRuntime.Failure.missingNode }
        )
        return (
            catalog,
            {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
        )
    }

    private func selectOption(
        _ id: String,
        _ category: ACP.ConfigOptionCategory,
        _ value: String,
        _ values: [String]
    ) -> ACP.ConfigOption {
        .init(
            id: id,
            name: id,
            category: category,
            value: .select(currentValue: value, options: .flat(values.map { .init(value: $0, name: $0) }))
        )
    }

    @Test func sendAppliesTheCachedModelAndAModeOnlyWhenPickedInTheDraft() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        fixture.sessions.catalog = catalog
        let agent = try fixture.mock()
        let modeID = ACP.V1.AgentConnectionAdapter.modeOptionID
        // An earlier session ended in code mode with the large model.
        catalog.rememberHints(
            [
                selectOption(modeID, .mode, "code", ["ask", "code"]),
                selectOption("model", .model, "large", ["small", "large"]),
            ],
            for: agent
        )
        func send() async throws -> [ACP.ConfigOption] {
            let model = fixture.model
            model.draftDirectory = fixture.directory
            model.draft = PromptDraft(text: "hello")
            model.startDraft()
            let owner = try #require(model.owner)
            await owner.startup?.value
            #expect(owner.errorMessage == nil)
            #expect(model.draftConfig.isEmpty)
            return try #require(owner.controller).transcript.configOptions
        }
        func current(_ id: String, _ options: [ACP.ConfigOption]) -> String? {
            guard case .select(let value, _) = options.first(where: { $0.id == id })?.value else { return nil }
            return value
        }
        let model = fixture.model
        model.draftAgent = agent
        #expect(model.draftHints.map(\.id) == ["model"])
        let first = try await send()
        #expect(current(modeID, first) == "ask" && current("model", first) == "large")

        model.showingSetup = true
        model.draftAgent = agent
        model.draftConfig[modeID] = "code"
        #expect(model.draftHints.map(\.id) == [modeID, "model"])
        // Changing the agent resets what was picked.
        model.draftAgent = agent
        #expect(model.draftConfig.isEmpty)
        model.draftConfig[modeID] = "code"
        let second = try await send()
        #expect(current(modeID, second) == "code" && current("model", second) == "large")
        await fixture.remove()
    }

    @Test func pillsComeFromTheCacheAndNeverPromiseMoreThanSendApplies() throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let model = SessionWindowModel(
            sessions: SessionManager(library: SessionLibrary(databaseURL: URL(filePath: "/dev/null"))),
            catalog: catalog
        )
        let agent = AgentCatalog.Choice.custom(.init(executable: "agent", arguments: []))
        let other = AgentCatalog.Choice.custom(.init(executable: "other", arguments: []))
        model.draftAgent = agent
        // Without a cache there are no pills and nothing to apply.
        #expect(model.draftPills.isEmpty && model.draftHints.isEmpty)

        let effort = selectOption("effort", .thoughtLevel, "high", ["low", "high"])
        catalog.rememberHints(
            [
                selectOption("mode", .mode, "code", ["ask", "code"]),
                selectOption("model", .model, "large", ["small", "large"]), effort,
            ],
            for: agent
        )
        // The mode reads Default mode and is not applied until picked; the model and the effort are.
        #expect(model.draftPills.map(\.id) == ["mode", "model", "effort"])
        #expect(model.draftPills.map { model.draftValue(of: $0) } == [nil, "large", "high"])
        #expect(model.draftHints.map(\.id) == ["model", "effort"])

        // Each pill's value is what the hints carry.
        model.draftConfig = ["mode": "ask", "model": "small", "effort": "low"]
        let values = model.draftHints.map { option -> String? in
            guard case .select(let value, _) = option.value else { return nil }
            return value
        }
        #expect(model.draftHints.map(\.id) == ["mode", "model", "effort"] && values == ["ask", "small", "low"])
        #expect(model.draftPills.map { model.draftValue(of: $0) } == values)

        // A pick the agent does not offer is shown and applied as if never made.
        model.draftConfig = ["mode": "bypass", "model": "huge", "effort": "max"]
        #expect(model.draftPills.map { model.draftValue(of: $0) } == [nil, "large", "high"])
        #expect(model.draftHints.map(\.id) == ["model", "effort"])

        // Another model keeps the cached effort, and an effort picked beside the cached model wins.
        model.draftConfig = ["model": "small"]
        #expect(model.draftPills.map { model.draftValue(of: $0) } == [nil, "small", "high"])
        model.draftConfig = ["effort": "low"]
        #expect(model.draftPills.map { model.draftValue(of: $0) } == [nil, "large", "low"])

        // Changing the agent resets the picks, and another agent has its own pills.
        model.draftConfig = ["mode": "ask"]
        model.draftAgent = other
        #expect(model.draftConfig.isEmpty && model.draftPills.isEmpty && model.draftHints.isEmpty)
        model.draftAgent = agent
        #expect(model.draftPills.map { model.draftValue(of: $0) } == [nil, "large", "high"])
    }

    @Test func sendAppliesTheCachedEffortUnlessAnotherIsPickedAlsoWithAnotherModel() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        fixture.sessions.catalog = catalog
        let agent = try fixture.mock(["--effort"])
        // An earlier session ended with the large model and high effort.
        catalog.rememberHints(
            [
                selectOption("model", .model, "large", ["small", "large"]),
                selectOption("effort", .thoughtLevel, "high", ["low", "medium", "high"]),
            ],
            for: agent
        )
        func send() async throws -> [ACP.ConfigOption] {
            let model = fixture.model
            model.draftDirectory = fixture.directory
            model.draft = PromptDraft(text: "hello")
            model.startDraft()
            let owner = try #require(model.owner)
            await owner.startup?.value
            #expect(owner.errorMessage == nil)
            return try #require(owner.controller).transcript.configOptions
        }
        func current(_ id: String, _ options: [ACP.ConfigOption]) -> String? {
            guard case .select(let value, _) = options.first(where: { $0.id == id })?.value else { return nil }
            return value
        }
        let model = fixture.model
        model.draftAgent = agent
        // Another model than the cached one; the cached effort is still applied after it.
        model.draftConfig["model"] = "small"
        #expect(model.draftHints.map(\.id) == ["model", "effort"])
        let first = try await send()
        #expect(current("model", first) == "small" && current("effort", first) == "high")

        // The first session confirmed small and high, so they are the cache now; a picked effort wins over it.
        model.showingSetup = true
        model.draftAgent = agent
        model.draftConfig["effort"] = "low"
        let second = try await send()
        #expect(current("model", second) == "small" && current("effort", second) == "low")
        await fixture.remove()
    }

    @Test func theDraftShowsThePillsFromTheCacheAndAModeReadsDefaultUntilPicked() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        let agent = try fixture.mock()
        let model = fixture.model
        model.draftDirectory = fixture.directory
        model.draftAgent = agent
        _ = NSApplication.shared
        let host = NSHostingView(rootView: RootView(model: model).frame(width: 900, height: 600))
        let window = OffscreenWindow(size: .init(width: 900, height: 600))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func titles() async throws -> [String] {
            try await Task.sleep(for: .milliseconds(100))
            for _ in 0..<30 { await Task.yield(); host.layoutSubtreeIfNeeded() }
            return popups(in: host).map { $0.accessibilityLabel() ?? "" }
        }
        #expect(model.showingSetup)
        // Without a cache only the agent's menu is there; the project's is a button in the heading (#278).
        #expect(try await titles().count == 1)

        catalog.rememberHints(
            [
                selectOption("mode", .mode, "code", ["ask", "code"]),
                selectOption("model", .model, "large", ["small", "large"]),
                selectOption("effort", .thoughtLevel, "high", ["low", "high"]),
            ],
            for: agent
        )
        // The mode is a popover button (#271), the model and the effort stay menus; the mode pill's value is the draft's.
        #expect(try await titles().suffix(2) == ["large", "high"])
        let mode = try #require(model.draftPills.first { $0.category == .mode })
        #expect(model.draftValue(of: mode) == nil)
        model.draftConfig["mode"] = "ask"
        #expect(model.draftValue(of: mode) == "ask")
        model.draftAgent = agent
        #expect(model.draftValue(of: mode) == nil)
        await fixture.remove()
    }

    /// The draft's hints are the session's control row: narrow, the last of them move into `…`.
    @Test func theDraftsHintsOverflowLikeASessionsPills() async throws {
        let (catalog, cleanUp) = try isolatedCatalog()
        defer { cleanUp() }
        let fixture = try Fixture(catalog: catalog)
        let agent = try fixture.mock()
        let model = fixture.model
        // A short project name keeps the heading narrow.
        let project = fixture.directory.appending(path: "p")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        model.draftDirectory = project
        model.draftAgent = agent
        catalog.rememberHints(
            [
                selectOption("mode", .mode, "code", ["ask", "code"]),
                selectOption("model", .model, "large", ["small", "large"]),
                selectOption("effort", .thoughtLevel, "high", ["low", "high"]),
            ],
            for: agent
        )
        _ = NSApplication.shared
        func labels(width: CGFloat) async throws -> [String] {
            let host = NSHostingView(rootView: SessionDraftView(model: model).frame(width: width, height: 400))
            let window = OffscreenWindow(size: .init(width: 800, height: 400))
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            for _ in 0..<30 { await Task.yield(); host.layoutSubtreeIfNeeded() }
            return popups(in: host).map { $0.accessibilityLabel() ?? "" }
        }
        // The agent's menu comes first; the mode is a popover button.
        let wide = try await labels(width: 700)
        #expect(wide.suffix(2) == ["large", "high"])
        let narrow = try await labels(width: 260)
        #expect(narrow.last == "…" && narrow.count <= wide.count, "\(narrow)")
        await fixture.remove()
    }

    @Test func aPillIsWordedAsAHintAndNamesItsOption() throws {
        let option = selectOption("mode", .mode, "code", ["ask", "code"])
        guard case .select(_, let choices) = option.value else {
            Issue.record("not a select")
            return
        }
        let pill = ConfigSelectMenu(
            option: option,
            choices: choices,
            selected: nil,
            placeholder: "Default mode",
            note: SessionDraftView.hintNote
        ) { _ in }
        #expect(
            pill.accessibilityText == "mode: Default mode. Last used with this agent; confirmed when the session starts"
        )
        let live = ConfigSelectMenu(option: option, choices: choices, selected: "code") { _ in }
        #expect(live.accessibilityText == "mode: code")
    }

    private func popups(in view: NSView) -> [NSPopUpButton] {
        ((view as? NSPopUpButton).map { [$0] } ?? []) + view.subviews.flatMap(popups)
    }

    @Test func theWindowShowsTheFailedDraftInPlace() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        _ = NSApplication.shared
        let host = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 600))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<10 { await Task.yield(); host.layoutSubtreeIfNeeded() }
        // The draft's editor is shown without a session.
        #expect(!views(NSTextView.self, in: host).filter(\.isEditable).isEmpty)
        model.draftDirectory = fixture.directory
        model.draftAgent = .custom(.init(executable: "/does-not-exist", arguments: []))
        model.draft = PromptDraft(text: "hello")
        model.startDraft()
        #expect(!model.showingSetup)
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return model.inDraft && model.draftError != nil
        }
        #expect(!model.showingSetup && model.draft == PromptDraft(text: "hello"))
        #expect(model.sidebarSelection == model.sidebar.rows.first?.id)
        await fixture.remove()
    }

    @Test func theFirstMessageShowsAsTheOnlyRowWhileTheSessionStartsAndAfterItsTranscriptTakesOver() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let gate = AsyncStream<Void>.makeStream()
        // Startup waits for the login shell, so the window shows the starting session for as long as the test wants.
        fixture.sessions.environment = {
            for await _ in gate.stream {}
            return (ProcessInfo.processInfo.environment, nil)
        }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: RootView(model: model))
        let window = OffscreenWindow(size: .init(width: 1000, height: 600))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock()
        model.draft = PromptDraft(text: "hello there")
        #expect(model.heldPrompt == nil)
        model.startDraft()
        let owner = try #require(model.owner)
        #expect(model.heldPrompt == PromptDraft(text: "hello there") && model.displayed == nil)
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return owner.startLine != nil && shows("hello there", in: host)
        }
        // The transcript layout with its one row, and the `Starting…` card where the composer would be.
        #expect(views(NSTextView.self, in: host).filter(\.isEditable).isEmpty)
        #expect(owner.startLine == "Starting \(try #require(owner.agentName)) in the project folder…")

        gate.continuation.finish()
        await owner.startup?.value
        let controller = try #require(owner.controller)
        try await waitUntil { controller.status == .idle && controller.transcript.items.count > 1 }
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return model.heldPrompt == nil && !views(NSTextView.self, in: host).filter(\.isEditable).isEmpty
        }
        #expect(shows("hello there", in: host))
        await fixture.remove()
    }

    @Test func signInKeepsTheFirstMessageAndTheNewSessionsStartLineStaysUntilItIsSubmitted() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let signInFile = fixture.directory.appending(path: "signed-in").path(percentEncoded: false)
        model.draftDirectory = fixture.directory
        model.draftAgent = try fixture.mock(["--auth", "--auth-file", signInFile])
        model.draft = PromptDraft(text: "hello")
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        #expect(model.signIn != nil)
        #expect(model.heldPrompt == PromptDraft(text: "hello"))
        await owner.signIn(with: "mock-login")
        #expect(model.signIn == nil && model.heldPrompt == nil)
        await fixture.remove()
    }

    @Test func aFailedOrCancelledStartHoldsNothingOnceTheDraftIsBack() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        model.draftDirectory = fixture.directory
        model.draftAgent = .custom(.init(executable: "/does-not-exist", arguments: []))
        model.draft = PromptDraft(text: "hello")
        model.startDraft()
        let owner = try #require(model.owner)
        await owner.startup?.value
        model.prepareRetry()
        #expect(model.inDraft && model.heldPrompt == nil)
        await fixture.remove()
    }

    /// Whether a transcript row, a text view or a label, has exactly this text.
    private func shows(_ text: String, in view: NSView) -> Bool {
        views(NSTextView.self, in: view).contains { $0.string == text }
            || views(NSTextField.self, in: view).contains { $0.stringValue == text }
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
}

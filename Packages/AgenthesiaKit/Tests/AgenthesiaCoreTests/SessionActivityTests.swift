import Foundation
import Persistence
import Testing

@testable import AgenthesiaCore

@MainActor @Suite(.timeLimit(.minutes(1))) struct SessionActivityTests {
    private typealias Activity = LiveSession.Activity

    private func derive(
        starting: Bool = false,
        failed: Bool = false,
        status: SessionController.Status? = .idle,
        needsInput: Bool = false,
        unseen: Bool = false
    ) -> Activity {
        Activity.derive(starting: starting, failed: failed, status: status, needsInput: needsInput, unseen: unseen)
    }

    @Test func attentionSeparatesDecisionsAndFailuresFromUnseenResults() {
        let levels = [Activity.needsInput, .failed, .done, .working, .idle].map(\.attention)
        #expect(levels == [.blocking, .failed, .finished, .none, .none])
        #expect(levels.map(\.needsYou) == [true, true, false, false, false])
    }

    @Test func statusPriorityIsNeedsInputFailedWorkingDoneIdle() {
        #expect(derive(failed: true, status: .running, needsInput: true, unseen: true) == .needsInput)
        #expect(derive(failed: true, status: .closed, unseen: true) == .failed)
        #expect(derive(status: .failed, unseen: true) == .failed)
        #expect(derive(starting: true, status: nil, unseen: true) == .working)
        for status in [SessionController.Status.starting, .running, .stopping] {
            #expect(derive(status: status, unseen: true) == .working)
        }
        #expect(derive(unseen: true) == .done)
        #expect(derive() == .idle)
        #expect(derive(status: .closed) == .idle)
    }

    private func fixture() throws -> (URL, SessionManager, AgentInstallRecord) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "session-activity-\(UUID())")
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

    @Test func theUnseenResultIsTheEndOfTheLatestTurnUntilThatEndWasShown() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        #expect(owner.unseenResult == nil)
        await owner.send("hello")
        let controller = try #require(owner.controller)
        let first = try #require(controller.lastResultItem)
        #expect(owner.unseenResult == first)
        await owner.send("again")
        let second = try #require(controller.lastResultItem)
        controller.publishTranscript()
        #expect(second > first && controller.transcript.items.last?.id == second)
        #expect(owner.unseenResult == second)
        // An earlier turn's end is not the latest result; reaching the latest sees every turn.
        owner.markSeen(reaching: first)
        #expect(owner.activity == .done)
        owner.markSeen(reaching: second)
        #expect(owner.activity == .idle && owner.unseenResult == nil)
        await manager.closeAll()
    }

    @Test func anOpenSourceSessionIsNamedByItsTitleAndAgent() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("hello")
        let id = try #require(owner.sessionID)
        let title = try #require(owner.controller?.session.title)
        let origin = QueuedPrompt.Origin.session(id: id, turnID: UUID())
        #expect(manager.originLabel(origin) == "From \(title) · Mock")
        #expect(owner.originLabel(origin) == "From \(title) · Mock")
        await manager.closeAll()
    }

    @Test func aFinishedTurnIsDoneUntilSeenAndStopDoesNotCount() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        #expect(owner.activity == .working)
        await owner.startup?.value
        #expect(owner.activity == .idle && !owner.hasUnseenResult)
        await owner.send("hello")
        #expect(owner.activity == .done)
        owner.markSeen()
        #expect(owner.activity == .idle)
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        while controller.status == .idle { await Task.yield() }
        #expect(owner.activity == .working)
        await owner.stop()
        await turn.value
        #expect(owner.activity == .idle)
        await owner.send("again")
        #expect(owner.activity == .done)
        await manager.closeAll()
    }

    @Test func aTurnThatEndsWhileAWindowShowsItsEndIsSeenAtOnce() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        final class Window {}
        let (first, second) = (Window(), Window())
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        // Shown at its end, the session never passes through done, so its row never sorts among those that need you.
        owner.setWatched(true, by: first)
        await owner.send("hello")
        #expect(owner.activity == .idle && owner.unseenResult == nil)
        owner.setWatched(false, by: first)
        #expect(owner.activity == .idle)

        // Unwatched, the turn is done; showing its end sees it, also after the window looks away.
        await owner.send("hello")
        #expect(owner.activity == .done)
        owner.setWatched(true, by: first)
        #expect(owner.activity == .idle)
        owner.setWatched(false, by: first)
        #expect(owner.activity == .idle)

        // One of two windows looking away leaves the other watching.
        owner.setWatched(true, by: first)
        owner.setWatched(true, by: second)
        owner.setWatched(false, by: first)
        await owner.send("hello")
        #expect(owner.activity == .idle)
        owner.setWatched(false, by: second)
        owner.setWatched(false, by: second)
        await owner.send("hello")
        #expect(owner.activity == .done)
        await manager.closeAll()
    }

    @Test func failedConnectionsAndStartupsShowAsFailed() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("exit")
        while owner.controller?.status != .closed, !Task.isCancelled { await Task.yield() }
        #expect(owner.activity == .failed)
        await manager.closeAll()
        let missing = manager.start(directory: directory, agent: AgentInstallRecord(name: "x", executable: "/nope"))
        await missing.startup?.value
        #expect(missing.activity == .failed)
        await manager.closeAll()
    }

    @Test func sidebarSectionsFollowActivityAndKeepStartOrder() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let starting = manager.start(directory: directory, agent: agent)
        // A starting owner has no project and no session identity yet, and counts as working.
        let early = SessionSidebar(projects: [], history: [], owners: [starting])
        #expect(early.sections.map(\.kind) == [.working])
        #expect(early.rows.first?.project == nil && early.rows.first?.id == AnyHashable(starting.id))
        await starting.startup?.value
        let finished = manager.start(directory: directory, agent: agent)
        let failed = manager.start(directory: directory, agent: agent)
        let idle = manager.start(directory: directory, agent: agent)
        for owner in [finished, failed, idle] { await owner.startup?.value }
        await finished.send("hello")
        await failed.send("exit")
        while failed.controller?.status != .closed, !Task.isCancelled { await Task.yield() }
        #expect(
            [starting.activity, finished.activity, failed.activity, idle.activity] == [.idle, .done, .failed, .idle]
        )

        let project = try #require(try await manager.library.projects().first)
        let other = ProjectRecord(name: "Other", rootPath: "/other")
        func saved(_ project: ProjectRecord, age: TimeInterval) -> SessionRecord {
            SessionRecord(
                projectID: project.id,
                agentInstallID: UUID(),
                workingDirectory: project.rootPath,
                settledAt: .now,
                createdAt: Date(timeIntervalSinceNow: -age)
            )
        }
        let (oldest, middle, newest) = (saved(project, age: 300), saved(other, age: 200), saved(project, age: 100))
        let unknown = saved(ProjectRecord(name: "Gone", rootPath: "/gone"), age: 400)
        let live = try [starting, finished, failed, idle].map { try #require($0.sessionID) }
        let liveRecords = try [starting, finished, failed, idle].map { try #require($0.controller?.session) }
        let sidebar = SessionSidebar(
            projects: [project, other],
            history: [oldest, middle, newest, unknown] + liveRecords,
            owners: [starting, finished, failed, idle]
        )

        // None is in a turn, so all are in the list: failed and done first, then the idle ones, each in start order.
        #expect(sidebar.sections.map(\.kind) == [.active, .settled])
        #expect(sidebar.sections[0].rows.map(\.id) == [2, 1, 0, 3].map { AnyHashable(live[$0]) })
        #expect(sidebar.needsYou.map(\.id) == [AnyHashable(live[2])])
        #expect(sidebar.finished.map(\.id) == [AnyHashable(live[1])])
        // Saved sessions that are live are not repeated; the rest are newest first.
        #expect(sidebar.sections[1].rows.map(\.id) == [newest, middle, oldest, unknown].map { AnyHashable($0.id) })
        #expect(sidebar.rows.count == 8)
        #expect(sidebar.sections[0].rows.allSatisfy { $0.project == project })
        #expect(sidebar.sections[1].rows.map(\.project?.name) == [project.name, "Other", project.name, nil])
        guard case .live(let owner) = sidebar.sections[0].rows[0].source,
            case .saved(let record) = sidebar.rows[4].source
        else {
            Issue.record("Expected live rows first and saved rows last")
            return
        }
        #expect(owner === failed && record.id == newest.id)
        await manager.closeAll()
    }

    @Test func emptySectionsAreOmitted() async throws {
        let none = SessionSidebar(projects: [], history: [], owners: [])
        #expect(none.sections.isEmpty && none.rows.isEmpty)
        let record = SessionRecord(projectID: UUID(), agentInstallID: UUID(), workingDirectory: "/x", settledAt: .now)
        #expect(SessionSidebar(projects: [], history: [record], owners: []).sections.map(\.kind) == [.settled])
    }

    @Test func queryFiltersRowsByTitleAndProject() {
        let cafe = ProjectRecord(name: "Café", rootPath: "/cafe")
        let other = ProjectRecord(name: "Other", rootPath: "/other")
        func saved(_ project: ProjectRecord, title: String?) -> SessionRecord {
            SessionRecord(
                projectID: project.id,
                agentInstallID: UUID(),
                title: title,
                workingDirectory: project.rootPath,
                settledAt: .now
            )
        }
        let (fix, plain, untitled) = (
            saved(other, title: "Fix the Login"), saved(cafe, title: "Docs"), saved(other, title: nil)
        )
        func titles(_ query: String) -> [String] {
            SessionSidebar(projects: [cafe, other], history: [fix, plain, untitled], owners: [], query: query)
                .rows.map(\.title).sorted()
        }
        #expect(titles("") == ["Docs", "Fix the Login", "New Session"])
        #expect(titles("  ") == titles(""))
        // Case and diacritics do not matter, and the project name counts.
        #expect(titles("LOGIN") == ["Fix the Login"])
        #expect(titles("cafe") == ["Docs"])
        #expect(titles("other") == ["Fix the Login", "New Session"])
        #expect(titles(" login ") == ["Fix the Login"])
        // An untitled session is found by the title it shows.
        #expect(titles("new sess") == ["New Session"])
        #expect(titles("nothing").isEmpty)
    }

    @Test func queryHidesEmptySectionsAndKeepsOrder() async throws {
        let project = ProjectRecord(name: "Project", rootPath: "/p")
        func saved(_ title: String, age: TimeInterval) -> SessionRecord {
            SessionRecord(
                projectID: project.id,
                agentInstallID: UUID(),
                title: title,
                workingDirectory: project.rootPath,
                settledAt: .now,
                createdAt: Date(timeIntervalSinceNow: -age)
            )
        }
        let (older, newer) = (saved("Alpha one", age: 200), saved("Alpha two", age: 100))
        let history = [older, saved("Beta", age: 150), newer]
        let found = SessionSidebar(projects: [project], history: history, owners: [], query: "alpha")
        #expect(found.sections.map(\.kind) == [.settled])
        #expect(found.rows.map(\.id) == [AnyHashable(newer.id), AnyHashable(older.id)])
        #expect(SessionSidebar(projects: [project], history: history, owners: [], query: "zzz").sections.isEmpty)

        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let starting = manager.start(directory: directory, agent: agent)
        // A starting session has no title or project yet; it shows as "New Session".
        let live = SessionSidebar(projects: [project], history: [], owners: [starting], query: "new")
        #expect(live.sections.map(\.kind) == [.working])
        #expect(SessionSidebar(projects: [], history: [], owners: [starting], query: "beta").rows.isEmpty)
        await manager.closeAll()
    }

    private func numbered(_ sidebar: SessionSidebar) -> [AnyHashable] { sidebar.numberedRows.map(\.id) }

    @Test func numberedRowsAreTheListThenWorkingAndLeaveOutSettled() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = AgentInstallRecord(name: "Missing", executable: "/nope")
        let running = manager.start(directory: directory, agent: agent)
        let idle = manager.start(directory: directory, agent: agent)
        let failed = manager.start(directory: directory, agent: missing)
        for owner in [running, idle, failed] { await owner.startup?.value }
        let controller = try #require(running.controller)
        let turn = Task { await running.send("slow") }
        while controller.status == .idle { await Task.yield() }
        let saved = SessionRecord(projectID: UUID(), agentInstallID: UUID(), workingDirectory: "/x", settledAt: .now)
        let owners = [running, idle, failed]

        // The list comes first although its sessions started later, the failed one at its top; the saved session is
        // shown but has no number.
        let sidebar = SessionSidebar(projects: [], history: [saved], owners: owners)
        #expect(sidebar.sections.map(\.kind) == [.active, .working, .settled])
        let ids = try [
            AnyHashable(failed.id), AnyHashable(#require(idle.sessionID)), AnyHashable(#require(running.sessionID)),
        ]
        #expect(numbered(sidebar) == ids)
        // Fewer than nine rows leave the other numbers without one.
        #expect(sidebar.numberedRows.count == 3 && sidebar.rows.count == 4)
        #expect(numbered(SessionSidebar(projects: [], history: [saved], owners: [])).isEmpty)
        #expect(numbered(SessionSidebar(projects: [], history: [], owners: [])).isEmpty)
        await running.stop()
        await turn.value
        await manager.closeAll()
    }

    @Test func numberedRowsStopAtNineInSidebarOrder() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = AgentInstallRecord(name: "Missing", executable: "/nope")
        let failed = (0..<5).map { _ in manager.start(directory: directory, agent: missing) }
        for owner in failed { await owner.startup?.value }
        // Starting sessions are working and have no identity yet; the sidebar is built before they progress.
        let starting = (0..<6).map { _ in manager.start(directory: directory, agent: agent) }
        let sidebar = SessionSidebar(projects: [], history: [], owners: starting + failed)
        #expect(sidebar.rows.count == 11)
        #expect(numbered(sidebar) == (failed + starting.prefix(4)).map { AnyHashable($0.id) })
        await manager.closeAll()
    }

    @Test func numberedRowsFollowTheSearchFilter() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var owners: [LiveSession] = []
        for name in ["billing", "search"] {
            let folder = directory.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            owners.append(manager.start(directory: folder, agent: agent))
        }
        let failed = manager.start(directory: directory, agent: AgentInstallRecord(name: "x", executable: "/nope"))
        owners.append(failed)
        for owner in owners { await owner.startup?.value }
        let projects = try await manager.library.projects()
        func ids(_ query: String) -> [AnyHashable] {
            numbered(SessionSidebar(projects: projects, history: [], owners: owners, query: query))
        }
        let (billing, search) = try (
            AnyHashable(#require(owners[0].sessionID)), AnyHashable(#require(owners[1].sessionID))
        )
        #expect(ids("") == [AnyHashable(failed.id), billing, search])
        // The numbers are those of the visible rows, so a filter renumbers them.
        #expect(ids("search") == [search])
        #expect(ids("BILLING") == [billing])
        #expect(ids("nothing").isEmpty)
        await manager.closeAll()
    }

    @Test func liveReasonsFollowTheSessionThroughATurn() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        #expect(owner.reason == "Starting")
        await owner.startup?.value
        #expect(owner.reason == nil)
        await owner.send("hello")
        #expect(owner.reason == "Finished")
        owner.markSeen()
        #expect(owner.reason == nil)

        // A rejected prompt stays idle, out of Needs You, and says so until the next turn.
        await owner.send("fail")
        #expect(owner.activity == .idle && owner.reason == "Prompt failed")
        await owner.send("hello")
        #expect(owner.reason == "Finished")
        owner.markSeen()

        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        while controller.status == .idle { await Task.yield() }
        #expect(owner.reason == nil)
        await owner.stop()
        await turn.value
        // Stop pauses the queue, but an empty queue has nothing to wait for.
        #expect(owner.reason == nil)

        await owner.send("exit")
        while controller.status != .closed, !Task.isCancelled { await Task.yield() }
        #expect(owner.reason == "Failed")
        await manager.closeAll()
    }

    @Test func aPendingPermissionNamesItsTool() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("write note.txt hi") }
        while controller.pendingPermissions.isEmpty { await Task.yield() }
        #expect(owner.activity == .needsInput && owner.reason == "Allow? Write note.txt")
        await owner.stop()
        await turn.value
        await manager.closeAll()
    }

    @Test func theControllerRemembersTheMinuteOfItsLastEvent() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("hello")
        let controller = try #require(owner.controller)
        let activity = try #require(controller.lastActivity)
        #expect(abs(activity.timeIntervalSinceNow) < 120)
        #expect(activity.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0)

        // Later events of the same minute leave it alone; a later minute moves it.
        controller.noteActivity(at: activity.addingTimeInterval(59))
        #expect(controller.lastActivity == activity)
        controller.noteActivity(at: activity.addingTimeInterval(61))
        #expect(controller.lastActivity == activity.addingTimeInterval(60))
        await manager.closeAll()
    }

    @Test func savedSessionsTakeTheirLastActivityFromTheLog() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("hello")
        let record = try #require(owner.controller?.session)
        let live = try #require(owner.controller?.lastActivity)
        await manager.closeAll()

        let events = try await manager.library.lastEvents()
        #expect(events.outcomes.isEmpty)
        let last = try #require(events.activity[record.id])
        #expect(abs(last.timeIntervalSinceNow) < 120)
        let restored = try await SessionController.history(id: record.id, store: manager.library.store())
        #expect(restored.lastActivity != nil && abs(restored.lastActivity!.timeIntervalSince(live)) < 120)
    }

    @Test func settledSortsByLastActivityAndRowsReportIt() async throws {
        let project = ProjectRecord(name: "Project", rootPath: "/p")
        func saved(age: TimeInterval) -> SessionRecord {
            SessionRecord(
                projectID: project.id,
                agentInstallID: UUID(),
                workingDirectory: project.rootPath,
                settledAt: .now,
                createdAt: Date(timeIntervalSinceNow: -age)
            )
        }
        // `started` began first but was active last; `silent` has no events and sorts by its start.
        let (started, middle, silent) = (saved(age: 900), saved(age: 600), saved(age: 300))
        let activity = [started.id: Date(timeIntervalSinceNow: -10), middle.id: Date(timeIntervalSinceNow: -400)]
        let sidebar = SessionSidebar(
            projects: [project],
            history: [middle, silent, started],
            owners: [],
            activity: activity
        )
        #expect(sidebar.rows.map(\.id) == [started, silent, middle].map { AnyHashable($0.id) })
        #expect(sidebar.rows.map(\.lastActivity) == [activity[started.id], silent.createdAt, activity[middle.id]])
        // Without the log the order is the start order, as before.
        let plain = SessionSidebar(projects: [project], history: [started, middle, silent], owners: [])
        #expect(plain.rows.map(\.id) == [silent, middle, started].map { AnyHashable($0.id) })
    }

    @Test func liveRowsShowTheControllersActivityOrFallBackToTheLog() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        // A starting session has no record yet.
        #expect(SessionSidebar(projects: [], history: [], owners: [owner]).rows.first?.lastActivity == nil)
        await owner.startup?.value
        await owner.send("hello")
        let controller = try #require(owner.controller)
        let sidebar = SessionSidebar(projects: [], history: [], owners: [owner])
        #expect(sidebar.rows.first?.lastActivity == controller.lastActivity)
        await manager.closeAll()
    }

    @Test func shelfTimeCountsARunningTurnOnly() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func time(turn: TimeInterval?) -> String? {
            SessionSidebar.shelfTime(turnStartedAt: turn.map { now.addingTimeInterval(-$0) }, now: now)
        }
        // A running turn counts from its start, in seconds below a minute.
        #expect(time(turn: 12) == "Working 12s")
        #expect(time(turn: 72) == "Working 1m 12s")
        #expect(time(turn: 3720) == "Working 1h 2m")
        // Without a turn (starting, or between queued turns) the shelf shows no time.
        #expect(time(turn: nil) == nil)
    }

    @Test func theShelfHoldsTurnsAndTheListTheRestWithTheSessionsThatNeedYouFirst() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owners = (0..<6).map { _ in manager.start(directory: directory, agent: agent) }
        for owner in owners { await owner.startup?.value }
        let (running, asking, finished, failed) = (owners[1], owners[2], owners[3], owners[4])
        let (runningController, askingController) = try (#require(running.controller), #require(asking.controller))
        let turn = Task { await running.send("slow") }
        let permission = Task { await asking.send("write note.txt hi") }
        await finished.send("hello")
        await failed.send("exit")
        while runningController.status == .idle || askingController.pendingPermissions.isEmpty
            || failed.controller?.status != .closed, !Task.isCancelled
        {
            await Task.yield()
        }
        #expect(
            owners.map(\.activity) == [.idle, .working, .needsInput, .done, .failed, .idle]
        )

        let sidebar = SessionSidebar(projects: [], history: [], owners: owners)
        let ids = try owners.map { AnyHashable(try #require($0.sessionID)) }
        #expect(sidebar.sections.map(\.kind) == [.active, .working])
        #expect(sidebar.section(.active)?.rows.map(\.id) == [ids[2], ids[4], ids[3], ids[0], ids[5]])
        #expect(sidebar.section(.working)?.rows.map(\.id) == [ids[1]])
        #expect(sidebar.needsYou.map(\.id) == [ids[2], ids[4]])
        #expect(sidebar.finished.map(\.id) == [ids[3]])
        #expect(sidebar.rows.map(\.id) == [ids[2], ids[4], ids[3], ids[0], ids[5], ids[1]])

        // A shelf row counts its turn from the start.
        let started = try #require(runningController.turnStartedAt)
        #expect(
            SessionSidebar.shelfTime(
                turnStartedAt: started,
                now: started.addingTimeInterval(72)
            ) == "Working 1m 12s"
        )

        // Stopped, the turn has no start any more and the row moves to the list.
        await running.stop()
        await turn.value
        #expect(running.activity == .idle && runningController.turnStartedAt == nil)
        #expect(SessionSidebar(projects: [], history: [], owners: owners).section(.working) == nil)
        await asking.stop()
        await permission.value
        await manager.closeAll()
    }

    @Test func onlyATurnOrAQueueAboutToStartOneKeepsARowOnTheShelf() {
        for activity: Activity in [.needsInput, .failed, .working, .done, .idle] {
            #expect(SessionSidebar.isWorking(activity, queueDue: false) == (activity == .working))
        }
        // Between queued turns a session is idle, or done until seen; it stays on the shelf rather than bounce.
        #expect(SessionSidebar.isWorking(.idle, queueDue: true) && SessionSidebar.isWorking(.done, queueDue: true))
        #expect(
            !SessionSidebar.isWorking(.needsInput, queueDue: true) && !SessionSidebar.isWorking(.failed, queueDue: true)
        )
    }
}

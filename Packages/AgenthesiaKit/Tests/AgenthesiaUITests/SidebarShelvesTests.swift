import AppKit
import Persistence
import SwiftUI
import TestSupport
import Testing

@testable import AgenthesiaCore
@testable import AgenthesiaUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct SidebarShelvesTests {
    @Test func labelNamesTheSectionTheCountAndTheState() {
        #expect(
            SidebarShelves.accessibilityLabel(.settled, count: 1, expanded: false) == "Settled, 1 session, collapsed"
        )
        #expect(
            SidebarShelves.accessibilityLabel(.settled, count: 12, expanded: true) == "Settled, 12 sessions, expanded"
        )
        #expect(
            SidebarShelves.accessibilityLabel(.working, count: 2, expanded: true) == "Working, 2 sessions, expanded"
        )
    }

    @Test func listHeightFollowsTheRowsUpToTheCap() {
        #expect(
            SidebarShelves.listHeight(rows: 2, cap: 270) == 2 * SidebarShelves.rowHeight + SidebarShelves.listPadding
        )
        #expect(SidebarShelves.listHeight(rows: 100, cap: 270) == 270)
    }

    @Test func aShelfIsOpenWhenAskedOrWhileASearchShowsItsMatches() {
        #expect(SidebarShelves.isOpen(stored: true, filtered: false))
        #expect(!SidebarShelves.isOpen(stored: false, filtered: false))
        #expect(SidebarShelves.isOpen(stored: false, filtered: true))
    }

    @Test func shelvesAnimateUnlessReduceMotionIsOn() {
        #expect(SidebarShelves.animation(reduceMotion: false) != nil)
        #expect(SidebarShelves.animation(reduceMotion: true) == nil)
    }

    private func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }

    @Test func workingTakesItsShareAndSettledLeavesTheTopListRoom() {
        // A tall sidebar: each shelf has its full share.
        let tall = SidebarShelves.listHeights(height: 1000, working: 100, settled: 100)
        #expect(close(tall.working, 1000 * SidebarShelves.workingShare))
        #expect(close(tall.settled, 1000 * SidebarShelves.settledShare))
        // A short one: Settled gives way, so the headers and the list above keep their room.
        let short = SidebarShelves.listHeights(height: 400, working: 100, settled: 100)
        #expect(close(short.working, 400 * SidebarShelves.workingShare))
        #expect(abs(400 - short.working - short.settled - SidebarShelves.topRoom) < 0.001)
        // A closed or short Working shelf leaves Settled its share; a closed shelf has no list.
        #expect(
            close(
                SidebarShelves.listHeights(height: 400, working: nil, settled: 100).settled,
                400 * SidebarShelves.settledShare
            )
        )
        let few = SidebarShelves.listHeights(height: 400, working: 1, settled: nil)
        #expect(few.working == SidebarShelves.rowHeight + SidebarShelves.listPadding && few.settled == 0)
        // Before the sidebar is measured, nothing goes negative.
        let unmeasured = SidebarShelves.listHeights(height: 0, working: 3, settled: 3)
        #expect(unmeasured.working == 0 && unmeasured.settled == 0)
    }

    @Test func footerIsHiddenWithoutSettledSessions() async throws {
        let fixture = try await Fixture(sessions: 0)
        defer { fixture.close() }
        await fixture.settle()
        // The list reserves no room for a header (the collapsed footer reserves more than 20 pt; the system's own
        // bottom padding differs between macOS versions) and there is no second list.
        #expect(fixture.sidebarTables().count == 1)
        #expect(fixture.bottomInset() < 20)
    }

    @Test func footerIsCollapsedByDefaultAndKeepsItsHeaderAtTheBottomEdge() async throws {
        let fixture = try await Fixture(sessions: 3)
        defer { fixture.close() }
        await fixture.settle()
        // Only the header: the list above reserves room for it and the footer has no list of its own.
        #expect(fixture.sidebarTables().count == 1)
        #expect(fixture.bottomInset() > 20 && fixture.bottomInset() < 50)
    }

    @Test func anExpandedSettledShelfStaysWithinItsCap() async throws {
        let fixture = try await Fixture(sessions: 40)
        defer { fixture.close() }
        await fixture.settle()
        fixture.model.settledShelfExpanded = true
        await fixture.model.showHistory(fixture.records[0])
        await fixture.settle()
        let tables = fixture.sidebarTables()
        try #require(tables.count == 2)
        let list = try #require(tables.last?.enclosingScrollView)
        let cap = fixture.host.bounds.height * SidebarShelves.settledShare
        // The share is of the sidebar below the search field, which is shorter than the window by a version-dependent
        // amount, so the list is a little under the cap and still well above a third of the window.
        #expect(list.frame.height < cap + 12 && list.frame.height > fixture.host.bounds.height * 0.35)
    }

    @Test func fewSettledSessionsShrinkTheFooterToTheirRows() async throws {
        let fixture = try await Fixture(sessions: 2)
        defer { fixture.close() }
        await fixture.settle()
        fixture.model.settledShelfExpanded = true
        await fixture.model.showHistory(fixture.records[0])
        await fixture.settle()
        let table = try #require(fixture.sidebarTables().last)
        let list = try #require(table.enclosingScrollView)
        #expect(table.numberOfRows == 2)
        // The estimate holds: the list is about as tall as its rows, so it hardly scrolls and has no empty space.
        #expect(list.frame.height < fixture.host.bounds.height * SidebarShelves.settledShare)
        #expect(abs(list.frame.height - table.frame.height) < 12)
    }

    @Test func settledCollapsesWhileOneOfItsRowsIsSelected() async throws {
        let fixture = try await Fixture(sessions: 2)
        defer { fixture.close() }
        await fixture.settle()
        fixture.model.settledShelfExpanded = true
        await fixture.model.showHistory(fixture.records[0])
        await fixture.settle()
        #expect(fixture.sidebarTables().count == 2)
        fixture.model.settledShelfExpanded = false
        // The list leaves with the shelf's animation.
        await eventually {
            fixture.host.layoutSubtreeIfNeeded()
            return fixture.sidebarTables().count == 1
        }
        #expect(fixture.sidebarTables().count == 1)
        // The selection and the session in the detail column stay.
        #expect(fixture.model.sidebarSelection == AnyHashable(fixture.records[0].id))
        #expect(fixture.model.displayed?.session.id == fixture.records[0].id)
    }

    @Test func nextSessionExpandsTheCollapsedShelfItMovesInto() async throws {
        let fixture = try await Fixture(sessions: 3)
        defer { fixture.close() }
        await fixture.settle()
        fixture.model.showingSetup = true
        fixture.model.settledShelfExpanded = false
        await fixture.model.navigate()
        #expect(fixture.model.settledShelfExpanded)
        #expect(fixture.model.sidebarSelection != nil)
        await fixture.settle()
        #expect(fixture.sidebarTables().count == 2)
    }

    @Test func nextSessionExpandsACollapsedWorkingShelfAndLeavesSettledAlone() async throws {
        let fixture = try await Fixture(sessions: 2, running: 1)
        defer { fixture.close() }
        await fixture.settle()
        fixture.model.showingSetup = true
        fixture.model.workingShelfExpanded = false
        await fixture.model.navigate()
        #expect(fixture.model.workingShelfExpanded)
        #expect(!fixture.model.settledShelfExpanded)
        await fixture.manager.closeAll()
    }

    @Test func searchOpensTheFooterOnItsMatchesAndEmptyResultsHideIt() async throws {
        let fixture = try await Fixture(sessions: 12)
        defer { fixture.close() }
        await fixture.settle()
        #expect(fixture.sidebarTables().count == 1)
        // "Session 1" matches 1, 10 and 11; nothing is selected, yet the footer lists them.
        fixture.model.sidebarQuery = "session 1"
        await fixture.settle()
        let tables = fixture.sidebarTables()
        try #require(tables.count == 2)
        #expect(tables.last?.numberOfRows == 3)
        fixture.model.sidebarQuery = "nothing"
        await fixture.settle()
        #expect(fixture.sidebarTables().count == 1)
        #expect(fixture.bottomInset() < 20)
        fixture.model.sidebarQuery = ""
        await fixture.settle()
        #expect(fixture.sidebarTables().count == 1)
    }

    @Test func anIdleSessionIsInTheListAndARunningOneOnTheWorkingShelf() async throws {
        let fixture = try await Fixture(sessions: 0, live: 1, running: 1)
        defer { fixture.close() }
        // The draft selects no row, so the shelf is open by default rather than forced open by the selection.
        fixture.model.showingSetup = true
        await fixture.settle()
        let tables = fixture.sidebarTables()
        try #require(tables.count == 2)
        // The top list holds the Overview row and, right after it with no section between, the idle session; the
        // shelf lists the running one under it.
        #expect(tables[0].numberOfRows == 2)
        #expect(tables[1].numberOfRows == 1)
        let sidebar = fixture.model.sidebar
        #expect(sidebar.section(.active)?.rows.count == 1 && sidebar.section(.working)?.rows.count == 1)
        #expect(SessionSidebarColumn.placeholder(sidebar) == nil)
        let list = try #require(tables[1].enclosingScrollView)
        #expect(abs(list.frame.height - (SidebarShelves.rowHeight + SidebarShelves.listPadding)) < 2)
        await fixture.manager.closeAll()
    }

    @Test func aLoneRowsMoveFromTheListToTheShelfChangesWhatTheAnimationWatches() async throws {
        let fixture = try await Fixture(sessions: 0, live: 1)
        defer { fixture.close() }
        let owner = try #require(fixture.manager.owners.first)
        let id = AnyHashable(try #require(owner.sessionID))
        let idle = SessionSidebarColumn.liveRows(fixture.model.sidebar)
        #expect(idle == .init(active: [id]))
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        while controller.status == .idle { await Task.yield() }
        let running = SessionSidebarColumn.liveRows(fixture.model.sidebar)
        #expect(running == .init(working: [id]))
        #expect(running.arrivals(from: idle) == (false, true))
        await owner.stop()
        await turn.value
        #expect(SessionSidebarColumn.liveRows(fixture.model.sidebar).arrivals(from: running) == (true, false))
        await fixture.manager.closeAll()
    }

    @Test func onlyTheReceivingListSkipsTheSpringEvenWhenTwoRowsTradePlaces() {
        typealias Rows = SessionSidebarColumn.LiveRows
        let before = Rows(active: [1, 2], working: [3])
        #expect(Rows(active: [1], working: [2, 3]).arrivals(from: before) == (false, true))
        #expect(Rows(active: [1, 3], working: [2]).arrivals(from: before) == (true, true))
        #expect(Rows(active: [2, 1, 4], working: [3]).arrivals(from: before) == (false, false))
        #expect(Rows(working: [4]).arrivals(from: Rows()) == (false, true))
        #expect(Rows().arrivals(from: before) == (false, false))
    }

    @Test func theMoveAnimatesUnlessReduceMotionIsOnOrASearchFilters() {
        #expect(SessionSidebarColumn.moveAnimation(reduceMotion: false, filtered: false) == .spring(duration: 0.25))
        #expect(SessionSidebarColumn.moveAnimation(reduceMotion: true, filtered: false) == nil)
        #expect(SessionSidebarColumn.moveAnimation(reduceMotion: false, filtered: true) == nil)
    }

    @Test func aRowMovesIntoTheWorkingShelfsListThatWasThereWithoutRows() async throws {
        let fixture = try await Fixture(sessions: 0, live: 1)
        defer { fixture.close() }
        fixture.model.showingSetup = true
        await fixture.settle()
        // Reuse the empty table so the first row can appear with its header.
        let shelf = try #require(fixture.sidebarTables(includingEmpty: true).first { $0.numberOfRows == 0 })
        #expect(fixture.sidebarTables().count == 1)
        let owner = try #require(fixture.manager.owners.first)
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        while controller.status == .idle { await Task.yield() }
        try await waitUntil {
            fixture.host.layoutSubtreeIfNeeded()
            return shelf.numberOfRows == 1
        }
        #expect(fixture.sidebarTables(includingEmpty: true).contains { $0 === shelf })
        await owner.stop()
        await turn.value
        await fixture.manager.closeAll()
    }

    @Test func noOpenSessionsShowsOnlyWithoutAnyOpenSession() async throws {
        let fixture = try await Fixture(sessions: 1, running: 1)
        defer { fixture.close() }
        await fixture.settle()
        // Every open session is on the shelf: the list area shows nothing.
        #expect(fixture.model.sidebar.section(.active) == nil)
        #expect(SessionSidebarColumn.placeholder(fixture.model.sidebar) == nil)
        fixture.model.sidebarQuery = "nothing"
        #expect(SessionSidebarColumn.placeholder(fixture.model.sidebar) == .noResults)
        // A search that finds only a Settled row leaves no open session on screen.
        fixture.model.sidebarQuery = "session"
        #expect(SessionSidebarColumn.placeholder(fixture.model.sidebar) == .noOpenSessions)
        fixture.model.sidebarQuery = ""
        await fixture.manager.closeAll()
        let settledOnly = try await Fixture(sessions: 1)
        defer { settledOnly.close() }
        #expect(SessionSidebarColumn.placeholder(settledOnly.model.sidebar) == .noOpenSessions)
    }

    @Test func theWorkingShelfSitsAboveSettled() async throws {
        let fixture = try await Fixture(sessions: 40, running: 1)
        defer { fixture.close() }
        await fixture.settle()
        fixture.model.settledShelfExpanded = true
        await fixture.model.showHistory(fixture.records[0])
        await fixture.settle()
        let tables = fixture.sidebarTables()
        try #require(tables.count == 3)
        #expect(tables[1].numberOfRows == 1 && tables[2].numberOfRows == 40)
        let settled = try #require(tables[2].enclosingScrollView)
        #expect(settled.frame.height < fixture.host.bounds.height * SidebarShelves.settledShare + 12)
        // Previous and Next Session follow the shelves' order: the live session comes before Settled.
        fixture.model.showingSetup = true
        #expect(fixture.model.navigationTarget()?.id == fixture.model.sidebar.section(.working)?.rows.first?.id)
        await fixture.manager.closeAll()
    }
}

@MainActor private struct Fixture {
    let directory: URL
    let manager: SessionManager
    let model: SessionWindowModel
    let host: NSHostingView<RootView>
    let window: NSWindow
    let records: [SessionRecord]

    /// `live` sessions of the bundled `MockAgent` are started and left idle, then `running` more are left in a turn;
    /// the caller closes them.
    init(sessions count: Int, live: Int = 0, running: Int = 0) async throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appending(path: "settled-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manager = SessionManager(library: SessionLibrary(databaseURL: directory.appending(path: "history.sqlite")))
        manager.environment = { (ProcessInfo.processInfo.environment, nil) }
        self.manager = manager
        let store = try await manager.library.store()
        let project = ProjectRecord(name: "Project", rootPath: directory.path)
        let agent = AgentInstallRecord(name: "Mock", executable: "unused")
        try await store.createProject(project)
        try await store.createAgentInstall(agent)
        var records: [SessionRecord] = []
        for index in 0..<count {
            let record = SessionRecord(
                projectID: project.id,
                agentInstallID: agent.id,
                title: "Session \(index)",
                workingDirectory: project.rootPath,
                settledAt: .now
            )
            try await store.createSession(record)
            records.append(record)
        }
        self.records = records
        model = SessionWindowModel(sessions: manager)
        await model.refresh()
        if live + running > 0 {
            let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
            let binary = try #require(
                [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"]
                    .map { package.appending(path: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
            )
            for index in 0..<(live + running) {
                let owner = try #require(
                    model.start(directory: directory, agent: .init(name: "Mock", executable: binary.path))
                )
                await owner.startup?.value
                guard index >= live, let controller = owner.controller else { continue }
                Task { await owner.send("slow") }
                while controller.status == .idle { await Task.yield() }
            }
        }
        host = NSHostingView(rootView: RootView(model: model))
        window = OffscreenWindow(size: .init(width: 900, height: 600))
        window.contentView = host
        window.orderFront(nil)
    }

    func settle() async { for _ in 0..<30 { await Task.yield(); host.layoutSubtreeIfNeeded() } }

    func close() {
        model.close()
        window.close()
        try? FileManager.default.removeItem(at: directory)
    }

    /// The sidebar's lists that take room (the transcript has its own table); an empty Working shelf keeps a list of
    /// no height, which `includingEmpty` adds.
    func sidebarTables(includingEmpty: Bool = false) -> [NSTableView] {
        tableViews(in: host).filter { String(describing: type(of: $0)).contains("ListView") }
            .filter { includingEmpty || ($0.enclosingScrollView?.frame.height ?? 0) > 0 }
            .sorted { $0.convert($0.bounds, to: nil).minY > $1.convert($1.bounds, to: nil).minY }
    }

    /// How far above the window's bottom edge the top list's visible rows end.
    func bottomInset() -> CGFloat { sidebarTables().first.map { $0.convert($0.bounds, to: nil).minY } ?? 0 }

    private func tableViews(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tableViews(in:))
    }
}

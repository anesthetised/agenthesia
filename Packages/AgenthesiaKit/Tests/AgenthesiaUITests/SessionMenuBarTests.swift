import ACP
import AppKit
import Foundation
import JSONRPC
import Persistence
import SwiftUI
import TestSupport
import Testing

@testable import AgenthesiaCore
@testable import AgenthesiaUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct SessionMenuBarTests {
    private func fixture() throws -> (URL, SessionManager, AgentInstallRecord) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "menu-bar-\(UUID())")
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

    @Test func anEmptyMenuListsNothing() {
        let menu = SessionMenu(owners: [])
        #expect(menu.needsYou.isEmpty && menu.working.isEmpty)
    }

    @Test(arguments: [false, true])
    func stopAllFollowsRunningTurnsEvenWhenOnlyNeedsYouIsListed(dark: Bool) async throws {
        _ = NSApplication.shared
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let menu = NSHostingMenu(
            rootView: SessionMenuBarContent(sessions: manager).environment(\.colorScheme, dark ? .dark : .light)
        )
        let title = "Stop All Agents"
        menu.update()
        let disabled = try #require(menu.item(withTitle: title))
        #expect(!disabled.isEnabled && disabled.keyEquivalent.isEmpty)

        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        try #require(await owner.submit("run test"))
        try await waitUntil { !controller.pendingPermissions.isEmpty }
        menu.update()
        let item = try #require(menu.item(withTitle: title))
        try #require(item.isEnabled)
        menu.performActionForItem(at: menu.index(of: item))
        try await waitUntil { controller.status == .idle && controller.queuePaused }
        menu.update()
        #expect(menu.item(withTitle: title)?.isEnabled == false)
        await manager.closeAll()
    }

    @Test func thePermissionMenuNamesTheCommandAndOffersOnlyOneTimeRejection() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        await eventually { controller.status == .running }
        let call = ACP.ToolCallUpdate(
            toolCallId: "run",
            title: "git status",
            kind: .execute,
            rawInput: ["command": "git status"]
        )
        let agentID = try #require(controller.session.agentSessionID)
        let options: [ACP.PermissionOption] = [
            .init(optionId: "allow", name: "Allow once", kind: .allowOnce),
            .init(optionId: "no", name: "Reject", kind: .rejectOnce),
        ]
        let answer = Task { await controller.requestPermission(for: call, options: options, in: agentID) }
        await eventually { !controller.pendingPermissions.isEmpty }

        let menu = SessionMenu(owners: manager.owners)
        #expect(menu.working.isEmpty)
        let entry = try #require(menu.needsYou.first)
        #expect(menu.needsYou.count == 1)
        #expect(entry.text == "\(controller.session.title ?? "New Session") · Allow? git status")
        #expect(entry.request?.id == controller.pendingPermissions.first?.id)
        #expect(entry.sessionID == controller.session.id)
        #expect(entry.url == WindowTarget.session(controller.session.id).url)
        #expect(entry.request?.rejectOnce == options[1])

        // The title stays the same while the pending operation changes without a transcript window.
        func updateCommand(_ input: JSONValue) async throws -> SessionMenu.Entry {
            let update = ACP.SessionUpdate.toolCallUpdate(.init(toolCallId: "run", rawInput: input))
            let notification = try JSONValue(encoding: ACP.V1.SessionNotification(sessionId: agentID, update: update))
            let raw = try JSONEncoder().encode(Message.notification(method: "session/update", params: notification))
            await controller.sessionUpdate(update, in: agentID, rawNotification: raw)
            return try #require(SessionMenu(owners: manager.owners).needsYou.first)
        }

        let changed = try await updateCommand(["command": "git", "args": ["push", "--force"]])
        #expect(changed.text.hasSuffix(" · Allow? git push --force"))
        let pending = try #require(changed.request)
        #expect(pending.id == entry.request?.id)
        #expect(PermissionChoice.choices(for: pending) == [.open, .option(options[1])])
        entry.reject()
        #expect(controller.pendingPermissions.first == pending)

        let restored = try await updateCommand(["command": "git status"])
        #expect(restored.text == entry.text)
        entry.reject()
        #expect(controller.pendingPermissions.first == restored.request)

        let malformed = try await updateCommand(["command": "git", "args": ["push", 1, "--force"]])
        #expect(malformed.text.hasSuffix(#" · Allow? {"args":["push",1,"--force"],"command":"git"}"#))
        malformed.reject()
        #expect(await answer.value == .selected("no"))
        // Answered, the request is gone and a second answer from a stale menu does nothing.
        malformed.reject()
        await owner.stop()
        await turn.value
        await manager.closeAll()
    }

    @Test(arguments: [false, true])
    func anEntryAnswersTheRequestItListedNotTheOneThatIsFirstNow(ambiguous: Bool) async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        await eventually { controller.status == .running }
        let agentID = try #require(controller.session.agentSessionID)
        let options: [ACP.PermissionOption] = [
            .init(optionId: "allow", name: "Allow once", kind: .allowOnce),
            .init(optionId: "no", name: "Reject", kind: .rejectOnce),
        ]
        let firstCall = ACP.ToolCallUpdate(toolCallId: "first", title: "swift build", kind: .execute)
        let first = Task { await controller.requestPermission(for: firstCall, options: options, in: agentID) }
        await eventually { controller.pendingPermissions.count == 1 }
        let firstID = try #require(controller.pendingPermissions.first?.id)
        let secondCall = ACP.ToolCallUpdate(toolCallId: "second", title: "swift test", kind: .execute)
        var choices = options
        if ambiguous { choices.append(.init(optionId: "skip", name: "Skip", kind: .rejectOnce)) }
        let second = Task { await controller.requestPermission(for: secondCall, options: choices, in: agentID) }
        await eventually { controller.pendingPermissions.count == 2 }

        // The menu lists the first request; it is answered elsewhere while the menu is open.
        let entry = try #require(SessionMenu(owners: manager.owners).needsYou.first)
        #expect(entry.request?.id == firstID)
        #expect(controller.answerPermission(firstID, with: "no"))
        #expect(await first.value == .selected("no"))
        let remaining = try #require(controller.pendingPermissions.first)
        #expect(remaining.id != firstID)

        // The click on the gone request does nothing: the second one is still pending.
        entry.reject()
        #expect(controller.pendingPermissions.map(\.id) == [remaining.id])

        let refreshed = try #require(SessionMenu(owners: manager.owners).needsYou.first)
        if ambiguous {
            #expect(refreshed.request?.rejectOnce == nil)
            refreshed.reject()
            #expect(controller.pendingPermissions.first == remaining)
        } else {
            #expect(refreshed.request?.rejectOnce == options[1])
        }

        await owner.stop()
        _ = await second.value
        await turn.value
        await manager.closeAll()
    }

    @Test func aRunningTurnIsAWorkingEntryWithItsShelfTime() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        let turn = Task { await owner.send("slow") }
        await eventually { controller.status == .running && controller.turnStartedAt != nil }
        let started = try #require(controller.turnStartedAt)

        let menu = SessionMenu(owners: manager.owners, now: started.addingTimeInterval(72))
        #expect(menu.needsYou.isEmpty)
        let entry = try #require(menu.working.first)
        #expect(entry.text == "\(controller.session.title ?? "New Session") · Working 1m 12s")
        #expect(entry.request == nil)
        #expect(entry.url == WindowTarget.session(controller.session.id).url)

        await owner.stop()
        await turn.value
        await manager.closeAll()
    }

    @Test func anUnseenResultIsListedWithoutCountingTowardNeedsYou() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        await owner.send("hello")
        let menu = SessionMenu(owners: manager.owners)
        #expect(menu.needsYou.isEmpty && menu.working.isEmpty)
        #expect(menu.finished.count == 1 && menu.finished.first?.sessionID == owner.sessionID)
        owner.markSeen()
        #expect(SessionMenu(owners: manager.owners).finished.isEmpty)
        await manager.closeAll()
    }

    @Test func anIdleSessionIsNotListed() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        #expect(owner.activity == .idle)
        // Working lists the sidebar's Working shelf, which holds turns only.
        let menu = SessionMenu(owners: manager.owners)
        #expect(menu.needsYou.isEmpty && menu.working.isEmpty)
        await manager.closeAll()
    }

    @Test func theWorkingEntryNamesThePlanStepInsteadOfTheTime() async throws {
        let (directory, manager, agent) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(directory: directory, agent: agent)
        await owner.startup?.value
        let controller = try #require(owner.controller)
        await owner.send("plan")
        await eventually { controller.transcript.plan != nil }
        owner.markSeen()
        try #require(await owner.submit("slow"))
        let before = try #require(SessionMenu(owners: manager.owners).working.first)
        #expect(!before.text.contains("Echo it back"))
        #expect(before.text.contains(" · Working "))

        // No transcript window publishes this update. The menu must sample the new turn's plan.
        let id = try #require(controller.session.agentSessionID)
        let step = ACP.PlanEntry(content: "Check results", priority: .medium, status: .inProgress)
        let update = ACP.SessionUpdate.plan(.init(entries: [step]))
        let notification = try JSONValue(encoding: ACP.V1.SessionNotification(sessionId: id, update: update))
        let raw = try JSONEncoder().encode(Message.notification(method: "session/update", params: notification))
        await controller.sessionUpdate(update, in: id, rawNotification: raw)
        let entry = try #require(SessionMenu(owners: manager.owners).working.first)
        #expect(entry.text.hasSuffix(" · Check results"))

        await owner.stop()
        await manager.closeAll()
    }

    @Test func aFailedStartIsNeededAndHasNoRequest() async throws {
        let (directory, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = manager.start(
            directory: directory,
            agent: AgentInstallRecord(name: "Gone", executable: "/nonexistent")
        )
        await owner.startup?.value
        let menu = SessionMenu(owners: manager.owners)
        let entry = try #require(menu.needsYou.first)
        #expect(entry.text.hasSuffix(" · Failed"))
        #expect(entry.opensOverview == (owner.sessionID == nil))
        #expect(entry.request == nil)
        await manager.closeAll()
    }

    /// Hosts `view` in an offscreen window and lets it settle; hosted SwiftUI exposes no accessibility tree to a test
    /// without an assistive client, so the tests below read what the view measures.
    private func host<V: View>(_ view: V, in window: OffscreenWindow) -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderFront(nil)
        return host
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<10 { await Task.yield(); host.layoutSubtreeIfNeeded() }
    }

    @Test func theContentViewGrowsWithTheSessionsItLists() async throws {
        _ = NSApplication.shared
        let (directory, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let window = OffscreenWindow(size: .init(width: 400, height: 300))
        defer { window.close() }
        let host = host(SessionMenuBarContent(sessions: manager), in: window)
        await settle(host)
        let empty = host.fittingSize.height
        #expect(empty > 0)

        let owner = manager.start(
            directory: directory,
            agent: AgentInstallRecord(name: "Gone", executable: "/nonexistent")
        )
        await owner.startup?.value
        await settle(host)
        // A Needs You section: its header and the failed session.
        #expect(host.fittingSize.height > empty)
        await manager.closeAll()
    }

    @Test func theLabelShowsTheNeedsYouCountOnlyWhileItIsAboveZero() async throws {
        _ = NSApplication.shared
        let (directory, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let window = OffscreenWindow(size: .init(width: 400, height: 300))
        defer { window.close() }
        let host = host(SessionMenuBarLabel(sessions: manager), in: window)
        await settle(host)
        let bare = host.fittingSize.width
        #expect(bare > 0)

        let owner = manager.start(
            directory: directory,
            agent: AgentInstallRecord(name: "Gone", executable: "/nonexistent")
        )
        await owner.startup?.value
        await settle(host)
        #expect(host.fittingSize.width > bare)
        await manager.closeAll()
    }

    @Test func presenceFollowsTheWindowCount() {
        var windows = 0
        let presence = WindowPresence(count: { windows })
        #expect(!presence.isOpen)
        windows = 2
        presence.refresh()
        #expect(presence.isOpen)
        windows = 0
        presence.refresh()
        #expect(!presence.isOpen)
    }
}

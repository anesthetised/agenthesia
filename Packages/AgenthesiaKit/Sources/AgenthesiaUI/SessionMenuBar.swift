public import AgenthesiaCore
import AppKit
public import SwiftUI

/// The menu bar item's icon, with the number of sessions in Needs You beside it while there are any.
public struct SessionMenuBarLabel: View {
    private let sessions: SessionManager

    public init(sessions: SessionManager) { self.sessions = sessions }

    public var body: some View {
        let count = sessions.attentionCount
        HStack {
            Image(systemName: "sparkles")
            if count > 0 { Text(count, format: .number) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count > 0 ? "Agenthesia, \(count) need you" : "Agenthesia")
    }
}

/// The menu bar item's session lists and app-wide commands (ADR-0046, ADR-0051).
/// A session opens through its `WindowTarget` URL, as a notification does (ADR-0030).
public struct SessionMenuBarContent: View {
    private let sessions: SessionManager
    private let open: (URL) -> Void
    @State private var windows = WindowPresence()
    @Environment(\.openWindow) private var openWindow

    public init(sessions: SessionManager, open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.sessions = sessions
        self.open = open
    }

    public var body: some View {
        let menu = SessionMenu(owners: sessions.owners)
        if !menu.needsYou.isEmpty {
            Section("Needs You") { ForEach(menu.needsYou) { entry($0) } }
        }
        if !menu.working.isEmpty {
            Section("Working") { ForEach(menu.working) { entry($0) } }
        }
        if !menu.finished.isEmpty {
            Section("Finished") { ForEach(menu.finished) { entry($0) } }
        }
        Divider()
        StopAllAgentsButton(sessions: sessions)
        Button("New Session", action: showWindow)
        if !windows.isOpen { Button("Open Agenthesia", action: showWindow) }
    }

    /// A one-time rejection is the only extra action available without opening the session.
    @ViewBuilder private func entry(_ entry: SessionMenu.Entry) -> some View {
        if entry.request?.rejectOnce != nil {
            Menu(entry.text) {
                Button("Open") { show(entry) }.disabled(entry.url == nil)
                Button("Reject once", action: entry.reject)
            }
        } else if entry.opensOverview {
            Button(entry.text) {
                openWindow(value: WindowTarget.board)
                NSApp.activate()
            }
        } else {
            Button(entry.text) { show(entry) }.disabled(entry.url == nil)
        }
    }

    private func show(_ entry: SessionMenu.Entry) {
        if let url = entry.url { open(url) }
    }

    private func showWindow() {
        openWindow(value: WindowTarget.launch)
        NSApp.activate()
    }
}

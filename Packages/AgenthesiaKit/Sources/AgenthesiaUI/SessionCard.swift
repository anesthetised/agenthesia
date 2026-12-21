import ACP
import AgenthesiaCore
import SwiftUI

/// One live session on the board: what its sidebar row says, the agent's last line and, while a permission request
/// waits, its operation and the agent's options. Clicking the card selects the session.
struct SessionCard: View {
    /// What a card shows, read from the session on every render like the sidebar row.
    @MainActor struct Content: Identifiable {
        let row: SessionSidebar.Row
        let title: String
        let project: String?
        let isScratch: Bool
        private let owner: LiveSession
        private let initialReason: String?
        let activity: LiveSession.Activity
        var reason: String? { activity == .working ? owner.reason : initialReason }
        var lastLine: String? {
            guard request == nil else { return nil }
            return activity == .working ? session?.currentAgentLine : session?.transcript.agentLastLine
        }
        let lastActivity: Date?
        let turnStartedAt: Date?
        /// The oldest pending permission request and the session that answers it.
        let request: SessionController.PendingPermission?
        let session: SessionController?

        var id: AnyHashable { row.id }

        /// Explain held edits and abnormal stops even if the agent wrote a partial reply.
        var compactDetail: String? {
            guard activity == .done, let session, session.queueEdits == 0 else { return reason ?? lastLine }
            switch session.transcript.lastStopReason {
            case .refusal, .maxTokens, .maxTurnRequests: return reason
            default: return lastLine ?? reason
            }
        }

        init(owner: LiveSession, row: SessionSidebar.Row, model: SessionWindowModel) {
            self.row = row
            title = row.title
            project = row.project?.name
            isScratch = model.isScratch(row.project)
            activity = owner.activity
            session = owner.controller
            request = session?.pendingPermissions.first
            // The operation has its own row below the summary. Do not repeat the tool title there.
            self.owner = owner
            initialReason = request == nil && activity != .working ? model.reason(of: owner) : nil
            lastActivity = row.lastActivity
            turnStartedAt = activity == .working ? session?.turnStartedAt : nil
        }

        /// Approval on a card requires the entire structured command and no diff.
        var choices: [PermissionChoice] { request.map { PermissionChoice.choices(for: $0) } ?? [] }

        /// The running turn's `Working 1m 12s`, as on the Working shelf (`SessionSidebar.shelfTime`); else the time of
        /// the last activity, as on a row in the list.
        func time(now: Date = .now) -> String? {
            SessionSidebar.shelfTime(turnStartedAt: turnStartedAt, now: now)
                ?? lastActivity.map { RelativeTime.short(from: $0, to: now) }
        }

        /// The row's label, then the agent's last line.
        func accessibilityLabel(now: Date = .now) -> String {
            let shelf = SessionSidebar.shelfTime(turnStartedAt: turnStartedAt, now: now)
            let label = SessionRow.accessibilityLabel(
                title: title,
                project: project,
                reason: reason,
                status: activity,
                lastActivity: shelf == nil ? lastActivity : nil,
                shelfTime: shelf,
                now: now
            )
            return [label, lastLine].compactMap(\.self).joined(separator: ", ")
        }
    }

    let content: Content
    let open: () -> Void

    var body: some View {
        if content.activity.attention.needsYou {
            VStack(alignment: .leading, spacing: 10) {
                TimelineView(.everyMinute) { summary(now: $0.date) }
                if let request = content.request, let session = content.session {
                    BoardPermission(request: request, session: session, choices: content.choices, open: open)
                        .id(DockedPermission([request])?.identity)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.separator) }
        } else if let turnStartedAt = content.turnStartedAt {
            TimelineView(.periodic(from: turnStartedAt, by: 1)) { summary(now: $0.date) }
        } else {
            TimelineView(.everyMinute) { summary(now: $0.date) }
        }
    }

    /// The card's button: one accessibility element with the row's label and the last line, a stop of Tab.
    private func summary(now: Date) -> some View {
        let compact = !content.activity.attention.needsYou
        return Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProjectBadgeView(name: content.project, isScratch: content.isScratch)
                    Text(content.title).font(compact ? .body : .headline).lineLimit(1)
                    if compact {
                        if let project = content.project {
                            Text(project).foregroundStyle(.secondary).font(.subheadline).lineLimit(1)
                        }
                        if let detail = content.compactDetail {
                            Text(detail).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                        }
                    }
                    Spacer(minLength: 4)
                    StatusIcon(activity: content.activity)
                    if let time = content.time(now: now) {
                        Text(time).font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                    }
                }
                if !compact {
                    if content.project != nil || content.reason != nil {
                        SubtitleLayout {
                            if let project = content.project { Text(project).lineLimit(1) }
                            if let reason = content.reason {
                                Text(content.project == nil ? reason : " · \(reason)").lineLimit(1)
                            }
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let line = content.lastLine { Text(line).lineLimit(2) }
                }
            }
            .padding(.vertical, compact ? 8 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // In the key view loop also without keyboard navigation, so Tab reaches every card (ADR-0046).
        .focusable()
        .onKeyPress(keys: [.space, .return]) { _ in
            open()
            return .handled
        }
        .accessibilityLabel(content.accessibilityLabel(now: now))
    }
}

/// Only a command shown in full can be approved here. Keep the four-line preview for longer commands.
private struct BoardPermission: View {
    let request: SessionController.PendingPermission
    let session: SessionController
    let choices: [PermissionChoice]
    let open: () -> Void
    @State private var arming = PermissionArming(shownAt: .now)
    /// Only how the buttons look; `arming` decides whether an answer counts.
    @State private var armed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let docked = DockedPermission([request]) {
                Label(docked.operation, systemImage: docked.symbol).fontWeight(.semibold).lineLimit(2)
                if let command = docked.command {
                    Text(verbatim: command).font(.caption.monospaced())
                        .lineLimit(choices.contains(.open) ? PermissionCommand.boardLines : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            WrappingLayout(spacing: 8) {
                ForEach(choices) { choice in
                    switch choice {
                    case .open: Button("Open", action: open).buttonStyle(.borderedProminent)
                    case .option(let option):
                        Button(option.kind == .allowOnce ? "Allow Once" : "Reject Once") { answer(option) }
                    }
                }
            }
            .disabled(!armed)
            // If another card leaves this row or the grid wraps, the answer under the pointer can change.
            // Measure in board coordinates so ordinary scrolling leaves the buttons alone.
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("board")).integral }) { _ in
                armed = false
                arming = PermissionArming(shownAt: .now)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Permission request")
        .task(id: arming) {
            try? await Task.sleep(until: arming.armedAt, clock: .continuous)
            if !Task.isCancelled { armed = true }
        }
    }

    private func answer(_ option: ACP.PermissionOption) {
        guard arming.accepts(at: .now), session.pendingPermissions.first == request else { return }
        session.answerPermission(request.id, with: option.optionId)
    }
}

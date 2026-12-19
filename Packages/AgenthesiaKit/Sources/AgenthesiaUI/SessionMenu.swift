import AgenthesiaCore
import Foundation

/// What the menu bar item lists (ADR-0046): the sessions that need the user, then the ones on the Working shelf.
/// Derived on every read from the live sessions, like the sidebar it agrees with; nothing is stored.
struct SessionMenu {
    struct Entry: Identifiable {
        let id: AnyHashable
        /// Nil while a starting session has no record, and so no window target, yet.
        let sessionID: UUID?
        /// `title · detail`.
        let text: String
        /// The menu can reject the displayed request once. Granting it requires opening the session.
        let request: SessionController.PendingPermission?
        let reject: () -> Void

        var url: URL? { sessionID.flatMap { WindowTarget.session($0).url } }
    }

    let needsYou: [Entry]
    let working: [Entry]

    /// A Needs You entry reads `title · reason` (`LiveSession.reason`). A Working entry reads `title · step`, the plan
    /// entry in progress, or else `title · Working 1m 12s`, the sidebar's shelf time.
    @MainActor init(owners: [LiveSession], now: Date = .now) {
        let sidebar = SessionSidebar(projects: [], history: [], owners: owners)
        func entries(_ rows: [SessionSidebar.Row], needsYou: Bool) -> [Entry] {
            rows.compactMap { row in
                guard case .live(let owner) = row.source else { return nil }
                let requests = needsYou ? owner.controller?.pendingPermissions ?? [] : []
                let detail: String?
                if !requests.isEmpty {
                    detail = SidebarReason.text(
                        activity: .needsInput,
                        permissionTitles: requests.map {
                            PermissionCommand.explicitCommand(of: $0.toolCall) ?? $0.callTitle
                        }
                    )
                } else if needsYou {
                    detail = owner.reason
                } else {
                    detail =
                        PlanProgress(owner.controller?.transcript.plan)?.current
                        ?? SessionSidebar.shelfTime(turnStartedAt: owner.controller?.turnStartedAt, now: now)
                }
                let request = requests.first
                return Entry(
                    id: row.id,
                    sessionID: owner.sessionID,
                    text: [row.title, detail].compactMap(\.self).joined(separator: " · "),
                    request: request,
                    reject: { [weak owner] in
                        guard let request, let option = request.rejectOnce, let session = owner?.controller,
                            session.pendingPermissions.first == request
                        else { return }
                        session.answerPermission(request.id, with: option.optionId)
                    }
                )
            }
        }
        needsYou = entries(sidebar.needsYou, needsYou: true)
        working = entries(sidebar.section(.working)?.rows ?? [], needsYou: false)
    }
}

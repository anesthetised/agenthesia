import AgenthesiaCore
import Foundation

/// Blocking and failed sessions, the Working shelf and unseen results.
/// Derived on every read from the live sessions, like the sidebar it agrees with; nothing is stored.
struct SessionMenu {
    struct Entry: Identifiable {
        let id: AnyHashable
        /// Nil while a starting session has no record, and so no window target, yet.
        let sessionID: UUID?
        /// An early failure can require a decision before there is a record to open by URL.
        let opensOverview: Bool
        /// `title · detail`.
        let text: String
        /// The menu can reject the displayed request once. Granting it requires opening the session.
        let request: SessionController.PendingPermission?
        let reject: () -> Void

        var url: URL? { sessionID.flatMap { WindowTarget.session($0).url } }
    }

    let needsYou: [Entry]
    let working: [Entry]
    let finished: [Entry]

    /// A Needs You entry reads `title · reason` (`LiveSession.reason`). A Working entry reads `title · step`, the plan
    /// entry in progress, or else `title · Working 1m 12s`, the sidebar's shelf time.
    @MainActor init(owners: [LiveSession], now: Date = .now) {
        let sidebar = SessionSidebar(projects: [], history: [], owners: owners)
        func entries(_ rows: [SessionSidebar.Row], onShelf: Bool = false) -> [Entry] {
            rows.compactMap { row in
                guard case .live(let owner) = row.source else { return nil }
                let requests = owner.controller?.pendingPermissions ?? []
                let detail: String?
                if !requests.isEmpty {
                    detail = SidebarReason.text(
                        activity: .needsInput,
                        permissionTitles: requests.map {
                            PermissionCommand.explicitCommand(of: $0.toolCall) ?? $0.callTitle
                        }
                    )
                } else if !onShelf {
                    detail = owner.reason
                } else {
                    detail =
                        owner.controller?.currentPlanStep
                        ?? SessionSidebar.shelfTime(turnStartedAt: owner.controller?.turnStartedAt, now: now)
                }
                let request = requests.first
                return Entry(
                    id: row.id,
                    sessionID: owner.sessionID,
                    opensOverview: owner.sessionID == nil && owner.activity.attention.needsYou,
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
        needsYou = entries(sidebar.needsYou)
        working = entries(sidebar.section(.working)?.rows ?? [], onShelf: true)
        finished = entries(sidebar.finished)
    }
}

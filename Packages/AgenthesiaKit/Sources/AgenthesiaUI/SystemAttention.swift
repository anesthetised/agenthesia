import AgenthesiaCore
import AppKit
import UserNotifications

/// Posts notices to Notification Center and shows the Dock badge and tile (ADR-0026, ADR-0030, ADR-0031).
@MainActor final class SystemAttention: NSObject, AttentionSink, UNUserNotificationCenterDelegate {
    /// What a notification carries and what its buttons do. Pure, so it is tested without the system.
    struct Payload: Equatable {
        static let decisionCategory = "agenthesia.decision"
        static let reject = "agenthesia.reject"

        enum Route: Equatable {
            case open(sessionID: UUID)
            case reject(sessionID: UUID, requestID: UUID, operationID: UUID)
        }

        let title: String
        let body: String
        let category: String?
        let userInfo: [String: String]
        let sound: Bool

        init(_ notice: AttentionNotice) {
            title = notice.title
            body = notice.body
            var info = ["session": notice.sessionID.uuidString]
            switch notice.kind {
            case .permission(let requestID, let rejectOperationID):
                info["request"] = requestID.uuidString
                info["operation"] = rejectOperationID?.uuidString
                category = rejectOperationID == nil ? nil : Self.decisionCategory
                sound = true
            case .input(let requestID):
                info["request"] = requestID.uuidString
                category = nil
                sound = true
            case .signIn, .failure:
                category = nil
                sound = true
            case .finished:
                category = nil
                sound = false
            }
            userInfo = info
        }

        /// A tap opens the session. Only a one-time rejection can be sent from a banner.
        static func route(action: String, userInfo: [String: String]) -> Route? {
            guard let session = userInfo["session"].flatMap(UUID.init(uuidString:)) else { return nil }
            switch action {
            case UNNotificationDefaultActionIdentifier:
                return .open(sessionID: session)
            case reject:
                guard let request = userInfo["request"].flatMap(UUID.init(uuidString:)),
                    let operation = userInfo["operation"].flatMap(UUID.init(uuidString:))
                else { return nil }
                return .reject(sessionID: session, requestID: request, operationID: operation)
            default:
                return nil
            }
        }
    }

    private let center: UNUserNotificationCenter
    private let open: (URL) -> Void
    private let badge: (String?) -> Void
    private let icon: (DockIconState) -> Void
    private var shownIcon: DockIconState?
    weak var attention: SessionAttention?

    init(
        center: UNUserNotificationCenter = .current(),
        open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        badge: @escaping (String?) -> Void = { NSApp.dockTile.badgeLabel = $0 },
        icon: ((DockIconState) -> Void)? = nil
    ) {
        self.center = center
        self.open = open
        self.badge = badge
        self.icon = icon ?? DockTileRenderer().show
        super.init()
        center.delegate = self
        // Sessions end with the app, so a banner from an earlier run can only lead nowhere.
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Payload.decisionCategory,
                actions: [UNNotificationAction(identifier: Payload.reject, title: "Reject once")],
                intentIdentifiers: []
            )
        ])
    }

    func requestAuthorization() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    func post(_ notice: AttentionNotice) {
        let payload = Payload(notice)
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.userInfo = payload.userInfo
        content.threadIdentifier = notice.sessionID.uuidString
        if let category = payload.category { content.categoryIdentifier = category }
        if payload.sound { content.sound = .default }
        center.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
    }

    func remove(ids: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func setDock(badge count: Int, live: Int) {
        badge(count > 0 ? String(count) : nil)
        // Redrawing the tile is not free, and the same state arrives on every change of any session.
        let state = DockIconState(live: live, awake: count > 0)
        guard state != shownIcon else { return }
        shownIcon = state
        icon(state)
    }

    func handle(action: String, userInfo: [String: String]) {
        switch Payload.route(action: action, userInfo: userInfo) {
        case .open(let sessionID):
            if let url = WindowTarget.session(sessionID).url { open(url) }
        case .reject(let sessionID, let requestID, let operationID):
            attention?.reject(requestID: requestID, operationID: operationID, in: sessionID)
        case nil:
            break
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let info = response.notification.request.content.userInfo as? [String: String] ?? [:]
        await handle(action: action, userInfo: info)
    }

    /// The board, sidebar and menu already flag unseen results while the app is active.
    nonisolated static func foregroundOptions(for identifier: String) -> UNNotificationPresentationOptions {
        identifier.hasPrefix("finished.") ? [] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        Self.foregroundOptions(for: notification.request.identifier)
    }
}

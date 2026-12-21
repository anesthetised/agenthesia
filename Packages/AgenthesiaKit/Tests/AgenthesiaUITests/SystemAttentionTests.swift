import Foundation
import Persistence
import Testing
import UserNotifications

@testable import AgenthesiaCore
@testable import AgenthesiaUI

@MainActor @Suite struct SystemAttentionTests {
    private typealias Payload = SystemAttention.Payload

    private func notice(_ kind: AttentionNotice.Kind) -> AttentionNotice {
        .init(id: "n", sessionID: UUID(), kind: kind, title: "Title", body: "Body")
    }

    @Test func sessionURLsRoundTripAndOnlyWellFormedOnesAreAccepted() throws {
        let id = UUID()
        let url = try #require(WindowTarget.session(id).url)
        #expect(url.absoluteString == "agenthesia://session/\(id.uuidString)")
        #expect(WindowTarget(url: url) == .session(id))
        #expect(WindowTarget.launch.url == nil)
        for text in [
            "https://session/\(id.uuidString)", "agenthesia://other/\(id.uuidString)", "agenthesia://session",
            "agenthesia://session/not-a-uuid", "agenthesia://session/\(id.uuidString)/extra",
        ] {
            #expect(WindowTarget(url: try #require(URL(string: text))) == nil, "\(text)")
        }
    }

    @Test func permissionNoticesOfferOnlyAnAvailableOneTimeRejection() {
        let request = UUID()
        let operation = UUID()
        let rejectable = notice(.permission(requestID: request, rejectOperationID: operation))
        let payload = Payload(rejectable)
        #expect(payload.category == Payload.decisionCategory)
        #expect(
            payload.userInfo == [
                "session": rejectable.sessionID.uuidString, "request": request.uuidString,
                "operation": operation.uuidString,
            ]
        )
        #expect(payload.sound && payload.title == "Title" && payload.body == "Body")
        let openOnly = Payload(notice(.permission(requestID: request, rejectOperationID: nil)))
        #expect(openOnly.category == nil && openOnly.userInfo["operation"] == nil)
        #expect(Payload.route(action: Payload.reject, userInfo: openOnly.userInfo) == nil)
    }

    @Test func otherNoticesHaveNoButtonsAndOnlyAFinishedTurnIsSilent() {
        let request = UUID()
        let input = Payload(notice(.input(requestID: request)))
        #expect(input.category == nil && input.sound && input.userInfo["request"] == request.uuidString)
        let failure = Payload(notice(.failure))
        #expect(failure.category == nil && failure.sound && failure.userInfo["request"] == nil)
        let finished = Payload(notice(.finished))
        #expect(finished.category == nil && !finished.sound)
    }

    @Test func aFinishedTurnStaysQuietInTheForeground() {
        #expect(SystemAttention.foregroundOptions(for: "finished.session.3").isEmpty)
        for id in ["failure.session", "input.request", "permission.request", "sign-in.session"] {
            #expect(SystemAttention.foregroundOptions(for: id).contains(.banner))
        }
    }

    @Test func tapsOpenAndOnlyTheRejectActionAnswersARequest() {
        let session = UUID()
        let request = UUID()
        let operation = UUID()
        var info = ["session": session.uuidString, "request": request.uuidString]
        #expect(Payload.route(action: Payload.reject, userInfo: info) == nil)
        info["operation"] = "invalid"
        #expect(Payload.route(action: Payload.reject, userInfo: info) == nil)
        info["operation"] = operation.uuidString
        #expect(
            Payload.route(action: UNNotificationDefaultActionIdentifier, userInfo: info)
                == .open(sessionID: session)
        )
        // A button from an older build cannot approve anything.
        #expect(Payload.route(action: "agenthesia.allow", userInfo: info) == nil)
        #expect(
            Payload.route(action: Payload.reject, userInfo: info)
                == .reject(sessionID: session, requestID: request, operationID: operation)
        )
        #expect(Payload.route(action: UNNotificationDismissActionIdentifier, userInfo: info) == nil)
        #expect(Payload.route(action: "other", userInfo: info) == nil)
        #expect(Payload.route(action: Payload.reject, userInfo: ["session": session.uuidString]) == nil)
        #expect(Payload.route(action: UNNotificationDefaultActionIdentifier, userInfo: [:]) == nil)
        #expect(Payload.route(action: UNNotificationDefaultActionIdentifier, userInfo: ["session": "x"]) == nil)
    }
}

import ACP
import Foundation

/// How one turn of a live session ended. `SessionController` reports it once for every turn it starts, a cancelled or
/// failed one included, right after the turn's end is recorded, and `SessionManager` receives it (#356): delegation
/// delivers results from it (ADR-0051).
struct TurnEnd: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// The agent answered the prompt; `cancelled` also after Stop, a steering prompt or closing the session.
        case finished(ACP.StopReason)
        /// The agent rejected the prompt, or the session failed during the turn.
        case failed(String)
    }

    let sessionID: UUID
    let turnID: UUID
    /// Who sent the turn's first prompt.
    let origin: QueuedPrompt.Origin
    /// Every reply requested in the group shares the turn's last agent message. A pre-wire Stop leaves them queued.
    let replyTaskIDs: Set<UUID>
    let reason: Reason
    /// The text of the turn's last agent message, which is a delegated task's result (ADR-0051).
    let lastAgentMessage: String?
}

extension TranscriptState {
    /// The text of the last agent message in `turn`; nil when the agent said nothing in it.
    func lastAgentMessage(in turn: UUID) -> String? {
        for item in items.reversed() {
            guard let message = item.message else { continue }
            if message.role == .assistant, message.turnID == turn { return message.text }
            if message.role == .user, message.turnID != turn { break }
        }
        return nil
    }
}

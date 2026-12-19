extension LiveSession {
    /// What this activity asks of the user. An unread result stays visible without adding to the badge.
    public enum Attention: Sendable {
        case blocking, failed, finished, none

        public var needsYou: Bool { self == .blocking || self == .failed }
    }

    /// A live session's state in priority order (ADR-0026).
    public enum Activity: String, Sendable {
        case needsInput = "Needs input"
        case failed = "Failed"
        case working = "Working"
        case done = "Done"
        case idle = "Idle"

        public var attention: Attention {
            switch self {
            case .needsInput: .blocking
            case .failed: .failed
            case .done: .finished
            case .working, .idle: .none
            }
        }

        static func derive(
            starting: Bool,
            failed: Bool,
            status: SessionController.Status?,
            needsInput: Bool,
            unseen: Bool
        ) -> Activity {
            if needsInput { return .needsInput }
            if failed || status == .failed { return .failed }
            if starting || [.starting, .running, .stopping].contains(status) { return .working }
            return unseen ? .done : .idle
        }
    }
}

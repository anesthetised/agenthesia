import AgenthesiaCore
import Foundation
import Observation
import Persistence

/// The merge sheet's state for one session (ADR-0032).
@Observable final class MergeRequest: Identifiable {
    let session: SessionRecord
    /// Nil while Git is being asked.
    var check: SessionManager.MergeCheck?
    let subdirectory: String?
    var paths: [String]? {
        guard case .ready(_, _, _, let paths, _) = check else { return nil }
        return paths
    }
    var outsidePaths: [String] {
        guard let subdirectory, let paths else { return [] }
        return paths.filter { !$0.hasPrefix(subdirectory + "/") }
    }
    var message: String
    var isMerging = false
    var failure: SessionManager.MergeError?
    var id: UUID { session.id }

    init(session: SessionRecord, message: String, subdirectory: String? = nil) {
        self.subdirectory = subdirectory
        self.session = session
        self.message = message
    }

    var title: String { session.baseBranch.map { "Merge into \($0)" } ?? "Merge" }

    static let pushDefaultsKey = "pushAfterMerge"

    /// The merge pushes the base branch: it has a remote upstream and the remembered choice is on (ADR-0045).
    var pushes: Bool {
        guard case .ready(_, _, _, _, _?) = check else { return false }
        return UserDefaults.standard.bool(forKey: Self.pushDefaultsKey)
    }

    var canMerge: Bool {
        guard case .ready = check, !isMerging else { return false }
        return !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A blocker replaces the Merge button with its explanation.
    var isBlocked: Bool {
        if case .blocked = check { true } else { false }
    }
}

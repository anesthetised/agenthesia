public import Foundation
public import Persistence
import Workspace

extension SessionManager {
    /// What deleting a saved session takes with it besides its history, for the confirmation (ADR-0044).
    public enum DeleteSummary: Equatable, Sendable {
        case merged
        case discarded
        /// The worktree and branch go first; nil when Git could not count what they hold.
        case worktree(DiscardSummary?)
        /// The checkout is gone, but deleting this session still deletes its branch.
        case branch(name: String, commits: Int?)
        /// A session without a project: its folder goes to the Trash (ADR-0048).
        case folder(name: String, files: Int)
        /// The session never stored an event.
        case failedToStart
        case history
    }

    public enum DeleteError: LocalizedError, Equatable {
        case live, busy, changed

        public var errorDescription: String? {
            switch self {
            case .live: "Settle the session first."
            case .busy: "The session is being merged, pushed, discarded or deleted. Try again once that has finished."
            case .changed: "The work to be deleted changed. Choose Delete Session again to review it."
            }
        }
    }

    public func deleteSummary(_ session: SessionRecord) async throws -> DeleteSummary {
        let events = try await library.lastEvents()
        if let project = try await library.project(id: session.projectID) {
            if let folder = scratchFolder(of: session, project: project) {
                return .folder(name: folder.lastPathComponent, files: Self.fileCount(in: folder))
            }
            // A recorded merge can leave a worktree with new work. Check the same path delete will remove.
            if let worktree = worktree(of: session, project: project) {
                if FileManager.default.fileExists(atPath: worktree.directory.path) {
                    return .worktree(try? await discardSummary(session))
                }
                if events.outcomes[session.id] == nil, try await SessionWorkspace.hasRemainingBranch(worktree) {
                    return .branch(name: worktree.branch, commits: try? await discardSummary(session).commits)
                }
            }
        }
        switch events.outcomes[session.id] {
        case .merged: return .merged
        case .discarded: return .discarded
        // A session with no event but Unsettles never started.
        case nil: return events.recorded.contains(session.id) ? .history : .failedToStart
        }
    }

    /// Deletes a saved session for good (ADR-0044). Its files go first: a worktree Agenthesia created, under
    /// ADR-0032's checks, or the folder of a session without a project, to the Trash. When that fails nothing is
    /// deleted. Then its record and events go in one transaction. A live session is refused.
    public func delete(_ session: SessionRecord, confirmed: DeleteSummary? = nil) async throws {
        let id = session.id
        guard owner(of: id) == nil, !owners.contains(where: { $0.sessionID == id && $0.isStarting }) else {
            throw DeleteError.live
        }
        guard !isDiscarding(id), !isMerging(id), !pushingIDs.contains(id), !deletingIDs.contains(id) else {
            throw DeleteError.busy
        }
        deletingIDs.insert(id)
        defer { deletingIDs.remove(id) }
        if let confirmed, try await deleteSummary(session) != confirmed { throw DeleteError.changed }
        let images = try projectImages(for: id)
        if let project = try await library.project(id: session.projectID) {
            if let folder = scratchFolder(of: session, project: project) {
                if FileManager.default.fileExists(atPath: folder.path) { try trash(folder) }
            } else if let worktree = worktree(of: session, project: project) {
                let outcome = try await library.worktreeOutcomes()[id]
                let exists = FileManager.default.fileExists(atPath: worktree.directory.path)
                // Skip an already removed worktree or a missing project with no worktree left.
                if exists || (outcome == nil && FileManager.default.fileExists(atPath: project.rootPath)) {
                    try await SessionWorkspace.remove(worktree)
                }
            }
        }
        if let images { try trash(images) }
        for owner in owners where owner.sessionID == id { await end(owner) }
        try await library.store().deleteSession(id)
        logs[id] = nil
        deletedIDs.insert(id)
    }

    /// A project session never writes clipboard data to the user's checkout or its worktree. Only this
    /// dedicated scratch child belongs to us, regardless of which files its history links to.
    static func imageFolder(for id: UUID, in root: URL) -> URL {
        root.appending(component: "attachments-\(id)", directoryHint: .isDirectory)
    }

    package func projectImages(for id: UUID) throws -> URL? {
        let folder = Self.imageFolder(for: id, in: scratchRoot)
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.st_mode & S_IFMT == S_IFDIR ? folder : nil
    }

    package func imageFolder(for session: SessionRecord, withoutProject: Bool) -> URL {
        if withoutProject, let folder = scratchFolder(of: session) { return folder }
        return Self.imageFolder(for: session.id, in: scratchRoot)
    }

    /// The folder of a session without a project, only when it lies directly in the scratch root: a stored path
    /// anywhere else is never touched (ADR-0048).
    func scratchFolder(of session: SessionRecord, project: ProjectRecord) -> URL? {
        project.isScratch(scratchPath: scratchPath) ? scratchFolder(of: session) : nil
    }

    private func scratchFolder(of session: SessionRecord) -> URL? {
        let folder = URL(filePath: session.workingDirectory, directoryHint: .isDirectory)
        guard folder.deletingLastPathComponent().path == scratchPath,
            !folder.pathComponents.contains(where: { $0 == "." || $0 == ".." })
        else { return nil }
        return folder
    }

    /// Regular files below `folder`, without following symbolic links.
    static func fileCount(in folder: URL) -> Int {
        guard
            let files = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: []
            )
        else { return 0 }
        return files.reduce(0) { count, item in
            let isFile = (item as? URL).flatMap { try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile }
            return count + (isFile == true ? 1 : 0)
        }
    }
}

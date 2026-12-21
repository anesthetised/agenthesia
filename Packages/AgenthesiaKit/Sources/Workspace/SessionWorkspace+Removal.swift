public import Foundation

extension SessionWorkspace {
    public static let defaultWorktreesRoot = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".agenthesia/worktrees")

    /// A worktree Agenthesia created for one session. Only these are ever removed (ADR-0032).
    public struct Worktree: Equatable, Sendable {
        /// The checkout the worktree belongs to; Git runs here.
        public let projectDirectory: URL
        public let directory: URL
        public let branch: String
        /// The session's working folder inside this worktree, nil at the repository root.
        public let subdirectory: String?

        /// Nil unless `workingDirectory` is `<worktreesRoot>/<project directory name>/<session id>` or inside it,
        /// as `prepare` creates it, and `branch` is this session's (`isSessionBranch`). Non-Git sessions and sessions
        /// in the user's own checkout never match. A session without a stored `branch` has the legacy name.
        public init?(
            projectDirectory: URL,
            workingDirectory: URL,
            sessionID: UUID,
            branch: String?,
            worktreesRoot: URL = defaultWorktreesRoot
        ) {
            let branch = branch ?? legacyBranchName(for: sessionID)
            let slug = sessionID.uuidString.lowercased()
            let projectDirectory = projectDirectory.standardizedFileURL
            let expected = worktreesRoot.appending(path: projectDirectory.lastPathComponent).appending(path: slug)
                .resolvingSymlinksInPath().standardizedFileURL
            // The stored path was resolved at creation; resolving it again could follow a link planted since.
            let working = workingDirectory.standardizedFileURL.path
            guard projectDirectory.path != "/", !expected.path.hasPrefix(projectDirectory.path + "/"),
                working == expected.path || working.hasPrefix(expected.path + "/"),
                isSessionBranch(branch, of: sessionID)
            else { return nil }
            self.projectDirectory = projectDirectory
            directory = expected
            subdirectory = working == expected.path ? nil : String(working.dropFirst(expected.path.count + 1))
            self.branch = branch
        }
    }

    /// What discarding would lose: uncommitted paths (untracked included) and commits on the session branch
    /// since `baseRevision`. A directory deleted by hand has no uncommitted paths.
    public static func discardSummary(
        of worktree: Worktree,
        baseRevision: String?
    ) async throws -> (uncommittedFiles: Int, commits: Int) {
        try await blocking {
            var uncommitted = 0
            if FileManager.default.fileExists(atPath: worktree.directory.path) {
                let status: Data = try gitOutput(
                    ["status", "--porcelain=v1", "-z", "--untracked-files=all"],
                    in: worktree.directory
                )
                var fields = status.split(separator: 0).makeIterator()
                while let field = fields.next() {
                    uncommitted += 1
                    // A rename or copy is followed by its source path.
                    if field.prefix(2).contains(where: { $0 == UInt8(ascii: "R") || $0 == UInt8(ascii: "C") }) {
                        _ = fields.next()
                    }
                }
            }
            var commits = 0
            if let baseRevision, hasBranch(worktree) {
                commits =
                    Int(
                        try git(
                            ["rev-list", "--count", "\(baseRevision)..refs/heads/\(worktree.branch)"],
                            in: worktree.projectDirectory
                        )
                    ) ?? 0
            }
            return (uncommitted, commits)
        }
    }

    /// Removes the worktree and its branch; idempotent, so a failed attempt can be retried. A directory deleted
    /// by hand is pruned. An existing directory must be a listed worktree on this session's branch.
    /// Only explicit discard may force removal. After Merge, preserve new files and commits.
    public static func remove(_ worktree: Worktree, afterMerging tip: String? = nil) async throws {
        try await blocking {
            let project = worktree.projectDirectory
            func checkTip() throws {
                if let tip, try git(["rev-parse", "--verify", "refs/heads/\(worktree.branch)"], in: project) != tip {
                    throw WorkspaceError(message: "The session branch changed after merging. It was kept.")
                }
            }
            if FileManager.default.fileExists(atPath: worktree.directory.path) {
                guard try isRegistered(worktree) else {
                    throw WorkspaceError(
                        message:
                            "“\(worktree.directory.path)” is not a worktree of “\(project.path)”; it was left in place."
                    )
                }
                // Refuse detached HEAD and any failure to verify the branch, as well as another named branch.
                guard
                    (try? git(["symbolic-ref", "--quiet", "HEAD"], in: worktree.directory))
                        == "refs/heads/\(worktree.branch)"
                else {
                    throw WorkspaceError(
                        message: "The worktree is no longer on “\(worktree.branch)”. It was left in place."
                    )
                }
                try checkTip()
                let flags = tip == nil ? ["--force"] : []
                try git(["worktree", "remove"] + flags + [worktree.directory.path], in: project)
            } else {
                try git(["worktree", "prune"], in: project)
            }
            if hasBranch(worktree) {
                try checkTip()
                try git(["branch", "-D", worktree.branch], in: project)
            }
        }
    }

    /// Removes the worktree and branch of a session that never started, only while nothing was done in them: no
    /// uncommitted or untracked paths and no commits since `baseRevision`. Otherwise both stay, and so does the
    /// worktree when the branch has commits. Returns whether they were removed.
    @discardableResult public static func removeUntouched(
        _ worktree: Worktree,
        baseRevision: String
    ) async throws -> Bool {
        let lost = try await discardSummary(of: worktree, baseRevision: baseRevision)
        guard lost.uncommittedFiles == 0, lost.commits == 0 else { return false }
        try await remove(worktree)
        return true
    }

    /// Whether the project lists the worktree's directory among its worktrees.
    static func isRegistered(_ worktree: Worktree) throws -> Bool {
        let listed: Data = try gitOutput(["worktree", "list", "--porcelain", "-z"], in: worktree.projectDirectory)
        return listed.split(separator: 0).contains { field in
            let line = String(decoding: field, as: UTF8.self)
            return line.hasPrefix("worktree ")
                && URL(filePath: String(line.dropFirst("worktree ".count))).resolvingSymlinksInPath()
                    .standardizedFileURL.path == worktree.directory.path
        }
    }

    /// Removing the checkout by hand can leave the branch behind.
    package static func hasRemainingBranch(_ worktree: Worktree) async throws -> Bool {
        try await blocking { hasBranch(worktree) }
    }

    static func hasBranch(_ worktree: Worktree) -> Bool {
        (try? git(["rev-parse", "--verify", "--quiet", "refs/heads/\(worktree.branch)"], in: worktree.projectDirectory))
            != nil
    }

    static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }
}

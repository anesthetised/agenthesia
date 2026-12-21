import Foundation

extension SessionWorkspace {
    /// Why a session cannot be merged now. Finding one writes nothing (ADR-0032).
    public enum MergeBlocker: Equatable, Sendable {
        case noBaseBranch
        case baseBranchMissing(String)
        /// The session started from a commit the local base branch does not contain yet, such as its fetched
        /// upstream (ADR-0047). A squash from the older merge base would bring the upstream's commits in twice.
        case baseBranchBehind(base: String, upstream: String?)
        case checkoutOnOtherBranch(base: String, current: String?)
        case checkoutHasChanges
        case worktreeUnavailable
        case unresolvedConflicts
        case nothingToMerge
        /// A merge, cherry-pick, revert or rebase is in progress in the project checkout.
        case checkoutOperationInProgress

        public var explanation: String {
            switch self {
            case .noBaseBranch:
                "The session started from a detached HEAD or before Agenthesia recorded branches, so it has no branch "
                    + "to merge into. It can only be discarded."
            case .baseBranchMissing(let base): "The base branch “\(base)” no longer exists."
            case .baseBranchBehind(let base, let upstream?):
                "The session started from a newer \(upstream) than “\(base)” contains. Pull \(upstream) into "
                    + "“\(base)” first, then merge."
            case .baseBranchBehind(let base, nil):
                "The session started from a commit that “\(base)” does not contain. Update “\(base)” first, then merge."
            case .checkoutOnOtherBranch(let base, let current):
                "The project checkout is on \(current.map { "“\($0)”" } ?? "a detached HEAD"), not “\(base)”. "
                    + "Switch it to “\(base)” to merge."
            case .checkoutHasChanges:
                "The project checkout has uncommitted changes to tracked files. Commit or stash them to merge."
            case .worktreeUnavailable: "The session worktree is missing or no longer on its branch."
            case .unresolvedConflicts:
                "The session worktree has unresolved conflicts. Ask the agent to resolve them before merging."
            case .nothingToMerge: "The session has no changes to merge."
            case .checkoutOperationInProgress:
                "A merge, cherry-pick, revert or rebase is in progress in the project checkout. Finish or abort it "
                    + "to merge."
            }
        }
    }

    public enum MergeCheck: Equatable, Sendable {
        /// Files changed from the merge base, uncommitted and untracked ones included, and the session's commits.
        case ready(files: Int, commits: Int, paths: [String])
        case blocked(MergeBlocker)
    }

    public enum MergeFailure: Error, Equatable {
        case blocked(MergeBlocker)
        /// The squash conflicted and the checkout was restored. Paths are relative to the project root.
        case conflicts([String])
        /// Git refused the squash or the final commit, for example in a hook; the checkout was restored.
        case failed(String)
        /// Restoring the checkout with `git reset --merge` failed as well; Git's output of both.
        case notRestored(String)
    }

    /// What blocks merging the session into `baseBranch`, or what the merge would bring. Read-only. `baseRevision`
    /// is where the session started; nil for legacy sessions.
    public static func mergeCheck(
        of worktree: Worktree,
        into baseBranch: String?,
        baseRevision: String? = nil
    ) async throws -> MergeCheck {
        guard let baseBranch else { return .blocked(.noBaseBranch) }
        return try await blocking { try check(worktree, baseBranch, baseRevision) }
    }

    /// Squash-merges the session branch with its uncommitted work into `baseBranch` in the project checkout and
    /// returns the new commit (ADR-0032). `environment` is used for the commits, so the user's hooks and signing
    /// find their tools. Any failure after the squash restores the checkout with `git reset --merge`.
    public static func merge(
        _ worktree: Worktree,
        into baseBranch: String?,
        baseRevision: String? = nil,
        message: String,
        environment: [String: String]? = nil,
        expectedPaths: [String]? = nil
    ) async throws -> String {
        try await mergeWithTip(
            worktree,
            into: baseBranch,
            baseRevision: baseRevision,
            message: message,
            environment: environment,
            expectedPaths: expectedPaths
        ).commit
    }

    /// The tip identifies the branch state that can safely be cleaned up after recording and pushing.
    package static func mergeWithTip(
        _ worktree: Worktree,
        into baseBranch: String?,
        baseRevision: String? = nil,
        message: String,
        environment: [String: String]? = nil,
        expectedPaths: [String]? = nil
    ) async throws -> (commit: String, tip: String) {
        guard let baseBranch else { throw MergeFailure.blocked(.noBaseBranch) }
        return try await blocking {
            switch try check(worktree, baseBranch, baseRevision) {
            case .blocked(let blocker): throw MergeFailure.blocked(blocker)
            case .ready(_, _, let paths):
                if let expectedPaths, paths != expectedPaths {
                    throw MergeFailure.failed("The file list changed. Reopen Merge to review it before merging.")
                }
            }
            let project = worktree.projectDirectory
            // Written before anything changes, so a failed write cannot strand a squash in the checkout.
            let file = FileManager.default.temporaryDirectory.appending(path: "agenthesia-merge-\(UUID().uuidString)")
            try message.write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            if !(try git(["status", "--porcelain", "--untracked-files=all"], in: worktree.directory)).isEmpty {
                try git(["add", "-A"], in: worktree.directory)
                // Squashed away below, so it runs no hooks at all (`--no-verify` would still run
                // prepare-commit-msg and post-commit) and is not signed.
                try git(
                    [
                        "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "--quiet",
                        "--no-verify", "-m", "Uncommitted session changes",
                    ],
                    in: worktree.directory,
                    environment: environment
                )
            }
            // The worktree can change during staging. Check the resulting immutable commit and squash that SHA.
            let tip = try git(["rev-parse", "--verify", "refs/heads/\(worktree.branch)"], in: project)
            if let expectedPaths {
                try validateMergePaths(of: tip, into: baseBranch, expected: expectedPaths, in: project)
            }
            do {
                try git(["merge", "--squash", "--quiet", tip], in: project, environment: environment)
            } catch let error as WorkspaceError {
                let unmerged =
                    (try? gitOutput(["diff", "--name-only", "--diff-filter=U", "-z"], in: project)) ?? Data()
                try restore(project, after: error.message)
                let conflicts = unmerged.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                throw conflicts.isEmpty ? MergeFailure.failed(error.message) : .conflicts(conflicts)
            }
            // The base can rename a session file outside the confirmed folder. Verify Git's actual
            // destination paths before committing. A change already present on the base may disappear.
            if let expectedPaths {
                do {
                    let staged = try gitOutput(
                        ["diff", "--cached", "--name-only", "--no-renames", "-z"],
                        in: project
                    )
                    let actual = try staged.split(separator: 0).map(reviewPath)
                    guard Set(actual).isSubset(of: expectedPaths) else {
                        throw MergeFailure.failed(
                            "Git redirected a change to another path. Resolve the rename before merging."
                        )
                    }
                } catch {
                    try restore(project, after: error.localizedDescription)
                    throw error
                }
            }
            // The session's changes may already be on the base branch.
            if (try? git(["diff", "--cached", "--quiet"], in: project)) != nil {
                try restore(project, after: "Nothing to merge.")
                throw MergeFailure.blocked(.nothingToMerge)
            }
            do {
                try git(["commit", "--quiet", "-F", file.path], in: project, environment: environment)
            } catch let error as WorkspaceError {
                try restore(project, after: error.message)
                throw MergeFailure.failed(error.message)
            }
            return (try git(["rev-parse", "HEAD"], in: project), tip)
        }
    }

    /// `git reset --merge` after a failed squash; if that fails too, the checkout is reported as not restored.
    private static func restore(_ project: URL, after failure: String) throws {
        do { try git(["reset", "--merge"], in: project) } catch let error as WorkspaceError {
            throw MergeFailure.notRestored("\(failure)\n\n\(error.message)")
        }
    }

    private static func check(_ worktree: Worktree, _ base: String, _ baseRevision: String?) throws -> MergeCheck {
        let project = worktree.projectDirectory
        let ref = "refs/heads/\(base)"
        let branch = "refs/heads/\(worktree.branch)"
        guard (try? git(["rev-parse", "--verify", "--quiet", "--end-of-options", ref], in: project)) != nil else {
            return .blocked(.baseBranchMissing(base))
        }
        if let baseRevision, !contains(ref, baseRevision, in: project) {
            return .blocked(.baseBranchBehind(base: base, upstream: upstream(of: base, in: project)?.name))
        }
        let current = try? git(["symbolic-ref", "--quiet", "HEAD"], in: project)
        guard current == ref else {
            let name = current.map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : $0 }
            return .blocked(.checkoutOnOtherBranch(base: base, current: name))
        }
        guard try git(["status", "--porcelain", "--untracked-files=no"], in: project).isEmpty else {
            return .blocked(.checkoutHasChanges)
        }
        // `git reset --merge` after a failure would silently abort the user's own operation.
        for state in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"] {
            let path = try git(["rev-parse", "--path-format=absolute", "--git-path", state], in: project)
            if FileManager.default.fileExists(atPath: path) { return .blocked(.checkoutOperationInProgress) }
        }
        guard FileManager.default.fileExists(atPath: worktree.directory.path), try isRegistered(worktree),
            (try? git(["symbolic-ref", "--quiet", "HEAD"], in: worktree.directory)) == branch
        else { return .blocked(.worktreeUnavailable) }
        guard try git(["diff", "--name-only", "--diff-filter=U"], in: worktree.directory).isEmpty else {
            return .blocked(.unresolvedConflicts)
        }
        let mergeBase = try git(["merge-base", ref, branch], in: project)
        let changes = try reviewChanges(in: worktree.directory, revision: mergeBase)
        guard !changes.isEmpty else { return .blocked(.nothingToMerge) }
        let paths = Array(Set(changes.map(\.path) + changes.compactMap(\.previousPath))).sorted()
        let commits = Int(try git(["rev-list", "--count", "\(ref)..\(branch)"], in: project)) ?? 0
        return .ready(files: changes.count, commits: commits, paths: paths)
    }

    static func validateMergePaths(of commit: String, into base: String, expected: [String], in project: URL) throws {
        let mergeBase = try git(["merge-base", "refs/heads/\(base)", commit], in: project)
        // Without rename detection both endpoints are included, as in the sheet's path set.
        let output = try gitOutput(["diff", "--name-only", "--no-renames", "-z", mergeBase, commit], in: project)
        let actual = try output.split(separator: 0).map(reviewPath).sorted()
        guard actual == expected else {
            throw MergeFailure.failed("The file list changed. Reopen Merge to review it before merging.")
        }
    }

    /// Whether `ref` contains `revision`; false for an unknown revision too. Blocks the calling thread.
    static func contains(_ ref: String, _ revision: String, in directory: URL) -> Bool {
        (try? git(["merge-base", "--is-ancestor", "--end-of-options", revision, ref], in: directory)) != nil
    }
}

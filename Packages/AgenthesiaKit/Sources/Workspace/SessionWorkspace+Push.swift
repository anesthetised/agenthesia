public import Foundation

extension SessionWorkspace {
    /// The remote a merge can push `baseBranch` to (ADR-0045): its upstream's, nil when it tracks nothing or a local
    /// branch.
    public static func pushRemote(of baseBranch: String, in project: URL) async -> String? {
        await remoteUpstream(of: baseBranch, in: project)?.remote
    }

    /// A branch's upstream on a remote, nil when it tracks nothing or a local branch.
    public struct RemoteBranch: Equatable, Sendable {
        public let remote: String
        /// The branch's name on the remote, e.g. `main`.
        public let branch: String
        /// The short name shown to the user, e.g. `origin/main`.
        public let name: String
    }

    public static func remoteUpstream(of branch: String, in directory: URL) async -> RemoteBranch? {
        try? await blocking {
            guard let upstream = upstream(of: branch, in: directory), upstream.remote != "." else { return nil }
            let prefix = "refs/heads/"
            let name =
                upstream.remoteBranch.hasPrefix(prefix)
                ? String(upstream.remoteBranch.dropFirst(prefix.count)) : upstream.remoteBranch
            return RemoteBranch(remote: upstream.remote, branch: name, name: upstream.name)
        }
    }

    /// Pushes `baseBranch` to the branch its upstream names (ADR-0045). It never pulls, rebases or forces, so a
    /// remote that moved rejects it. Credentials cannot be asked for, and after `timeout` the push is stopped.
    /// Throws with Git's output.
    public static func push(
        _ baseBranch: String,
        in project: URL,
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(120)
    ) async throws {
        try await blocking {
            guard let upstream = upstream(of: baseBranch, in: project), upstream.remote != "." else {
                throw WorkspaceError(message: "“\(baseBranch)” has no upstream on a remote, so nothing was pushed.")
            }
            try runPush(
                ["push", upstream.remote, "refs/heads/\(baseBranch):\(upstream.remoteBranch)"],
                in: project,
                environment: environment,
                timeout: timeout
            )
        }
    }

    /// The message of the commit that takes a session's uncommitted changes along to the remote (ADR-0045).
    public static let uncommittedChangesMessage = "Agenthesia: uncommitted changes before push"

    /// Commits the worktree's uncommitted changes on the session branch, if it has any, without running hooks;
    /// whether it committed. Reviewers see this commit, so its message says what it is (ADR-0045).
    @discardableResult public static func commitUncommittedChanges(
        in worktree: URL,
        environment: [String: String]? = nil
    ) async throws -> Bool {
        try await blocking {
            guard !(try git(["status", "--porcelain", "--untracked-files=all"], in: worktree)).isEmpty else {
                return false
            }
            try git(["add", "-A"], in: worktree)
            try git(
                ["commit", "--quiet", "--no-verify", "-m", uncommittedChangesMessage],
                in: worktree,
                environment: environment
            )
            return true
        }
    }

    /// `git push -u <remote> <branch>` of a session branch (ADR-0045), like the base branch's push: never forced,
    /// without prompts, stopped after `timeout`. Throws with Git's output.
    public static func pushBranch(
        _ branch: String,
        to remote: String,
        in worktree: URL,
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(120)
    ) async throws {
        try await blocking {
            try runPush(["push", "-u", remote, branch], in: worktree, environment: environment, timeout: timeout)
        }
    }

    /// A nested worktree publishes history, including changes reverted by a later commit. Only the
    /// immutable tip checked after staging may be sent to the remote.
    package struct Publication: Sendable {
        package let outsidePaths: [String]
        package let remote: String
        package let remoteBranch: String
        let upstreamTip: String
        let tip: String
    }

    /// Compare Create to the base branch's upstream and later pushes to the session branch's own upstream.
    package static func publication(
        of worktree: Worktree,
        baseBranch: String?,
        includeUncommitted: Bool
    ) async throws -> Publication {
        try await blocking {
            let directory = worktree.directory
            let branch = baseBranch ?? worktree.branch
            let ref = "refs/heads/\(worktree.branch)"
            guard let folder = worktree.subdirectory, try isRegistered(worktree),
                try git(["symbolic-ref", "--quiet", "HEAD"], in: directory) == ref
            else { throw WorkspaceError(message: MergeBlocker.worktreeUnavailable.explanation) }
            guard let upstream = upstream(of: branch, in: directory), upstream.remote != ".",
                upstream.remoteBranch.hasPrefix("refs/heads/")
            else { throw WorkspaceError(message: "“\(branch)” has no upstream on a remote.") }
            guard baseBranch != nil || upstream.remoteBranch.utf8.elementsEqual(ref.utf8) else {
                throw WorkspaceError(
                    message:
                        "The upstream of “\(branch)” no longer matches the pull request branch. Check its tracking settings."
                )
            }
            let start = try git(["rev-parse", "--verify", upstream.ref], in: directory)
            let tip = try git(["rev-parse", "--verify", ref], in: directory)
            let base = try git(["merge-base", start, tip], in: directory)
            // Without rename detection both endpoints are listed. Keep the Git bytes distinct even for
            // canonically equivalent names.
            let options = ["--name-only", "--no-renames", "--ignore-submodules=none", "-z"]
            let diff = try gitOutput(
                ["diff"] + options + [base] + (includeUncommitted ? [] : [tip]) + ["--"],
                in: directory
            )
            var paths = Set(diff.split(separator: 0))
            if includeUncommitted {
                let new = try gitOutput(["ls-files", "--others", "--exclude-standard", "-z"], in: directory)
                paths.formUnion(new.split(separator: 0))
            }
            if baseBranch != nil, paths.isEmpty {
                throw WorkspaceError(message: "The session has no changes for a pull request.")
            }
            let history = try gitOutput(
                ["log", "--format=", "--diff-merges=first-parent"] + options + ["\(start)..\(tip)", "--"],
                in: directory
            )
            paths.formUnion(history.split(separator: 0))
            let prefix = (folder + "/").utf8
            let outside = try paths.filter { !$0.starts(with: prefix) }.map(reviewPath)
            return Publication(
                outsidePaths: outside.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) },
                remote: upstream.remote,
                remoteBranch: String(upstream.remoteBranch.dropFirst("refs/heads/".count)),
                upstreamTip: start,
                tip: tip
            )
        }
    }

    package static func push(
        _ publication: Publication,
        from worktree: Worktree,
        environment: [String: String]
    ) async throws {
        try await blocking {
            // A remote rewind can turn an apparently inside-only push into a fast-forward containing
            // outside files. Verify the advertised ref without changing the user's tracking refs.
            let remote = publication.remote
            let directory = worktree.directory
            let destination = try git(
                ["remote", "get-url", "--push", "--all", remote],
                in: directory,
                environment: environment
            )
            guard !destination.isEmpty, !destination.contains("\n") else {
                throw WorkspaceError(message: "Choose a single push destination for “\(remote)” before publishing.")
            }
            let source = try git(["remote", "get-url", remote], in: directory, environment: environment)
            let ref = "refs/heads/\(publication.remoteBranch)"
            var values = environment
            values["GIT_TERMINAL_PROMPT"] = "0"
            let query = gitProcess(
                ["ls-remote", "--refs", "--", source == destination ? remote : destination, ref],
                in: directory,
                environment: values
            )
            let refs = try run(query, timeout: .seconds(30), stopped: "Checking the remote branch timed out.")
            guard refs.split(separator: "\n").contains("\(publication.upstreamTip)\t\(ref)") else {
                throw WorkspaceError(
                    message: "The remote branch changed. Fetch “\(remote)” and review the changes again."
                )
            }
            try runPush(
                ["push", "--no-follow-tags", remote, "\(publication.tip):refs/heads/\(worktree.branch)"],
                in: worktree.directory,
                environment: environment,
                timeout: .seconds(120)
            )
        }
    }

    /// A SHA refspec gives `push -u` no local branch to configure. The push already succeeded, so
    /// a failure here has the same recovery as a failure to create the pull request.
    package static func trackPublishedBranch(_ worktree: Worktree, on remote: String) async throws {
        try await git(
            ["branch", "--set-upstream-to=refs/remotes/\(remote)/\(worktree.branch)", worktree.branch],
            in: worktree.directory
        )
    }

    /// The worktree has uncommitted changes or commits its branch's upstream does not have; false without an
    /// upstream.
    public static func hasUnpushedWork(in worktree: URL) async -> Bool {
        (try? await blocking {
            guard try git(["status", "--porcelain", "--untracked-files=all"], in: worktree).isEmpty else {
                return true
            }
            return (Int(try git(["rev-list", "--count", "@{upstream}..HEAD"], in: worktree)) ?? 0) > 0
        }) ?? false
    }

    /// Blocks the calling thread.
    private static func runPush(
        _ arguments: [String],
        in directory: URL,
        environment: [String: String]?,
        timeout: Duration
    ) throws {
        var environment = environment ?? ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        let process = gitProcess(arguments, in: directory, environment: environment)
        try run(process, timeout: timeout, stopped: "The push did not finish in time and was stopped.")
    }

    /// Runs `process` with its output in a file, stopped after `timeout`, and returns the output; throws with it
    /// when the process fails or is stopped. Blocks the calling thread.
    @discardableResult static func run(_ process: Process, timeout: Duration, stopped: String) throws -> String {
        // A file, not a pipe: an ssh child that outlives Git could hold a pipe open.
        let outputURL = FileManager.default.temporaryDirectory.appending(path: "agenthesia-push-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw WorkspaceError(message: "Git: cannot create a temporary file.")
        }
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        process.standardOutput = output
        process.standardError = output
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let finished = exited.wait(timeout: .now() + timeout / .seconds(1)) == .success
        if !finished {
            process.terminate()
            exited.wait()
        }
        let text = String(decoding: (try? Data(contentsOf: outputURL)) ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard finished else { throw WorkspaceError(message: "\(stopped)\n\n\(text)") }
        guard process.terminationStatus == 0 else { throw WorkspaceError(message: text) }
        return text
    }
}

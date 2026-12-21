public import Foundation
public import Persistence
import Workspace

/// Pull requests from a session's branch with the GitHub CLI (ADR-0045). The session stays live: its worktree,
/// branch and agent remain, and Push sends later work to the same pull request.
extension SessionManager {
    /// Where a session's pull request goes.
    public struct PullRequestTarget: Equatable, Sendable {
        /// The remote of the base branch's upstream; the session branch is pushed there.
        public let remote: String
        /// The base branch's name on the remote.
        public let base: String
        public let branch: String
    }

    public struct PublishCheck: Equatable, Sendable {
        public let subdirectory: String?
        public let outsidePaths: [String]
        /// The session branch and the upstream compared by Git. A changed destination needs a fresh check.
        fileprivate var upstream: PullRequestTarget?
        fileprivate var creating = false

        public init(subdirectory: String?, outsidePaths: [String]) {
            self.subdirectory = subdirectory
            self.outsidePaths = outsidePaths
        }
    }

    /// The steps of Create, in order.
    public enum PullRequestStep: Int, CaseIterable, Comparable, Sendable {
        case committing, pushing, creating

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct PullRequestError: LocalizedError, Equatable {
        public enum Failure: Equatable, Sendable {
            case busy
            case outsidePathsChanged
            /// The step that failed, with Git's or `gh`'s output.
            case step(PullRequestStep, output: String)
            /// `gh` opened the pull request, but history could not record it.
            case notRecorded(PullRequest, reason: String)
        }

        public let failure: Failure

        public var errorDescription: String? {
            switch failure {
            case .outsidePathsChanged:
                "The files outside the session folder changed. Review the list again before pushing."
            case .busy:
                "The session is working, starting, or being merged, discarded or pushed. Try again once it is idle, "
                    + "with no queued prompts waiting to be sent."
            case .step(.committing, let output): "The uncommitted changes could not be committed.\n\n\(output)"
            case .step(.pushing, let output): "The branch could not be pushed.\n\n\(output)"
            case .step(.creating, let output):
                "The branch is pushed, but the pull request was not created.\n\n\(output)"
            case .notRecorded(let pullRequest, let reason):
                "Pull request #\(pullRequest.number) was opened at \(pullRequest.url.absoluteString), but history "
                    + "could not record it. \(reason)"
            }
        }
    }

    /// Where the session's pull request would go, or nil when Open Pull Request… is hidden: the session has no
    /// worktree of its own or it already ended, its base branch tracks no remote branch, or `gh` is missing or
    /// signed out. A positive `gh` answer is kept for the rest of the launch.
    public func pullRequestTarget(_ session: SessionRecord) async -> PullRequestTarget? {
        guard let base = session.baseBranch, let (worktree, outcome) = try? await removableWorktree(session),
            outcome == nil,
            let upstream = await SessionWorkspace.remoteUpstream(of: base, in: worktree.projectDirectory)
        else { return nil }
        if !gitHubCLISignedIn {
            let values = await (environment ?? LiveSession.shellEnvironment)().values
            gitHubCLISignedIn = await SessionWorkspace.gitHubCLIIsSignedIn(environment: values)
            guard gitHubCLISignedIn else { return nil }
        }
        return PullRequestTarget(remote: upstream.remote, base: upstream.branch, branch: worktree.branch)
    }

    /// The session's worktree has work its pushed branch does not have yet.
    public func hasUnpushedWork(_ session: SessionRecord) async -> Bool {
        guard let (worktree, outcome) = try? await removableWorktree(session), outcome == nil else { return false }
        return await SessionWorkspace.hasUnpushedWork(in: worktree.directory)
    }

    /// What Create (with a target) or Push (without one) will send outside the selected folder.
    public func publishCheck(
        _ session: SessionRecord,
        to target: PullRequestTarget? = nil
    ) async throws -> PublishCheck {
        guard canBeginMerge(session.id) else { throw PullRequestError(failure: .busy) }
        let (worktree, outcome) = try await removableWorktree(session)
        guard outcome == nil else { throw DiscardError.alreadyRemoved }
        guard worktree.subdirectory != nil else { return PublishCheck(subdirectory: nil, outsidePaths: []) }
        return try await publication(of: worktree, session: session, to: target, includeUncommitted: true).check
    }

    /// Commits the uncommitted changes on the session branch, pushes it without forcing and opens
    /// the pull request with `gh`, then records it in the session's log. `onStep` is told each step as it starts.
    /// Throws the first failure; a failure after the push leaves the branch pushed.
    @discardableResult public func openPullRequest(
        _ session: SessionRecord,
        to target: PullRequestTarget,
        title: String,
        body: String,
        confirmed: PublishCheck? = nil,
        onStep: (PullRequestStep) -> Void = { _ in }
    ) async throws -> PullRequest {
        let id = session.id
        let (worktree, values) = try await beginPush(session)
        defer { pushingIDs.remove(id) }
        try await commitAndPush(
            worktree,
            session: session,
            to: target,
            confirmed: confirmed,
            environment: values,
            onStep: onStep
        )
        onStep(.creating)
        let created: (url: URL, number: Int)
        do {
            if worktree.subdirectory != nil {
                try await SessionWorkspace.trackPublishedBranch(worktree, on: target.remote)
            }
            created = try await SessionWorkspace.createPullRequest(
                base: target.base,
                head: target.branch,
                title: title,
                body: body,
                in: worktree.directory,
                environment: values
            )
        } catch {
            throw PullRequestError(failure: .step(.creating, output: error.localizedDescription))
        }
        let pullRequest = PullRequest(url: created.url, number: created.number)
        do {
            try await append([pullRequest.storedEvent()], to: id)
        } catch {
            throw PullRequestError(failure: .notRecorded(pullRequest, reason: error.localizedDescription))
        }
        return pullRequest
    }

    /// Push beside the pull request: commits the uncommitted changes and pushes the session branch to its upstream
    /// again, never forcing, so a branch rewritten on the remote fails with Git's message.
    public func push(
        _ session: SessionRecord,
        confirmed: PublishCheck? = nil,
        onStep: (PullRequestStep) -> Void = { _ in }
    ) async throws {
        let (worktree, values) = try await beginPush(session)
        defer { pushingIDs.remove(session.id) }
        try await commitAndPush(
            worktree,
            session: session,
            to: nil,
            confirmed: confirmed,
            environment: values,
            onStep: onStep
        )
    }

    /// Refuses a busy session, marks it pushing and returns its worktree and the login shell's environment.
    private func beginPush(_ session: SessionRecord) async throws -> (SessionWorkspace.Worktree, [String: String]) {
        guard canBeginMerge(session.id) else { throw PullRequestError(failure: .busy) }
        pushingIDs.insert(session.id)
        do {
            let (worktree, outcome) = try await removableWorktree(session)
            guard outcome == nil else { throw DiscardError.alreadyRemoved }
            return (worktree, await (environment ?? LiveSession.shellEnvironment)().values)
        } catch {
            pushingIDs.remove(session.id)
            throw error
        }
    }

    private func publication(
        of worktree: SessionWorkspace.Worktree,
        session: SessionRecord,
        to target: PullRequestTarget?,
        includeUncommitted: Bool
    ) async throws -> (check: PublishCheck, publication: SessionWorkspace.Publication) {
        let publication = try await SessionWorkspace.publication(
            of: worktree,
            baseBranch: target == nil ? nil : session.baseBranch,
            includeUncommitted: includeUncommitted
        )
        let upstream = PullRequestTarget(
            remote: publication.remote,
            base: publication.remoteBranch,
            branch: worktree.branch
        )
        if let target, session.baseBranch == nil || upstream != target || target.base == target.branch {
            throw PullRequestError(failure: .step(.pushing, output: "The pull request target changed. Try again."))
        }
        var check = PublishCheck(subdirectory: worktree.subdirectory, outsidePaths: publication.outsidePaths)
        check.upstream = upstream
        check.creating = target != nil
        return (check, publication)
    }

    private func commitAndPush(
        _ worktree: SessionWorkspace.Worktree,
        session: SessionRecord,
        to target: PullRequestTarget?,
        confirmed: PublishCheck?,
        environment: [String: String],
        onStep: (PullRequestStep) -> Void
    ) async throws {
        let changed = PullRequestError(failure: .outsidePathsChanged)
        guard confirmed?.subdirectory == worktree.subdirectory else { throw changed }
        func checked(includeUncommitted: Bool) async throws -> SessionWorkspace.Publication {
            let (current, result) = try await publication(
                of: worktree,
                session: session,
                to: target,
                includeUncommitted: includeUncommitted
            )
            guard let confirmed, confirmed.upstream == current.upstream, confirmed.creating == current.creating,
                confirmed.outsidePaths.elementsEqual(current.outsidePaths, by: { $0.utf8.elementsEqual($1.utf8) })
            else { throw changed }
            return result
        }
        let remote: String
        if worktree.subdirectory != nil {
            remote = try await checked(includeUncommitted: true).remote
        } else if let target {
            remote = target.remote
        } else if let upstream = await SessionWorkspace.remoteUpstream(of: worktree.branch, in: worktree.directory) {
            remote = upstream.remote
        } else {
            let message = "“\(worktree.branch)” has no upstream on a remote."
            throw PullRequestError(failure: .step(.pushing, output: message))
        }
        onStep(.committing)
        do {
            try await SessionWorkspace.commitUncommittedChanges(in: worktree.directory, environment: environment)
        } catch {
            throw PullRequestError(failure: .step(.committing, output: error.localizedDescription))
        }
        onStep(.pushing)
        do {
            if worktree.subdirectory != nil {
                let publication = try await checked(includeUncommitted: false)
                try await SessionWorkspace.push(
                    publication,
                    from: worktree,
                    creating: target != nil,
                    environment: environment
                )
            } else {
                try await SessionWorkspace.pushBranch(
                    worktree.branch,
                    to: remote,
                    in: worktree.directory,
                    environment: environment
                )
            }
        } catch let error as PullRequestError {
            throw error
        } catch {
            throw PullRequestError(failure: .step(.pushing, output: error.localizedDescription))
        }
    }
}

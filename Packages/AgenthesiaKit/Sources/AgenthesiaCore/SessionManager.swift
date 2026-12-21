public import ACP
public import Foundation
public import MCP
import Observation
public import Persistence
package import Workspace

/// The app's live sessions (ADR-0026). Windows select an owner; closing a window never ends a session.
@MainActor @Observable
public final class SessionManager {
    /// Owners in start order until End Session removes them; failed owners stay with their error.
    public private(set) var owners: [LiveSession] = []
    public let library: SessionLibrary
    /// What each window shows while it is key in the active app; those sessions need no notification.
    private var shown: [ObjectIdentifier: UUID] = [:]
    public var shownSessionIDs: Set<UUID> { Set(shown.values) }
    /// Sessions whose worktree is being discarded; Continue and a second discard wait for or refuse them.
    private var discarding: [UUID: Task<Void, any Error>] = [:]
    /// Sessions being merged into their base branch; turns, Continue and discard are refused, and quit waits.
    private var merging: [UUID: Task<String, any Error>] = [:]
    /// Sessions whose branch is being pushed for a pull request (ADR-0045); merge and discard wait for them.
    public internal(set) var pushingIDs: Set<UUID> = []
    /// `gh` was found signed in once; only a negative answer is asked again (ADR-0045).
    @ObservationIgnored var gitHubCLISignedIn = false
    /// Each session's log, shared by its live controller and the appends below, so one chain writes to it (#355).
    @ObservationIgnored var logs: [UUID: SessionLog] = [:]
    /// Saved sessions being deleted (ADR-0044); windows refresh history when one finishes.
    public internal(set) var deletingIDs: Set<UUID> = []
    /// Sessions settled by hand in this launch and not unsettled or continued since; a window counts them as settled
    /// before its next history load shows it, so that a session leaving `owners` never shows in the list (ADR-0050).
    public internal(set) var settledIDs: Set<UUID> = []
    /// Saved sessions deleted since launch; a window still showing one of them (an ended session it ran) leaves it.
    public internal(set) var deletedIDs: Set<UUID> = []
    // Test seam for moving a folder to the Trash; tests remove it instead of filling the user's Trash.
    @ObservationIgnored var trash: @Sendable (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
    // Test seam applied to new owners and merges; production uses the login-shell resolver.
    @ObservationIgnored var environment: (@Sendable () async -> (values: [String: String], diagnostic: String?))?
    // Test seam for a history write failing after the merge commit; production appends to the session's log.
    @ObservationIgnored var recordMerge: (@Sendable (WorktreeOutcome, UUID) async throws -> Void)?
    // Test seam for a failing `settledAt` write; production writes to the library.
    @ObservationIgnored var settledWrite: (@Sendable (Date?, UUID) async throws -> Void)?
    /// Keeps each agent's confirmed mode and model as the draft's hints (ADR-0040); nil keeps none.
    @ObservationIgnored public var catalog: AgentCatalog?
    /// The tokens the `agenthesia-mcp` helper presents to the app's socket (ADR-0049).
    @ObservationIgnored public let mcpTokens = MCPTokens()
    /// How agents reach the server; nil until the app's socket listens, and then sessions pass no server (ADR-0049).
    @ObservationIgnored public var mcp: MCPEndpoint?
    /// The tools of the agenthesia server, made for each connection's caller (ADR-0049).
    @ObservationIgnored public var mcpTools: [MCPToolFactory] = []
    // Test seam observing `turnEnded`.
    @ObservationIgnored var onTurnEnded: ((TurnEnd) -> Void)?
    private let worktreesRoot: URL
    let scratchRoot: URL
    /// The root of the project that sessions without a project belong to (ADR-0048), for `ProjectRecord.isScratch`.
    public let scratchPath: String

    /// `worktreesRoot` defaults to `~/.agenthesia/worktrees`, `scratchRoot` to `~/.agenthesia/scratch`.
    public init(library: SessionLibrary = .shared, worktreesRoot: URL? = nil, scratchRoot: URL? = nil) {
        self.library = library
        self.worktreesRoot = worktreesRoot ?? SessionWorkspace.defaultWorktreesRoot
        self.scratchRoot = scratchRoot ?? SessionWorkspace.defaultScratchRoot
        scratchPath = SessionWorkspace.scratchProjectPath(self.scratchRoot)
    }

    /// Adds an owner that starts in the background, applies `configHints` before its record exists and then
    /// submits `initialPrompt` (ADR-0040). A nil `directory` starts without a project (ADR-0048); `inProjectFolder`
    /// starts a Git project's session in `directory` itself (ADR-0043).
    public func start(
        directory: URL?,
        inProjectFolder: Bool = false,
        agent: AgentInstallRecord,
        worktreesRoot: URL? = nil,
        additionalDirectories: [URL] = [],
        initialPrompt: PromptDraft? = nil,
        configHints: [ACP.ConfigOption] = []
    ) -> LiveSession {
        add(
            .new(
                directory: directory,
                inProjectFolder: inProjectFolder,
                agent: agent,
                worktreesRoot: worktreesRoot ?? self.worktreesRoot,
                scratchRoot: scratchRoot,
                additionalDirectories: additionalDirectories,
                configHints: configHints
            ),
            initialPrompt: initialPrompt
        )
    }

    /// The owner that has the session live, or a new one that continues it once earlier owners of the
    /// session have closed, so one owner writes to its log at a time (ADR-0017). Nil while its worktree is
    /// being discarded, deleted or merged.
    @discardableResult public func resume(_ session: SessionRecord) -> LiveSession? {
        guard !isDiscarding(session.id), !isMerging(session.id), !deletingIDs.contains(session.id) else { return nil }
        if let live = owner(of: session.id) { return live }
        settledIDs.remove(session.id)
        let previous = owners.filter { $0.sessionID == session.id }
        owners.removeAll { $0.sessionID == session.id }
        return add(.saved(session), after: previous)
    }

    public func owner(of id: UUID) -> LiveSession? { owners.first { $0.isLive && $0.sessionID == id } }

    /// The label of a turn the user did not send (ADR-0049), naming a source session by its title and agent.
    // ponytail: only sessions open in this launch are named; a saved source reads `From another session` until
    // history keeps agent names at hand.
    public func originLabel(_ origin: QueuedPrompt.Origin) -> String? {
        guard case .session(let id, _, _) = origin, let source = owners.last(where: { $0.sessionID == id }) else {
            return origin.label(title: nil, agent: nil)
        }
        return origin.label(title: (source.controller?.session ?? source.resuming)?.title, agent: source.agentName)
    }

    /// Records the session a window shows in the key window of the active app, or `nil` once it does not.
    public func setShown(_ sessionID: UUID?, in window: AnyObject) {
        shown[ObjectIdentifier(window)] = sessionID
    }

    /// Stops the session's running turn and pauses its queue (ADR-0021). Stop goes through the manager, so that it can
    /// reach the session's children (#317).
    public func stop(_ owner: LiveSession) async {
        await owner.stop()
    }

    public var canStopAllAgents: Bool {
        owners.contains { $0.isLive && $0.controller?.runningTurnID != nil }
    }

    /// Stop All Agents (ADR-0051) also pauses idle sessions. Reserve every Stop on the main actor before
    /// yielding, so a slow cancellation cannot let another session drain its queue.
    public func stopAllAgents() async {
        guard canStopAllAgents else { return }
        await withTaskGroup(of: Void.self) { group in
            for owner in owners where owner.isLive {
                group.addImmediateTask { @MainActor in await owner.stop() }
            }
        }
    }

    /// Every live session reports here once for every turn, right after the turn's end is recorded (#356); delegation
    /// delivers results from here (#317).
    func turnEnded(_ end: TurnEnd) {
        onTurnEnded?(end)
    }

    /// Closes the owner and removes it; its session remains in saved history.
    public func end(_ owner: LiveSession) async {
        await owner.close()
        removeOwners([owner])
    }

    func removeOwners(_ removed: [LiveSession]) {
        owners.removeAll { owner in removed.contains { $0 === owner } }
    }

    /// Closes every owner, including those still starting, before the app terminates. A merge finishes first,
    /// so the checkout is never left halfway through it.
    public func closeAll() async {
        for merge in merging.values { _ = await merge.result }
        await withTaskGroup(of: Void.self) { group in
            for owner in owners { group.addTask { await owner.close() } }
        }
    }

    public func isDiscarding(_ id: UUID) -> Bool { discarding[id] != nil }
    public var discardingIDs: Set<UUID> { Set(discarding.keys) }

    /// Whether the session has a worktree Agenthesia created and nothing blocks discarding or merging it now.
    /// Callers check the recorded outcome (`SessionLibrary.worktreeOutcomes`) themselves.
    public func canDiscard(_ session: SessionRecord, project: ProjectRecord?) -> Bool {
        guard let project, !isOccupied(session.id), !hasLaunchDraft(session.id) else { return false }
        return worktree(of: session, project: project) != nil
    }

    /// What discarding would lose, for the confirmation.
    public struct DiscardSummary: Equatable, Sendable {
        public let uncommittedFiles: Int
        /// After a squash we only saved the destination commit, so we cannot count later session commits.
        public let commits: Int?
        public let branch: String
        /// The branch's upstream on a remote, e.g. `origin/fix-login`, which discarding leaves alone (ADR-0045).
        public var remoteBranch: String? = nil
    }

    public enum DiscardError: LocalizedError, Equatable {
        case notRemovable, starting, alreadyRemoved, merging, pushing, deleting

        public var errorDescription: String? {
            switch self {
            case .notRemovable: "This session has no worktree created by Agenthesia, so nothing was removed."
            case .starting: "The session is starting. Try again once it has started."
            case .alreadyRemoved: "The worktree of this session was already removed."
            case .merging: "The session is being merged. Try again once the merge has finished."
            case .pushing: "The session’s branch is being pushed. Try again once the push has finished."
            case .deleting: "The session is being deleted."
            }
        }
    }

    public func discardSummary(_ session: SessionRecord) async throws -> DiscardSummary {
        let (worktree, outcome) = try await removableWorktree(session)
        let counts = try await SessionWorkspace.discardSummary(
            of: worktree,
            baseRevision: outcome == nil ? session.baseRevision : nil
        )
        return DiscardSummary(
            uncommittedFiles: counts.uncommittedFiles,
            commits: outcome == nil ? counts.commits : nil,
            branch: worktree.branch,
            remoteBranch: await SessionWorkspace.remoteUpstream(of: worktree.branch, in: worktree.directory)?.name
        )
    }

    /// Ends the session's owners, removes its worktree and branch, then records the outcome (ADR-0032).
    /// Nothing is recorded when Git fails, so a retry starts over. Concurrent calls share the first.
    /// After a merge whose removal failed, it finishes the removal and keeps the merge as the outcome.
    public func discard(_ session: SessionRecord) async throws {
        if let running = discarding[session.id] { return try await running.value }
        guard !isStarting(session.id) else { throw DiscardError.starting }
        guard !isMerging(session.id) else { throw DiscardError.merging }
        guard !pushingIDs.contains(session.id) else { throw DiscardError.pushing }
        guard !deletingIDs.contains(session.id) else { throw DiscardError.deleting }
        let task = Task {
            let (worktree, outcome) = try await removableWorktree(session)
            for owner in owners where owner.sessionID == session.id { await end(owner) }
            try await SessionWorkspace.remove(worktree)
            if outcome == nil {
                try await append([SessionEvent.worktreeRemoved(.discarded).storedEvent()], to: session.id)
            }
        }
        discarding[session.id] = task
        defer { discarding[session.id] = nil }
        try await task.value
    }

    /// The session's log, on the library's store; a controller that continues the session later writes through the
    /// same one.
    func log(for id: UUID) async throws -> SessionLog {
        let store = try await library.store()
        if let log = logs[id] { return log }
        let log = SessionLog(sessionID: id, store: store)
        logs[id] = log
        return log
    }

    /// Appends to a session's log after every write already reserved in it, and shows the events in its live
    /// controller, if any.
    func append(_ events: [NewEvent], to id: UUID) async throws {
        try await log(for: id).append(events).value
    }

    public func isMerging(_ id: UUID) -> Bool { merging[id] != nil }
    public var mergingIDs: Set<UUID> { Set(merging.keys) }

    public enum MergeCheck: Equatable, Sendable {
        /// Files changed from the merge base, uncommitted ones included, and the commits on the session branch.
        /// `pushRemote` is where the base branch's upstream lives, so the merge can push it (ADR-0045).
        case ready(baseBranch: String, files: Int, commits: Int, paths: [String], pushRemote: String? = nil)
        case blocked(String)
    }

    public enum MergeError: LocalizedError, Equatable {
        case busy
        case blocked(String)
        /// Conflicting paths, relative to the project root.
        case conflicts([String])
        /// Git's output, for example from a rejecting hook; the checkout was restored.
        case failed(String)
        /// Restoring the checkout failed after Git stopped the merge; Git's output.
        case notRestored(String)
        /// The commit exists, but history could not record it; the worktree was kept.
        case notRecorded(commit: String, reason: String)
        /// The commit exists and is recorded, but the worktree is still there; Discard Worktree… removes it.
        case worktreeKept(commit: String, reason: String)
        /// The merge finished, but pushing the base branch failed; Git's output (ADR-0045).
        case notPushed(commit: String, base: String, output: String)

        static let busyExplanation =
            "The session is working, starting, or being merged or discarded. Merge once it is idle, with no "
            + "queued prompts waiting to be sent."
        public static let failedHeading = "Git stopped the merge, and the project checkout was left as it was."
        public static let notRestoredHeading =
            "Git stopped the merge, and restoring the project checkout failed too. Check it with `git status`; "
            + "`git reset --merge` there undoes the merge."

        public var errorDescription: String? {
            switch self {
            case .busy: Self.busyExplanation
            case .blocked(let explanation): explanation
            case .conflicts(let paths):
                "The session’s changes conflict with the base branch in \(paths.count == 1 ? "1 file" : "\(paths.count) files"). "
                    + "The project checkout was left as it was."
            case .failed(let output): "\(Self.failedHeading)\n\n\(output)"
            case .notRestored(let output): "\(Self.notRestoredHeading)\n\n\(output)"
            case .notRecorded(let commit, let reason):
                "Merged as \(commit.prefix(7)), but history could not record the merge, so the worktree was kept. "
                    + reason
            case .worktreeKept(let commit, let reason):
                "Merged as \(commit.prefix(7)), but the worktree could not be removed. \(reason) "
                    + "Use Discard Worktree… to remove it."
            case .notPushed(let commit, let base, let output):
                "Merged as \(commit.prefix(7)) into \(base), but the push failed, so \(base) is only local. Push it "
                    + "by hand once the problem below is resolved.\n\n\(output)"
            }
        }

        init(_ failure: SessionWorkspace.MergeFailure) {
            switch failure {
            case .blocked(let blocker): self = .blocked(blocker.explanation)
            case .conflicts(let paths): self = .conflicts(paths)
            case .failed(let output): self = .failed(output)
            case .notRestored(let output): self = .notRestored(output)
            }
        }
    }

    /// What blocks merging the session now, or what the merge would bring. Writes nothing.
    public func mergeCheck(_ session: SessionRecord) async throws -> MergeCheck {
        guard let base = session.baseBranch else {
            return .blocked(SessionWorkspace.MergeBlocker.noBaseBranch.explanation)
        }
        guard canBeginMerge(session.id) else { return .blocked(MergeError.busyExplanation) }
        let (worktree, outcome) = try await removableWorktree(session)
        guard outcome == nil else { throw DiscardError.alreadyRemoved }
        switch try await SessionWorkspace.mergeCheck(of: worktree, into: base, baseRevision: session.baseRevision) {
        case .ready(let files, let commits, let paths):
            let remote = await SessionWorkspace.pushRemote(of: base, in: worktree.projectDirectory)
            return .ready(baseBranch: base, files: files, commits: commits, paths: paths, pushRemote: remote)
        case .blocked(let blocker): return .blocked(blocker.explanation)
        }
    }

    /// Squash-merges the session into its base branch and returns the commit (ADR-0032). The agent stays attached
    /// until the commit exists, so it can resolve a conflict; then the owners end, the outcome is recorded and the
    /// worktree and branch are removed. With `push`, the base branch is pushed to its upstream after the commit was
    /// recorded (ADR-0045); a failed push undoes nothing and is thrown last, as `notPushed`.
    @discardableResult public func merge(
        _ session: SessionRecord,
        message: String,
        push: Bool = false,
        expectedPaths: [String]? = nil
    ) async throws -> String {
        let id = session.id
        guard let base = session.baseBranch else {
            throw MergeError.blocked(SessionWorkspace.MergeBlocker.noBaseBranch.explanation)
        }
        let controller = owner(of: id)?.controller
        guard !isOccupied(id), controller?.beginMerge() ?? true else { throw MergeError.busy }
        let task = Task {
            defer { controller?.endMerge() }
            let (worktree, outcome) = try await removableWorktree(session)
            guard outcome == nil else { throw DiscardError.alreadyRemoved }
            let resolve = environment ?? LiveSession.shellEnvironment
            let values = await resolve().values
            let commit: String
            let tip: String
            do {
                (commit, tip) = try await SessionWorkspace.mergeWithTip(
                    worktree,
                    into: base,
                    baseRevision: session.baseRevision,
                    message: message,
                    environment: values,
                    expectedPaths: expectedPaths
                )
            } catch let failure as SessionWorkspace.MergeFailure {
                throw MergeError(failure)
            }
            // Closing may still record events (a cancelled form), and the outcome must stay the last one.
            for owner in owners where owner.sessionID == id { await end(owner) }
            let merged = WorktreeOutcome.merged(commit: commit, into: base)
            do {
                if let recordMerge {
                    try await recordMerge(merged, id)
                } else {
                    try await append([SessionEvent.worktreeRemoved(merged).storedEvent()], to: id)
                }
            } catch {
                throw MergeError.notRecorded(commit: commit, reason: error.localizedDescription)
            }
            var pushFailure: String?
            if push {
                do {
                    try await SessionWorkspace.push(base, in: worktree.projectDirectory, environment: values)
                } catch { pushFailure = error.localizedDescription }
            }
            do { try await SessionWorkspace.remove(worktree, afterMerging: tip) } catch {
                let pushed = pushFailure.map { " The push failed too: \($0)" } ?? ""
                throw MergeError.worktreeKept(commit: commit, reason: error.localizedDescription + pushed)
            }
            if let pushFailure { throw MergeError.notPushed(commit: commit, base: base, output: pushFailure) }
            return commit
        }
        merging[id] = task
        defer { merging[id] = nil }
        return try await task.value
    }

    /// Nothing else runs on the session, and its live owner, if any, is idle with no queued send pending.
    func canBeginMerge(_ id: UUID) -> Bool {
        !isOccupied(id) && owner(of: id)?.controller?.canBeginMerge ?? true
    }

    private func isOccupied(_ id: UUID) -> Bool {
        isMerging(id) || isDiscarding(id) || isStarting(id) || pushingIDs.contains(id) || deletingIDs.contains(id)
    }

    /// Starting a new session or continuing a saved one.
    /// Starting includes waiting for sign-in: a new session has no history until it has started (ADR-0033).
    private func isStarting(_ id: UUID) -> Bool {
        owners.contains { $0.sessionID == id && ($0.isStarting || $0.signIn != nil) }
    }

    /// Whether the session works in the project folder of a Git repository (ADR-0043): it has a base revision and its
    /// working directory lies outside the worktrees root, where the removal check never looks. Sessions outside Git
    /// and sessions without a project have no base revision.
    public func worksInProjectFolder(_ session: SessionRecord) -> Bool {
        guard session.baseRevision != nil else { return false }
        let root = worktreesRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let working = URL(filePath: session.workingDirectory).standardizedFileURL.path
        return working != root && !working.hasPrefix(root + "/")
    }

    /// A session can start before its project appears in the window's sidebar snapshot.
    package func worktreeForFiles(_ session: SessionRecord) async -> SessionWorkspace.Worktree? {
        guard let project = try? await library.project(id: session.projectID) else { return nil }
        return worktree(of: session, project: project)
    }

    package func worktree(of session: SessionRecord, project: ProjectRecord) -> SessionWorkspace.Worktree? {
        SessionWorkspace.Worktree(
            projectDirectory: URL(filePath: project.rootPath, directoryHint: .isDirectory),
            workingDirectory: URL(filePath: session.workingDirectory, directoryHint: .isDirectory),
            sessionID: session.id,
            branch: session.branch,
            worktreesRoot: worktreesRoot
        )
    }

    /// A failed launch can have a session ID before it has a record for a worktree outcome.
    private func hasLaunchDraft(_ id: UUID) -> Bool {
        owners.contains { $0.sessionID == id && $0.initialDraft != nil }
    }

    /// The session's worktree and its recorded outcome. Only a merge whose removal failed leaves one behind.
    func removableWorktree(
        _ session: SessionRecord
    ) async throws -> (SessionWorkspace.Worktree, WorktreeOutcome?) {
        guard !hasLaunchDraft(session.id), let project = try await library.project(id: session.projectID),
            let worktree = worktree(of: session, project: project)
        else { throw DiscardError.notRemovable }
        let outcome = try await library.worktreeOutcomes()[session.id]
        switch outcome {
        case nil: break
        case .merged where FileManager.default.fileExists(atPath: worktree.directory.path): break
        default: throw DiscardError.alreadyRemoved
        }
        return (worktree, outcome)
    }

    private func add(
        _ launch: LiveSession.Launch,
        after previous: [LiveSession] = [],
        initialPrompt: PromptDraft? = nil
    ) -> LiveSession {
        let owner = LiveSession(library: library)
        if let environment { owner.environment = environment }
        owner.catalog = catalog
        owner.mcp = mcp
        owner.originLabel = { [weak self] in self?.originLabel($0) ?? $0.label(title: nil, agent: nil) }
        owner.sessionLog = { [weak self] in try await self?.log(for: $0) }
        owner.turnEnded = { [weak self] in self?.turnEnded($0) }
        owners.append(owner)
        owner.begin(launch, after: previous, initialPrompt: initialPrompt)
        return owner
    }
}

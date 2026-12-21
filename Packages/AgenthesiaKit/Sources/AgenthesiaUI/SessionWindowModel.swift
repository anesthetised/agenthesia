import ACP
import AgentRuntime
public import AgenthesiaCore
public import AppKit
import Observation
import Persistence
import SwiftUI
import Workspace
import os

/// A window's selection and view state; live sessions belong to the app's `SessionManager` (ADR-0026).
@Observable final class SessionWindowModel {
    private static let logger = Logger(subsystem: "io.github.anesthetised.Agenthesia", category: "Sidebar")
    /// Whether the window shows the draft (ADR-0040) or the board instead of a session. Setting it leaves the board.
    var showingSetup = true { didSet { showingBoard = false } }
    /// Whether the window shows the session board (ADR-0046); `showingSetup` is set with it, as no session is shown.
    private(set) var showingBoard = false
    /// New Session belongs to this window. A failed launch keeps its own form on the sidebar row.
    private var newDraft = LiveSession.LaunchDraft() { didSet { draftDefaults = nil } }
    /// A retry or another window can change the latest project and agent while this message waits.
    private var draftDefaults: (directory: URL?, agent: AgentCatalog.Choice?)?
    var draftForm: LiveSession.LaunchDraft { abandonedStart?.initialDraft ?? newDraft }
    var draft: PromptDraft {
        get { draftForm.prompt }
        set {
            let form = draftForm
            if form === newDraft {
                if newValue.isEmpty {
                    draftDefaults = nil
                } else if form.prompt.isEmpty {
                    draftDefaults = (selectedDirectory, selectedAgent)
                }
            }
            form.prompt = newValue
        }
    }
    var draftDirectory: URL? {
        get { draftForm.directory }
        set {
            draftForm.directory = newValue
            draftInProjectFolder = false
        }
    }
    var draftAgent: AgentCatalog.Choice? {
        get { draftForm.agent }
        set {
            draftForm.agent = newValue
            draftError = nil
            draftConfig = [:]
        }
    }
    var draftConfig: [ACP.ConfigOptionID: ACP.ConfigValueID] {
        get { draftForm.config }
        set { draftForm.config = newValue }
    }
    var draftWithoutProject: Bool {
        get { draftForm.withoutProject }
        set { draftForm.withoutProject = newValue; draftError = nil }
    }
    var draftInProjectFolder: Bool {
        get { draftForm.inProjectFolder }
        set { draftForm.inProjectFolder = newValue; draftError = nil }
    }
    var draftError: String? {
        get { draftForm.error }
        set { draftForm.error = newValue }
    }
    /// Whether the inspector is wanted; `DetailPanes` hides it when the window is too narrow.
    var showingInspector = true
    /// Whether the Working and Settled shelves are expanded; `RootView` remembers both per window. A search opens
    /// them without changing these.
    var workingShelfExpanded = true
    var settledShelfExpanded = false
    /// The widths the user last chose for the file pane, the review pane and the inspector; `DetailPanes` fits them
    /// to the window.
    var filePaneWidth: CGFloat = 420
    var reviewWidth: CGFloat = 560
    var inspectorWidth: CGFloat = 260
    private var selectedHistoryID: UUID?
    var owner: LiveSession?
    var history: [SessionRecord] = []
    var projects: [ProjectRecord] = []
    var restored: SessionController?
    /// Sessions whose worktree was merged or discarded, read with history (ADR-0032).
    var outcomes: [UUID: WorktreeOutcome] = [:]
    /// The time of each saved session's last event, read with history (ADR-0039).
    var lastActivity: [UUID: Date] = [:]
    /// Merged sessions whose worktree removal failed, found at each history refresh rather than on every render.
    var leftoverWorktrees: Set<UUID> = []
    /// The discard waiting for confirmation.
    var pendingDiscard: PendingDiscard?
    /// The deletion waiting for confirmation (ADR-0044).
    var pendingDelete: PendingDelete?
    /// The merge sheet, presented by `RootView`.
    var merge: MergeRequest?
    /// The Open Pull Request sheet (ADR-0045).
    var pullRequestDraft: PullRequestDraft?
    /// Only pushes that would publish paths outside the session folder need a separate confirmation.
    struct PendingPush: Identifiable {
        let id = UUID()
        let session: SessionRecord
        let number: Int
        let check: SessionManager.PublishCheck
    }
    var pendingPush: PendingPush?
    /// Where the displayed session's pull request would go; nil hides Open Pull Request… (ADR-0045).
    var pullRequestTarget: (sessionID: UUID, target: SessionManager.PullRequestTarget)?
    /// The session whose worktree has work its pushed branch lacks; Push shows beside its pull request.
    var unpushedSessionID: UUID?
    var isPushing = false
    /// A failed lifecycle action, shown in an alert.
    var alertMessage: String?
    var alertTitle = ""
    var isConfirmingDiscard: Bool {
        get { pendingDiscard != nil }
        set { if !newValue { pendingDiscard = nil } }
    }
    var isConfirmingDelete: Bool {
        get { pendingDelete != nil }
        set { if !newValue { pendingDelete = nil } }
    }
    var isShowingAlert: Bool {
        get { alertMessage != nil }
        set { if !newValue { alertMessage = nil } }
    }
    var errorMessage: String?
    var isLoadingHistory = false
    var closed = false
    private var selection = UUID()
    let sessions: SessionManager
    let files = SessionFiles()
    /// The review of the displayed session; it keeps its state while the review pane is hidden (ADR-0041).
    var review: SessionReview?
    /// Viewed marks by session. They outlive the review (it is replaced when another session is reviewed) and end
    /// with the window; they are a reading aid and never reach the log (ADR-0041).
    private var viewedMarks: [UUID: ViewedMarks] = [:]
    /// Whether the review pane is wanted in the file pane's slot; opening a file hides it again.
    var showingReview = false

    var canReview: Bool {
        !closed && !showingSetup && !isLoadingHistory && signIn == nil && files.root != nil && files.isGitRepository
            && files.sessionID == displayed?.session.id && !displaysSessionWithoutProject
    }

    /// Whether `project` is the one sessions without a project belong to (ADR-0048).
    func isScratch(_ project: ProjectRecord?) -> Bool {
        project?.isScratch(scratchPath: sessions.scratchPath) == true
    }

    /// The displayed session has no project: its changes are not tracked and nothing can be reviewed (ADR-0048).
    var displaysSessionWithoutProject: Bool {
        guard let session = displayed?.session else { return false }
        // While it starts the project may not be in `projects` yet; the place is already known.
        if restored == nil, owner?.startPlace == .newFolder { return true }
        return isScratch(projects.first { $0.id == session.projectID })
    }

    /// The displayed session works in the project folder of a Git repository: there is nothing to merge or discard
    /// (ADR-0043).
    var displaysProjectFolderSession: Bool {
        displayed.map { sessions.worksInProjectFolder($0.session) } ?? false
    }
    static let projectFolderHelp = "This session works in the project folder"

    /// The review pane holds the slot; `DetailPanes` may still hide it in a narrow window.
    var isReviewShown: Bool { showingReview && canReview && review?.id == displayed?.session.id }

    /// ⌃⌘R and Review in the inspector: shows the review pane, or hides it and the file pane it covered returns.
    func toggleReview() {
        if isReviewShown {
            showingReview = false
            return
        }
        guard canReview, let session = displayed?.session, let root = files.root else { return }
        if review?.id != session.id || review?.subdirectory != displayedWorktree?.subdirectory {
            let viewed = viewedMarks[session.id] ?? ViewedMarks()
            viewedMarks[session.id] = viewed
            review = SessionReview(
                session: session,
                root: root,
                viewed: viewed,
                inProjectFolder: displaysProjectFolderSession,
                worktree: displayedWorktree
            )
        }
        showingReview = true
    }

    /// ⌥⌘V needs the review pane to be showing the selected file.
    var canMarkViewed: Bool {
        isReviewShown && review?.canMarkSelectedViewed == true
    }

    /// ⌥⌘V: marks the selected file viewed and moves to the next unviewed one.
    func markViewedAndAdvance() {
        guard isReviewShown else { return }
        review?.markSelectedViewedAndAdvance()
    }

    /// The review's diff, which alone knows its selection (ADR-0041); it sets itself here when it is made.
    @ObservationIgnored weak var reviewDiff: DiffTextView?
    /// The latest quote Ask agent put at the composer's caret; the composer inserts each one once.
    var composerInsertion: ComposerInsertion?

    /// Why the displayed session cannot take a prompt, which disables Ask agent; nil while its composer is shown.
    var promptUnavailableReason: String? {
        if displayed?.pendingInputs.isEmpty == false {
            return "Answer or skip the agent’s question before quoting changes"
        }
        if let session = displayed,
            let card = ContinueCard.State(
                status: session.status,
                isMerging: session.isMerging,
                outcome: outcome(of: session.session.id),
                canContinue: canContinue
            )
        {
            return "\(card.title): the session cannot take a prompt"
        }
        return canFocusComposer ? nil : "The session cannot take a prompt"
    }

    /// ⌥⌘A, the review footer and the diff's context menu need lines selected and a composer to put them in.
    var canAskAgent: Bool { isReviewShown && review?.hasSelection == true && promptUnavailableReason == nil }
    var askAgentHelp: String {
        promptUnavailableReason
            ?? (review?.hasSelection == true
                ? "Quote the selected lines in the message (⌥⌘A)"
                : "Select lines in the diff to quote them in the message (⌥⌘A)")
    }

    /// Ask agent: quotes the selected diff lines at the composer's caret and focuses it; nothing is sent (ADR-0041).
    func askAgent() {
        guard canAskAgent, let quote = reviewDiff?.quote(stale: review?.isHolding == true) else { return }
        composerInsertion = ComposerInsertion(text: quote)
        focusComposer()
    }

    /// Installed and local agents for the draft; without it, only a custom command (ADR-0036).
    let catalog: AgentCatalog?

    init(sessions: SessionManager, catalog: AgentCatalog? = nil) {
        self.sessions = sessions
        self.catalog = catalog
        Self.windows.add(self)
    }
    var library: SessionLibrary { sessions.library }
    /// A failed launch can have a controller, but its retry form has no active transcript or files.
    var displayed: SessionController? { abandonedStart == nil ? restored ?? owner?.controller : nil }
    /// Retry acknowledges a failed launch even though it has no transcript.
    func shownSessionID(appearsActive: Bool) -> UUID? {
        guard appearsActive, !closed, !showingSetup else { return nil }
        return abandonedStart?.sessionID ?? displayed?.session.id
    }
    /// The end of the live session's unseen result, which the transcript watches for while the window appears active
    /// (ADR-0026's amendment).
    func unseenResult(appearsActive: Bool) -> Int64? {
        appearsActive && !showingSetup && restored == nil ? owner?.unseenResult : nil
    }
    /// The live session whose end this window shows the user: it appears active and follows the session's transcript
    /// to its end. A turn that ends then is seen at once (`LiveSession.setWatched`).
    func watchedOwner(appearsActive: Bool) -> LiveSession? {
        guard appearsActive, !closed, !showingSetup, !isLoadingHistory, restored == nil, heldPrompt == nil,
            endPosition == .following
        else { return nil }
        return owner
    }
    @ObservationIgnored private weak var watched: LiveSession?
    /// Registers this window as watching `owner`'s end, releasing the session it watched before; a closed window
    /// watches nothing.
    func watch(_ owner: LiveSession?) {
        let owner = closed ? nil : owner
        guard owner !== watched else { return }
        watched?.setWatched(false, by: self)
        owner?.setWatched(true, by: self)
        watched = owner
    }
    // A window freed without `close()` must not keep a session from showing Done or draining its queue.
    isolated deinit {
        watched?.setWatched(false, by: self)
        for session in queueHolds.values { session.releaseQueue() }
    }
    /// Continue keeps the same files, so browsing outlasts the startup gap without a controller (ADR-0023).
    /// A removed worktree has no files left to browse.
    var filesSession: SessionRecord? {
        guard let session = displayed?.session ?? (owner?.isStarting == true ? owner?.resuming : nil),
            outcome(of: session.id) == nil
        else { return nil }
        return session
    }
    var canStart: Bool { !closed }
    /// The draft is not the session that stays displayed behind it.
    var inDraft: Bool { canStart && !showingBoard && (showingSetup || abandonedStart != nil) }
    var windowTitle: String {
        if abandonedStart != nil { return "Retry Session" }
        return showingBoard
            ? "Overview" : inDraft ? "New Session" : displayed?.title ?? displayed?.session.title ?? "New Session"
    }
    var windowSubtitle: String {
        inDraft ? "" : projects.first { $0.id == displayed?.session.projectID }?.name ?? ""
    }
    /// Each session's unsent composer, by session ID, for as long as the window lives. An empty one is not kept.
    var composerDrafts: [UUID: ComposerDraft] = [:]
    /// The composer of the displayed session.
    var composer: ComposerDraft {
        get { displayed.flatMap { composerDrafts[$0.session.id] } ?? ComposerDraft() }
        set {
            guard let id = displayed?.session.id else { return }
            store(newValue, for: id)
        }
    }
    /// An emptied draft is not kept, with or without the line that an edit became it.
    private func store(_ draft: ComposerDraft, for id: UUID) {
        composerDrafts[id] = draft.message == PromptDraft() && draft.editingQueueID == nil ? nil : draft
    }
    /// The answers to each session's docked form, by session ID; one is replaced when another form docks. Never
    /// written to the event log (ADR-0020), and not observed: the views observe the `InputDraft` itself.
    @ObservationIgnored private var inputDrafts: [UUID: (request: UUID, draft: InputDraft)] = [:]

    /// The session's oldest pending form, which docks in its composer (#326); nil while none waits.
    func dockedInput(_ session: SessionController) -> DockedInput? {
        let id = session.session.id
        guard let input = session.pendingInputs.first, case .form(let schema) = input.request.mode else {
            inputDrafts[id] = nil
            return nil
        }
        let kept = inputDrafts[id].flatMap { $0.request == input.id ? $0.draft : nil }
        let draft = kept ?? InputDraft(schema: schema)
        inputDrafts[id] = (input.id, draft)
        return DockedInput(input: input, schema: schema, draft: draft) { [weak session] response in
            session?.answerInput(input.id, with: response) == true
        }
    }

    var find = TranscriptFindState()
    /// Counts the requests (⌘L) to focus the composer's text.
    var composerFocusRequests = 0
    /// The composer card is shown: not the draft, a restored session's Continue card or a sign-in.
    var canFocusComposer: Bool {
        !closed && !inDraft && !isLoadingHistory && restored == nil && signIn == nil && owner?.controller != nil
    }
    func focusComposer() {
        guard canFocusComposer else { return }
        composerFocusRequests += 1
    }
    /// Where the displayed transcript's reader is relative to its end, as its table last reported.
    var endPosition = EndPosition.following
    /// Counts the requests (⌥⌘↓, `New response below`) to scroll the transcript to its end.
    var jumpRequests = 0
    /// Away from the end; at the end there is nothing to jump to.
    var canJumpToLatest: Bool { canFind && endPosition != .following }
    func jumpToLatest() {
        guard canJumpToLatest else { return }
        jumpRequests += 1
    }
    var canFind: Bool { !closed && !inDraft && !isLoadingHistory && displayed != nil }
    func openFind() {
        guard canFind else { return }
        find.isOpen = true
        find.focusRequests += 1
        updateFindMatches()
    }
    func closeFind() { find = TranscriptFindState() }
    func updateFindMatches() {
        guard find.isOpen, let items = displayed?.transcript.items else { return }
        find.matches = TranscriptSearch.matches(find.query, in: items)
    }
    /// Steps to a match, recounting first so that what arrived since is found too.
    func findNext(backward: Bool = false) {
        updateFindMatches()
        if let item = find.step(in: find.matches, backward: backward) { find.reveal = .init(item: item) }
    }
    func nextFailedToolCall() {
        guard canFind, let items = displayed?.transcript.items else { return }
        if let item = find.step(in: TranscriptSearch.failedToolCalls(in: items), backward: false) {
            find.reveal = .init(item: item)
        }
    }
    /// An edit can belong to a background session, even in a window showing Overview.
    private static let windows = NSHashTable<SessionWindowModel>.weakObjects()
    static func hasUnsavedQueueEdits(in sessions: SessionManager) -> Bool {
        windows.allObjects.contains { $0.sessions === sessions && $0.hasUnsavedQueueEdits }
    }

    var hasUnsavedQueueEdits: Bool {
        !closed && composerDrafts.values.contains(where: \.hasUnsavedQueueEdit)
    }

    /// Recheck at confirmation too. Another window can start editing while a sheet is open.
    private func canFinishSession(_ id: UUID, mergeRequest: MergeRequest? = nil) -> Bool {
        guard
            Self.windows.allObjects.contains(where: {
                $0.sessions === sessions && !$0.closed && $0.composerDrafts[id]?.hasUnsavedQueueEdit == true
            })
        else { return true }
        let message = "Save or cancel the queued message edit in the window where you started it, then try again."
        if let mergeRequest {
            mergeRequest.failure = .blocked(message)
        } else {
            alertTitle = "Unsaved Queue Edit"
            alertMessage = message
        }
        return false
    }

    /// A window can be correcting messages in several sessions at once.
    @ObservationIgnored private var queueHolds: [UUID: SessionController] = [:]
    /// What `settleQueueEdit()` depends on; `RootView` calls it whenever this changes.
    struct QueueEdit: Equatable {
        let session: ObjectIdentifier
        let queued: Bool
    }
    var queueEdits: [UUID: QueueEdit] {
        guard !closed else { return [:] }
        var edits: [UUID: QueueEdit] = [:]
        for (id, draft) in composerDrafts {
            guard let entry = draft.editingQueueID, let session = sessions.owner(of: id)?.controller,
                draft.hasUnsavedQueueEdit || (!showingSetup && displayed === session)
            else { continue }
            edits[id] = .init(
                session: ObjectIdentifier(session),
                queued: session.queuedPrompts.contains { $0.id == entry }
            )
        }
        return edits
    }
    /// Navigation releases only unchanged edits. An entry sent or removed elsewhere becomes an ordinary draft.
    func settleQueueEdit() {
        var wanted: [UUID: SessionController] = [:]
        for (id, edit) in queueEdits {
            guard let session = sessions.owner(of: id)?.controller else { continue }
            if edit.queued { wanted[id] = session } else { keepQueueEditAsDraft(in: session) }
        }
        for (id, session) in queueHolds where wanted[id] !== session { session.releaseQueue() }
        for (id, session) in wanted where queueHolds[id] !== session { session.holdQueue() }
        queueHolds = wanted
    }
    /// Turns the edit in `session`'s composer into a draft once its message left the queue: sent, or removed.
    private func keepQueueEditAsDraft(in session: SessionController) {
        let id = session.session.id
        guard var draft = composerDrafts[id], let entry = draft.editingQueueID else { return }
        let sent = session.transcript.items.contains { $0.message?.localPromptID == entry }
        draft.keepEditAsDraft(sent ? .sent : .removed)
        store(draft, for: id)
    }
    /// Continue can fail before the replacement controller exists. The edit still belongs to the selected session.
    var disconnectedSessionID: UUID? {
        guard !closed, !showingSetup, !isLoadingHistory, !inDraft else { return nil }
        if let displayed {
            return [.failed, .closed, .readOnly].contains(displayed.status) ? displayed.session.id : nil
        }
        guard let owner, case .ended = owner.state else { return nil }
        return owner.resuming?.id
    }

    func cancelQueueEdit(_ edit: ComposerDraft, in id: UUID) {
        guard disconnectedSessionID == id, edit.hasUnsavedQueueEdit, composerDrafts[id] == edit else { return }
        var draft = edit
        draft.finishEditing()
        store(draft, for: id)
    }

    /// Return while editing: writes the new text of the queued message `draft` edits in `session`'s composer.
    func saveQueueEdit(_ draft: ComposerDraft, in session: SessionController) async {
        guard let entry = draft.editingQueueID, let original = draft.originalQueueText else { return }
        let id = session.session.id
        do {
            try await session.updateQueuedPrompt(entry, replacing: original, text: draft.message.text)
            if composerDrafts[id]?.editingQueueID == entry { composerDrafts[id]?.finishEditing() }
        } catch SessionController.SessionError.queueEditConflict {
            // Keep the edit and its hold. The composer offers recovery against the latest committed queue.
            session.publishTranscript()
        } catch SessionController.SessionError.invalidState
            where !session.queuedPrompts.contains(where: { $0.id == entry })
        {
            // The message left the queue while saving: the edit becomes a draft, not an error (#390).
            if composerDrafts[id]?.editingQueueID == entry { keepQueueEditAsDraft(in: session) }
        } catch { errorMessage = error.localizedDescription }
    }
    /// The displayed session's identity, or the launch form while none is shown or still starting.
    var target: WindowTarget {
        if !closed, showingBoard { return .board }
        guard !closed, !showingSetup, let id = displayed?.session.id ?? owner?.sessionID else { return .launch }
        return .session(id)
    }
    var canContinue: Bool {
        guard !closed, !showingSetup, !isLoadingHistory, let displayed, displayed.session.agentSessionID != nil,
            outcome(of: displayed.session.id) == nil, !sessions.isDiscarding(displayed.session.id)
        else { return false }
        if let restored { return restored.status == .readOnly }
        return owner?.isLive == false && [.failed, .closed].contains(displayed.status)
            && history.contains { $0.id == displayed.session.id }
    }
    var savedSessions: [SessionRecord] {
        listedHistory.filter { record in !sessions.owners.contains { $0.sessionID == record.id } }
    }
    /// History as the window lists it: a session settled by hand counts as settled before the next load shows it, so
    /// it never shows in the list between leaving `owners` and that load.
    private var listedHistory: [SessionRecord] {
        let settled = sessions.settledIDs
        guard !settled.isEmpty else { return history }
        return history.map { record in
            guard record.settledAt == nil, settled.contains(record.id) else { return record }
            var record = record
            record.settledAt = .distantPast
            return record
        }
    }
    /// The sidebar's search text; navigation and the sections only see the rows it matches.
    var sidebarQuery = ""
    /// Counts the requests (⌥⌘F) to focus the sidebar's search field.
    var searchFocusRequests = 0
    var sidebar: SessionSidebar {
        SessionSidebar(
            projects: projects,
            history: listedHistory,
            owners: sessions.owners,
            activity: lastActivity,
            query: sidebarQuery
        )
    }

    /// The sidebar's Overview row (ADR-0046).
    static let overviewID = AnyHashable("overview")

    var sidebarSelection: AnyHashable? {
        get {
            if showingBoard { return Self.overviewID }
            return showingSetup || closed
                ? nil : selectedHistoryID.map(AnyHashable.init) ?? owner.map { NavigationTarget.live($0).id }
        }
        set {
            guard !closed, let id = newValue, id != sidebarSelection else { return }
            if id == Self.overviewID {
                showBoard()
            } else if let owner = sessions.owners.first(where: { NavigationTarget.live($0).id == id }) {
                show(owner)
            } else if let record = history.first(where: { AnyHashable($0.id) == id }) {
                showingSetup = false
                selectedHistoryID = record.id
                let token = UUID()
                selection = token
                Task {
                    guard selection == token, !closed else { return }
                    await showHistory(record)
                }
            }
        }
    }

    /// The sign-in the displayed live session waits for (ADR-0033).
    var signIn: LiveSession.SignIn? { closed || showingSetup || restored != nil ? nil : owner?.signIn }
    /// A terminal sign-in, shown as a sheet. Clearing it cancels a running command or hides a failed one.
    var signInTerminal: SignInTerminal? {
        get { closed || restored != nil ? nil : owner?.signInTerminal }
        set {
            guard newValue == nil, let owner, let terminal = owner.signInTerminal else { return }
            if terminal.exitMessage == nil {
                Task { await owner.cancelSignIn() }
            } else {
                owner.dismissSignInTerminal()
            }
        }
    }
    func signIn(with id: ACP.AuthMethodID) {
        guard signIn != nil, let owner else { return }
        Task { await owner.signIn(with: id) }
    }
    func cancelSignIn() {
        guard let owner else { return }
        Task { await owner.cancelSignIn() }
    }

    /// Settle Session (Cancel Startup while starting) for the displayed live session, at any time, or for the
    /// displayed saved session while it is in the list (ADR-0050).
    var canEnd: Bool {
        if let displayedSaved { return canSettle(displayedSaved) }
        return !closed && !inDraft && !showingBoard && !isLoadingHistory && restored == nil
            && sessions.owners.contains { $0 === owner }
    }
    var canStop: Bool {
        guard !closed, !showingSetup, !isLoadingHistory, restored == nil, let session = owner?.controller else {
            return false
        }
        return (session.status == .running || session.status == .stopping || !session.pendingInputs.isEmpty)
            && !(session.status == .stopping && session.queuePaused)
    }
    var canDiscard: Bool {
        guard !showingSetup, !isLoadingHistory, let session = displayed?.session else { return false }
        return canDiscard(session)
    }
    /// The session has a worktree Agenthesia created, without an outcome yet, and is not starting. A merge whose
    /// removal failed leaves its worktree for Discard to remove.
    func canDiscard(_ session: SessionRecord) -> Bool {
        guard !closed else { return false }
        switch outcome(of: session.id) {
        case nil: break
        case .merged: guard leftoverWorktrees.contains(session.id) else { return false }
        case .discarded: return false
        }
        return sessions.canDiscard(session, project: projects.first { $0.id == session.projectID })
    }
    var canMerge: Bool { canMergeSession && !hasNoChanges }
    private var canMergeSession: Bool {
        guard !closed, !showingSetup, !isLoadingHistory, let session = displayed?.session else { return false }
        return outcome(of: session.id) == nil
            && sessions.canDiscard(session, project: projects.first { $0.id == session.projectID })
    }
    /// The displayed session's file list is loaded and empty; while it loads or failed, the merge sheet decides.
    private var hasNoChanges: Bool {
        // The inspector knows only the selected directory. A sibling may still be part of the merge.
        files.sessionID == displayed?.session.id && files.hasNoChanges && displayedWorktree?.subdirectory == nil
    }

    func attachSessionFiles() async {
        guard let session = filesSession else {
            files.close()
            return
        }
        let worktree = await sessions.worktreeForFiles(session)
        guard !Task.isCancelled, session.id == filesSession?.id else { return }
        await files.attach(session, worktree: worktree)
    }

    var displayedWorktree: SessionWorkspace.Worktree? {
        guard let session = displayed?.session else { return nil }
        if files.sessionID == session.id, let worktree = files.worktree { return worktree }
        guard let project = projects.first(where: { $0.id == session.projectID }) else { return nil }
        return sessions.worktree(of: session, project: project)
    }
    /// Why Merge is disabled when nothing else is in the way.
    var mergeHelp: String? {
        if displaysProjectFolderSession { return Self.projectFolderHelp }
        return canMergeSession && hasNoChanges ? "No changes to merge" : nil
    }
    /// Why Discard Worktree… is disabled for a session without a worktree of its own.
    var discardHelp: String? { displaysProjectFolderSession ? Self.projectFolderHelp : nil }
    var mergeCommandTitle: String { displayed?.session.baseBranch.map { "Merge into \($0)…" } ?? "Merge…" }
    /// The displayed session's pull request; with one, the pull request is the integration path (ADR-0045).
    var displayedPullRequest: PullRequest? { displayed?.transcript.pullRequest }
    var showsMerge: Bool { displayedPullRequest == nil }
    private var displayedPullRequestTarget: SessionManager.PullRequestTarget? {
        guard let pullRequestTarget, pullRequestTarget.sessionID == displayed?.session.id else { return nil }
        return pullRequestTarget.target
    }
    /// Hidden, not disabled, without `gh` or a remote for the base branch (ADR-0045).
    var showsOpenPullRequest: Bool {
        displayedPullRequest == nil && displayedPullRequestTarget != nil && !displaysSessionWithoutProject
    }
    var canOpenPullRequest: Bool { showsOpenPullRequest && canMerge }
    var showsPush: Bool {
        displayedPullRequest != nil && unpushedSessionID == displayed?.session.id && canMergeSession
    }
    /// The displayed transcript knows an outcome recorded after the last history refresh.
    func outcome(of id: UUID) -> WorktreeOutcome? {
        (displayed?.session.id == id ? displayed?.transcript.worktreeOutcome : nil) ?? outcomes[id]
    }

    struct PendingDiscard: Identifiable {
        let session: SessionRecord
        /// Nil when Git could not count what would be lost; the alert still warns.
        let summary: SessionManager.DiscardSummary?
        var id: UUID { session.id }

        var title: String { "Discard the worktree of “\(session.title ?? "New Session")”?" }
        var message: String {
            let deleted = Self.removalMessage(summary) + " This cannot be undone."
            guard let remote = summary?.remoteBranch else { return deleted }
            return deleted + " The remote branch \(remote) and any pull request from it are not touched."
        }

        static func removalMessage(_ summary: SessionManager.DiscardSummary?, deletingSession: Bool = false) -> String {
            guard let summary else {
                return "Git could not check the worktree. The worktree and session branch will be deleted. "
                    + "You may lose uncommitted files and unmerged commits."
            }
            let files = count(summary.uncommittedFiles, "uncommitted file")
            guard let commits = summary.commits else {
                return "The remaining worktree has \(files). The worktree and session branch \(summary.branch) "
                    + "will be deleted. Any changes or commits outside the merge will be lost."
            }
            let work = "\(files) and \(count(commits, "commit")) on \(summary.branch)"
            return deletingSession
                ? "This session still has a worktree with \(work); they will be deleted."
                : "\(work) will be deleted."
        }

        static func count(_ value: Int, _ noun: String) -> String { value == 1 ? "1 \(noun)" : "\(value) \(noun)s" }
    }

    /// The displayed session as history has it, when it is saved and not live. Archive applies to it only: a live
    /// session ends first (ADR-0044).
    private var displayedSaved: SessionRecord? {
        guard !closed, !showingSetup, !isLoadingHistory, let id = displayed?.session.id else { return nil }
        return savedSessions.first { $0.id == id }
    }
    var canArchive: Bool { displayedSaved != nil }
    var archiveCommandTitle: String { Self.archiveTitle(archived: displayedSaved?.archivedAt != nil) }
    /// Why Archive is disabled for a live session.
    var archiveHelp: String? {
        displayed != nil && !showingSetup && displayedSaved == nil ? "Settle the session first" : nil
    }
    static func archiveTitle(archived: Bool) -> String { archived ? "Unarchive Session" : "Archive Session" }

    /// Delete applies to a saved session only, like Archive; `archiveHelp` says why it is disabled.
    var canDelete: Bool { displayedSaved.map { !sessions.deletingIDs.contains($0.id) } ?? false }

    struct PendingDelete: Identifiable {
        let session: SessionRecord
        let summary: SessionManager.DeleteSummary
        var hasProjectImages = false
        var id: UUID { session.id }

        var title: String { "Delete “\(session.title ?? "New Session")”?" }
        var message: String {
            let state: String? =
                switch summary {
                case .merged: "This session was merged."
                case .discarded: "This session was discarded."
                case .worktree(let summary): PendingDiscard.removalMessage(summary, deletingSession: true)
                case .branch(let name, let commits):
                    if let commits {
                        "The session branch \(name) with \(PendingDiscard.count(commits, "commit")) will be deleted."
                    } else {
                        "The session branch \(name) will be deleted. Git could not count its commits."
                    }
                case .folder(let name, let files):
                    "Its folder “\(name)” with \(PendingDiscard.count(files, "file")) will be moved to the Trash."
                case .failedToStart: "This session failed to start."
                case .history: nil
                }
            let images = hasProjectImages ? "Its image attachment folder will be moved to the Trash." : nil
            return [state, images, "Its history will be deleted. This cannot be undone."].compactMap(\.self)
                .joined(separator: " ")
        }
    }

    /// Says what deleting a saved session takes with it and asks for confirmation (ADR-0044).
    func requestDelete(_ record: SessionRecord) async {
        guard !closed, savedSessions.contains(where: { $0.id == record.id }) else { return }
        guard canFinishSession(record.id) else { return }
        do {
            let summary = try await sessions.deleteSummary(record)
            guard !closed else { return }
            pendingDelete = PendingDelete(
                session: record,
                summary: summary,
                hasProjectImages: try sessions.projectImages(for: record.id) != nil
            )
        } catch { showAlert("Cannot Delete the Session", error) }
    }
    /// Deletes the confirmed session; every window refreshes, and one that showed it returns to the draft.
    func confirmDelete(_ pending: PendingDelete) async {
        pendingDelete = nil
        guard canFinishSession(pending.session.id) else { return }
        do {
            try await sessions.delete(pending.session, confirmed: pending.summary)
        } catch { showAlert("Cannot Delete the Session", error) }
        await refresh()
    }

    /// Archives the displayed session, or unarchives it.
    func toggleArchived() async {
        guard let record = displayedSaved else { return }
        await setArchived(record.archivedAt == nil, record)
    }
    /// Hides a saved session from Settled, or brings it back. Nothing confirms it, and its log stays as it was.
    func setArchived(_ archived: Bool, _ record: SessionRecord) async {
        guard !closed, savedSessions.contains(where: { $0.id == record.id }) else { return }
        await writeArchived(archived, of: record.id)
    }
    private func writeArchived(_ archived: Bool, of id: UUID) async {
        do { try await library.store().setArchived(archived ? .now : nil, of: id) } catch {
            showAlert(archived ? "Cannot Archive the Session" : "Cannot Unarchive the Session", error)
        }
        await refresh()
    }

    var canResumeQueue: Bool {
        guard !closed, !showingSetup, !isLoadingHistory, restored == nil, let session = owner?.controller else {
            return false
        }
        return [.idle, .running].contains(session.status) && session.queuePaused
    }

    enum NavigationTarget: Identifiable {
        case live(LiveSession)
        case saved(SessionRecord)

        var id: AnyHashable {
            switch self {
            case .live(let owner): owner.sessionID.map(AnyHashable.init) ?? AnyHashable(owner.id)
            case .saved(let record): AnyHashable(record.id)
            }
        }

        /// The window value that shows this session; nil while a starting session has no identity yet.
        var windowTarget: WindowTarget? {
            switch self {
            case .live(let owner): owner.sessionID.map(WindowTarget.session)
            case .saved(let record): .session(record.id)
            }
        }
    }

    /// On Overview the visible cards determine navigation. Elsewhere follow filtered sidebar rows, skipping archives.
    func navigationTarget(backward: Bool = false, needsInput: Bool = false) -> NavigationTarget? {
        guard !closed else { return nil }
        let visible = showingBoard ? SessionBoard.rows(self) : sidebar.rows
        let rows = visible.compactMap { row -> NavigationTarget? in
            switch row.source {
            case .live(let owner): .live(owner)
            case .saved(let record): record.archivedAt == nil ? .saved(record) : nil
            }
        }
        guard !rows.isEmpty else { return nil }
        let selected = sidebarSelection
        let index = rows.firstIndex { $0.id == selected }
        let start = index ?? (backward ? 0 : rows.count - 1)
        for step in 1...rows.count {
            let row = rows[(start + (backward ? -step : step) + rows.count) % rows.count]
            if !needsInput { return row }
            if case .live(let owner) = row, owner.activity == .needsInput { return row }
        }
        return nil
    }

    /// One entry per ⌘1…⌘9 item of Session → Switch to Session; nil for a number without a row.
    var numberedSessions: [SessionSidebar.Row?] {
        let rows = closed ? [] : sidebar.numberedRows
        return (0..<SessionSidebar.numberedCount).map { rows.indices.contains($0) ? rows[$0] : nil }
    }

    func switchToSession(_ row: SessionSidebar.Row) {
        revealShelf(of: row.id)
        sidebarSelection = row.id
    }

    /// Expands the shelf that lists the row, so a selection moved there by the keyboard is visible.
    func revealShelf(of id: AnyHashable) {
        let sidebar = sidebar
        if sidebar.section(.working)?.rows.contains(where: { $0.id == id }) == true {
            workingShelfExpanded = true
        } else if sidebar.section(.settled)?.rows.contains(where: { $0.id == id }) == true {
            settledShelfExpanded = true
        }
    }

    func navigate(backward: Bool = false, needsInput: Bool = false) async {
        guard let row = navigationTarget(backward: backward, needsInput: needsInput) else { return }
        revealShelf(of: row.id)
        switch row {
        case .live(let owner): show(owner)
        case .saved(let record): await showHistory(record)
        }
    }

    /// The Session menu's toggle (ADR-0050): Unsettle Session for a displayed settled session, Settle Session for any
    /// other, Cancel Startup while the displayed live session starts or waits for sign-in. The window's owner counts only
    /// while it is what the window shows.
    var settleCommandTitle: String {
        if let displayedSaved { return displayedSaved.settledAt == nil ? "Settle Session" : "Unsettle Session" }
        guard restored == nil, let owner, Self.isStartingUp(owner) else { return "Settle Session" }
        return "Cancel Startup"
    }
    var canToggleSettled: Bool { canEnd || displayedSaved.map(canUnsettle) == true }
    func toggleSettled() async {
        if let displayedSaved, displayedSaved.settledAt != nil { return await unsettle(displayedSaved) }
        await endSession()
    }
    /// The toolbar's button: Settle Session for the displayed live session or a saved one in the list, Cancel Startup
    /// while it starts or waits for sign-in; none for a settled or archived session.
    var toolbarSettle: (title: String, systemImage: String)? {
        if let displayedSaved {
            return displayedSaved.settledAt == nil && displayedSaved.archivedAt == nil
                ? ("Settle Session", "checkmark.circle") : nil
        }
        guard restored == nil, !inDraft, let owner else { return nil }
        return Self.isStartingUp(owner) ? ("Cancel Startup", "stop.circle") : ("Settle Session", "checkmark.circle")
    }
    /// A session that has not started yet, sign-in included, is cancelled rather than settled.
    private static func isStartingUp(_ owner: LiveSession) -> Bool { owner.isStarting || owner.signIn != nil }

    /// Settle Session in the menu and on the toolbar; Cancel Startup only ends a starting session.
    func endSession() async {
        guard canEnd else { return }
        if let displayedSaved { return await settle(displayedSaved) }
        guard let owner else { return }
        if Self.isStartingUp(owner) {
            if owner.initialDraft != nil { await owner.close() }
            // Only the window that cancelled may take the message. Keep the row if this window already
            // has another draft, closed during cleanup, or the attempt failed independently.
            if let form = owner.initialDraft {
                guard !closed, owner.state == .ended(.closed), newDraft.prompt.isEmpty else {
                    await refresh()
                    return
                }
                newDraft = form
                owner.initialDraft = nil
                if self.owner === owner, restored == nil, !isLoadingHistory {
                    self.owner = nil
                    showLive()
                    showingSetup = true
                }
            }
            await sessions.end(owner)
            await refresh()
        } else {
            await writeSettled(owner.sessionID) { try await sessions.settle(owner) }
        }
    }
    /// A live row settles from its own menu and button, whichever session the window shows, unless a turn runs or a
    /// permission or form waits.
    func canSettle(_ owner: LiveSession) -> Bool {
        !closed && owner.initialDraft == nil && SessionRow.canSettle(owner.activity)
            && sessions.owners.contains { $0 === owner }
    }
    func settle(_ owner: LiveSession) async {
        guard canSettle(owner) else { return }
        await writeSettled(owner.sessionID) { try await sessions.settle(owner) }
    }
    /// A saved row in the list settles at once; archived and settled ones are not in the list (ADR-0050).
    func canSettle(_ record: SessionRecord) -> Bool {
        !closed && record.settledAt == nil && record.archivedAt == nil && !sessions.deletingIDs.contains(record.id)
            && savedSessions.contains { $0.id == record.id }
    }
    func settle(_ record: SessionRecord) async {
        guard canSettle(record) else { return }
        await writeSettled(record.id) { try await sessions.settle(record.id) }
    }
    /// Unsettle Session on a Settled row: back to the list without starting the agent. A merged or discarded session
    /// keeps its outcome (ADR-0032's amendment).
    func canUnsettle(_ record: SessionRecord) -> Bool {
        !closed && record.settledAt != nil && record.archivedAt == nil && sessions.canUnsettle(record.id)
            && savedSessions.contains { $0.id == record.id }
    }
    func unsettle(_ record: SessionRecord) async {
        guard canUnsettle(record) else { return }
        do { try await sessions.unsettle(record.id) } catch { showAlert("Cannot Unsettle the Session", error) }
        await refresh()
    }
    private func writeSettled(_ id: UUID?, _ write: () async throws -> Void) async {
        if let id, !canFinishSession(id) { return }
        do { try await write() } catch { showAlert("Cannot Settle the Session", error) }
        await refresh()
    }
    func stop() async {
        guard canStop, let owner else { return }
        await sessions.stop(owner)
    }
    func resumeQueue() async {
        guard canResumeQueue, let session = owner?.controller else { return }
        do { try await session.resumeQueue() } catch {
            // The shared queue banner already has the reason and clears it when a later retry succeeds.
            if session.queueError == nil { errorMessage = error.localizedDescription }
        }
    }

    /// Counts what would be lost and asks for confirmation.
    func requestDiscard(_ session: SessionRecord) async {
        guard canDiscard(session), canFinishSession(session.id) else { return }
        let summary: SessionManager.DiscardSummary?
        do { summary = try await sessions.discardSummary(session) } catch let error as SessionManager.DiscardError {
            showAlert("Cannot Discard the Worktree", error)
            return
        } catch { summary = nil }
        guard !closed else { return }
        pendingDiscard = PendingDiscard(session: session, summary: summary)
    }
    /// Discards the confirmed worktree; a window showing the session then shows it read-only with the outcome.
    /// The alert supplies its captured value because dismissal clears `pendingDiscard` before this task runs.
    func confirmDiscard(_ pending: PendingDiscard) async {
        pendingDiscard = nil
        let id = pending.session.id
        guard canFinishSession(id) else { return }
        let shown = displayed?.session.id == id || owner?.sessionID == id
        do { try await sessions.discard(pending.session) } catch { showAlert("Cannot Discard the Worktree", error) }
        await refreshShowing(id, shown: shown)
    }

    /// Opens the merge sheet for the displayed session, then asks Git what blocks the merge.
    func requestMerge() async {
        guard canMerge, let displayed, canFinishSession(displayed.session.id) else { return }
        let request = MergeRequest(
            session: displayed.session,
            message: displayed.transcript.mergeMessage,
            subdirectory: displayedWorktree?.subdirectory
        )
        merge = request
        do { request.check = try await sessions.mergeCheck(request.session) } catch {
            request.check = .blocked(error.localizedDescription)
        }
    }
    /// Merges; failures stay in the sheet so the message is kept for another attempt. After the commit exists the
    /// sheet and the review pane close, and a window showing the session shows it read-only with the outcome.
    func confirmMerge(_ request: MergeRequest) async {
        guard request.canMerge, canFinishSession(request.id, mergeRequest: request) else { return }
        request.isMerging = true
        request.failure = nil
        defer { request.isMerging = false }
        let id = request.session.id
        let shown = displayed?.session.id == id || owner?.sessionID == id
        var committed: SessionManager.MergeError?
        do {
            try await sessions.merge(
                request.session,
                message: request.message,
                push: request.pushes,
                expectedPaths: request.paths
            )
        } catch let error as SessionManager.MergeError {
            switch error {
            case .worktreeKept, .notRecorded, .notPushed: committed = error
            default:
                request.failure = error
                return
            }
        } catch {
            // Refused before Git ran, so nothing changed.
            request.failure = .blocked(error.localizedDescription)
            return
        }
        if merge === request { merge = nil }
        viewedMarks[id] = nil
        if review?.id == id {
            review = nil
            showingReview = false
        }
        await refreshShowing(id, shown: shown)
        // After the sheets have gone, so the alert is not lost behind a dismissing sheet.
        if let committed {
            let pushOnly = if case .notPushed = committed { true } else { false }
            showAlert(pushOnly ? "Merged, but Not Pushed" : "The Merge Did Not Finish", committed)
        }
    }

    /// Asks Git and `gh` whether the displayed session can open a pull request, or, once it has one, whether it has
    /// work to push.
    func refreshPullRequest() async {
        guard canMergeSession, !displaysSessionWithoutProject, let session = displayed?.session else { return }
        if displayedPullRequest == nil {
            let target = await sessions.pullRequestTarget(session)
            guard displayed?.session.id == session.id else { return }
            pullRequestTarget = target.map { (session.id, $0) }
        } else {
            let unpushed = await sessions.hasUnpushedWork(session)
            guard displayed?.session.id == session.id else { return }
            unpushedSessionID = unpushed ? session.id : nil
        }
    }

    /// Opens the pull request sheet for the displayed session, titled like the session.
    func requestPullRequest() async {
        guard canOpenPullRequest, pullRequestDraft == nil, let displayed, let target = displayedPullRequestTarget else {
            return
        }
        let title = displayed.session.title ?? displayed.transcript.mergeMessage
        let draft = PullRequestDraft(session: displayed.session, target: target, title: title)
        pullRequestDraft = draft
        await checkPullRequest(draft)
    }

    private func checkPullRequest(_ draft: PullRequestDraft) async {
        draft.check = nil
        do {
            draft.check = try await sessions.publishCheck(draft.session, to: draft.target)
        } catch {
            draft.failure = error.localizedDescription
        }
    }

    /// Runs Create; a failure stays in the sheet with its step. Once `gh` opened the pull request the sheet closes,
    /// and a failure to record it is an alert, because creating it again would open a second one.
    func confirmPullRequest(_ draft: PullRequestDraft) async {
        guard pullRequestDraft === draft, draft.canCreate, let check = draft.check else { return }
        draft.isRunning = true
        draft.failure = nil
        draft.step = nil
        defer { draft.isRunning = false }
        let id = draft.session.id
        let shown = displayed?.session.id == id || owner?.sessionID == id
        do {
            try await sessions.openPullRequest(
                draft.session,
                to: draft.target,
                title: draft.title,
                body: draft.body,
                confirmed: check
            ) {
                draft.step = $0
            }
        } catch let error as SessionManager.PullRequestError {
            guard case .notRecorded = error.failure else {
                draft.failure = error.localizedDescription
                if error.failure == .outsidePathsChanged {
                    draft.step = nil
                    await checkPullRequest(draft)
                }
                return
            }
            if pullRequestDraft === draft { pullRequestDraft = nil }
            showAlert("The Pull Request Was Not Recorded", error)
            return
        } catch {
            draft.failure = error.localizedDescription
            return
        }
        if pullRequestDraft === draft { pullRequestDraft = nil }
        // A live session shows the event at once; a saved one is read again.
        if sessions.owner(of: id) == nil { await refreshShowing(id, shown: shown) }
        await refreshPullRequest()
    }

    /// Push beside the pull request: the session's new work goes to the same pull request.
    func pushPullRequestBranch(confirming pending: PendingPush? = nil) async {
        guard !isPushing, pendingPush?.id == pending?.id else { return }
        pendingPush = nil
        guard showsPush, let session = displayed?.session, let number = displayedPullRequest?.number else { return }
        isPushing = true
        defer { isPushing = false }
        do {
            let check: SessionManager.PublishCheck
            if let pending {
                guard pending.session.id == session.id, pending.number == number else { return }
                check = pending.check
            } else {
                check = try await sessions.publishCheck(session)
                guard showsPush, displayed?.session.id == session.id, displayedPullRequest?.number == number else {
                    return
                }
                if !check.outsidePaths.isEmpty {
                    pendingPush = PendingPush(session: session, number: number, check: check)
                    return
                }
            }
            try await sessions.push(session, confirmed: check)
        } catch { showAlert("Cannot Push", error) }
        await refreshPullRequest()
    }

    private func showAlert(_ title: String, _ error: any Error) {
        alertTitle = title
        alertMessage = error.localizedDescription
    }

    private func refreshShowing(_ id: UUID, shown: Bool) async {
        await refresh()
        if shown, !closed, let record = history.first(where: { $0.id == id }) { await showHistory(record) }
    }

    func refresh() async {
        do {
            var history = try await library.history()
            let events = try await library.lastEvents()
            // The rule settles from what was just read, and what it wrote is applied to it. A failed write is logged; the
            // next refresh tries again.
            let now = Date.now
            let rule = await sessions.settleByRule(history, events: events, now: now)
            if let failure = rule.failure {
                Self.logger.error("Settling by rule failed: \(failure.localizedDescription, privacy: .public)")
            }
            for index in history.indices where rule.settled.contains(history[index].id) {
                history[index].settledAt = now
            }
            self.history = history
            if let id = restored?.session.id ?? selectedHistoryID, !history.contains(where: { $0.id == id }) {
                leaveDeletedSession(id)
            } else if let id = displayed?.session.id, sessions.deletedIDs.contains(id) {
                // The session this window ended and kept showing; a starting one is not in history yet.
                leaveDeletedSession(id)
            }
            projects = try await library.projects()
            (outcomes, lastActivity) = (events.outcomes, events.activity)
            leftoverWorktrees = Set(
                history.compactMap { session in
                    guard case .merged = outcomes[session.id],
                        let project = projects.first(where: { $0.id == session.projectID }),
                        let worktree = sessions.worktree(of: session, project: project),
                        FileManager.default.fileExists(atPath: worktree.directory.path)
                    else { return nil }
                    return session.id
                }
            )
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }
    /// Shows the target as the window opens, including after relaunch; a vanished session opens the launch form.
    func restore(_ target: WindowTarget) async {
        if target == .board { return showBoard() }
        guard case .session(let id) = target else { return }
        await refresh()
        // An initialize timeout can have an ID without a history record, and a later failure can have
        // both. The retained attempt is the actionable destination in either case.
        if let attempt = sessions.owners.first(where: { $0.sessionID == id && $0.initialDraft != nil }) {
            show(attempt)
        } else if let record = history.first(where: { $0.id == id }) {
            await showHistory(record)
        } else if let live = sessions.owner(of: id) {
            show(live)
        }
    }
    /// Shows a session a notification led to (ADR-0030). A blank launch form that is the only window
    /// fills in place, which also covers an activation with no window open: the system makes that window
    /// to receive the URL. Otherwise the session gets its own window, or the one that already shows it.
    func activate(_ target: WindowTarget, isBlank: Bool, windowCount: Int, openWindow: (WindowTarget) -> Void) async {
        guard !closed, case .session = target else { return }
        if isBlank && self.target == .launch || self.target == .board, windowCount <= 1 {
            await restore(target)
        } else {
            openWindow(target)
        }
    }
    func start(directory: URL, executable: String, arguments: [String]) {
        start(
            directory: directory,
            agent: AgentCatalog.record(custom: .init(executable: executable, arguments: arguments))
        )
    }
    /// A nil `directory` starts without a project (ADR-0048).
    @discardableResult func start(
        directory: URL?,
        inProjectFolder: Bool = false,
        agent: AgentInstallRecord,
        initialPrompt: PromptDraft? = nil,
        configHints: [ACP.ConfigOption] = []
    ) -> LiveSession? {
        guard canStart else { return nil }
        let owner = sessions.start(
            directory: directory,
            inProjectFolder: inProjectFolder,
            agent: agent,
            initialPrompt: initialPrompt,
            configHints: configHints
        )
        show(owner)
        return owner
    }

    /// Known projects, most recently used first; the first is the draft's default (ADR-0040).
    var recentProjects: [ProjectRecord] {
        ProjectRecord.recent(projects, history: history, scratchPath: sessions.scratchPath)
    }
    /// The draft's project: the one picked, else the project of the newest session.
    var selectedDirectory: URL? {
        if let draftDirectory { return draftDirectory }
        if draftForm === newDraft, let draftDefaults { return draftDefaults.directory }
        return recentProjects.first.map { URL(filePath: $0.rootPath, directoryHint: .isDirectory) }
    }
    /// The name the draft's heading shows: the known project at the selected folder, else the folder's name.
    var draftProjectName: String? {
        guard let selected = selectedDirectory else { return nil }
        return recentProjects.first(where: isDraftProject)?.name ?? selected.lastPathComponent
    }
    /// The project menu's checkmark: `project` is the draft's, whether picked with or without a trailing slash.
    func isDraftProject(_ project: ProjectRecord) -> Bool {
        guard let selected = selectedDirectory?.path(percentEncoded: false) else { return false }
        return (selected as NSString).standardizingPath == (project.rootPath as NSString).standardizingPath
    }
    /// The draft's agent: the one picked while it is still offered, else the catalog's default.
    var selectedAgent: AgentCatalog.Choice? {
        if let draftAgent, record(for: draftAgent) != nil { return draftAgent }
        // Never silently redirect a pending prompt if its agent disappeared.
        guard abandonedStart == nil else { return nil }
        if let pinned = draftDefaults?.agent {
            guard draftAgent == nil, record(for: pinned) != nil else { return nil }
            return pinned
        }
        return catalog?.defaultChoice
    }
    /// No agent is installed or listed and no custom command is picked: the draft asks to add one instead of a message.
    var draftNeedsAgent: Bool { abandonedStart == nil && selectedAgent == nil && catalog?.choices.isEmpty == true }
    /// The cached mode, model and effort options of the selected agent, which the draft shows as pills (ADR-0040).
    var draftPills: [ACP.ConfigOption] { selectedAgent.flatMap { catalog?.configHints[$0] } ?? [] }
    /// The value a pill shows and Send applies: the one picked in this draft, if the agent offered it, else the cached
    /// model or effort; nil for a mode nobody picked. `draftHints` is built from this, so a pill never promises more
    /// than Send.
    func draftValue(of option: ACP.ConfigOption) -> ACP.ConfigValueID? {
        guard case .select(let cached, let choices) = option.value else { return nil }
        if let picked = draftConfig[option.id], choices.allOptions.contains(where: { $0.value == picked }) {
            return picked
        }
        return option.category == .model || option.category == .thoughtLevel ? cached : nil
    }
    /// What Send applies before the session record exists (ADR-0040): each pill that has a value.
    var draftHints: [ACP.ConfigOption] {
        draftPills.compactMap { option in
            guard case .select(_, let choices) = option.value, let value = draftValue(of: option) else { return nil }
            var option = option
            option.value = .select(currentValue: value, options: choices)
            return option
        }
    }
    func record(for choice: AgentCatalog.Choice) -> AgentInstallRecord? {
        if case .custom(let command) = choice { return AgentCatalog.record(custom: command) }
        return catalog?.record(for: choice)
    }
    var canStartDraft: Bool {
        inDraft && abandonedStart?.isStarting != true && !draft.isEmpty
            && (draftWithoutProject || selectedDirectory != nil)
            && selectedAgent.flatMap(record(for:)) != nil
    }

    /// Opens the draft with `project` selected; the typed message and agent stay (ADR-0040). The project of sessions
    /// without a project opens a draft without one (ADR-0048). Either way the checkout is a new worktree (ADR-0043).
    func newSession(in project: ProjectRecord) {
        showingSetup = true
        defer { draftInProjectFolder = false }
        if isScratch(project) {
            draftWithoutProject = true
        } else {
            draftDirectory = URL(filePath: project.rootPath, directoryHint: .isDirectory)
            draftWithoutProject = false
        }
    }

    /// Send in the draft: starts the session with the draft as its initial prompt. An empty draft starts nothing.
    func startDraft() {
        guard canStartDraft, let choice = selectedAgent, let agent = record(for: choice) else { return }
        let retry = abandonedStart
        let form = draftForm
        let project = selectedDirectory
        let hints = draftHints
        guard
            let owner = start(
                directory: draftWithoutProject ? nil : project,
                inProjectFolder: draftInProjectFolder,
                agent: agent,
                initialPrompt: draft,
                configHints: hints
            )
        else { return }
        if let retry {
            // Consume the failed attempt once, even if a second window shows it.
            retry.initialDraft = nil
            Task { await sessions.end(retry) }
        } else {
            newDraft = LiveSession.LaunchDraft()
            newDraft.directory = form.directory
            newDraft.agent = form.agent
        }
        // Freeze the effective defaults too. Another session can change them before startup fails.
        form.directory = project
        form.agent = choice
        form.error = nil
        owner.initialDraft = form
        owner.onInitialPromptSubmitted = { [catalog] in catalog?.remember(choice) }
    }

    /// The first message of the session that starts in this window, until its own transcript shows it: the detail
    /// column shows it as the transcript's only row (ADR-0040's amendment of 2026-11-07).
    var heldPrompt: PromptDraft? {
        guard !closed, !showingSetup, restored == nil, owner?.isLive == true, let prompt = owner?.initialPrompt,
            displayed?.transcript.items.isEmpty ?? true
        else { return nil }
        return prompt
    }

    /// The failed form is editable in place, including when there was no session record yet.
    var abandonedStart: LiveSession? {
        guard !closed, !showingSetup, !isLoadingHistory, restored == nil, let owner,
            case .ended = owner.state, owner.initialDraft != nil
        else { return nil }
        return owner
    }

    /// Drop stale picks without moving the shared retry form into an observing window.
    func prepareRetry() {
        guard let form = abandonedStart?.initialDraft else { return }
        form.config = form.config.filter { pick in
            draftPills.contains { $0.id == pick.key && draftValue(of: $0) == pick.value }
        }
    }

    func discardFailedStart(_ failed: LiveSession) async {
        guard failed === abandonedStart else { return }
        failed.initialDraft = nil
        self.owner = nil
        showLive()
        showingSetup = true
        await sessions.end(failed)
    }
    /// Continues the displayed session, or shows the owner that already has it live (ADR-0017, ADR-0026).
    /// A session the user talks to again is not archived: Continue clears `archivedAt` (ADR-0044).
    func continueRestored() {
        guard canContinue, let session = displayed?.session, let owner = sessions.resume(session) else { return }
        show(owner)
        if history.first(where: { $0.id == session.id })?.archivedAt != nil {
            Task { await writeArchived(false, of: session.id) }
        }
    }
    func showHistory(_ record: SessionRecord) async {
        guard !closed else { return }
        showingSetup = false
        selectedHistoryID = record.id
        if let live = sessions.owner(of: record.id) { return show(live) }
        let token = UUID()
        selection = token
        isLoadingHistory = true
        errorMessage = nil
        defer { if selection == token { isLoadingHistory = false } }
        do {
            let controller = try await SessionController.restore(id: record.id, store: library.store())
            guard selection == token, !closed else { return }
            restored = controller
        } catch { if selection == token { errorMessage = error.localizedDescription } }
    }
    func show(_ owner: LiveSession) {
        guard !closed else { return }
        if showingBoard {
            let id = NavigationTarget.live(owner).id
            if !sidebarQuery.isEmpty && !sidebar.rows.contains(where: { $0.id == id }) { sidebarQuery = "" }
            revealShelf(of: id)
        }
        self.owner = owner; showingSetup = false; showLive()
    }
    func showLive() {
        selectedHistoryID = nil; selection = UUID(); isLoadingHistory = false; restored = nil; errorMessage = nil
    }
    /// The displayed saved session was deleted: the window shows the board (ADR-0046), and the session's view state
    /// goes.
    private func leaveDeletedSession(_ id: UUID) {
        if review?.id == id { review = nil; showingReview = false }
        viewedMarks[id] = nil
        showBoard()
    }
    /// Shows the session board (⌘0, the Overview row); the draft keeps its text for ⇧⌘N.
    func showBoard() {
        guard !closed else { return }
        owner = nil
        showLive()
        showingSetup = true
        showingBoard = true
    }
    /// Detaches the window; its sessions keep running.
    func close() {
        closed = true; selection = UUID(); files.close(); review = nil; showingReview = false; merge = nil
        pullRequestDraft = nil
        sessions.setShown(nil, in: self)
        pendingPush = nil
        watch(nil)
        settleQueueEdit()
    }
}

/// Owns the app's live sessions; AppKit waits for their event writes and process-group cleanup before
/// terminating.
public final class SessionApplicationDelegate: NSObject, NSApplicationDelegate {
    public internal(set) var sessions = SessionManager()
    var catalog = AgentCatalog.shared
    private var terminating = false
    private var attention: SessionAttention?
    private var mcpSocket: MCPSocket?
    var confirmQuit: (Int, Bool) -> Bool = { count, hasEdits in
        let alert = NSAlert()
        alert.messageText = "Quit Agenthesia?"
        var reasons: [String] = []
        if count > 0 {
            reasons.append(
                count == 1
                    ? "1 session is working or needs input. Quitting will end it."
                    : "\(count) sessions are working or need input. Quitting will end them."
            )
        }
        if hasEdits { reasons.append("Quitting will discard unsaved edits to queued messages.") }
        alert.informativeText = reasons.joined(separator: "\n\n")
        let quit = alert.addButton(withTitle: hasEdits ? "Discard Edits and Quit" : "Quit")
        let cancel = alert.addButton(withTitle: "Cancel")
        if hasEdits {
            quit.hasDestructiveAction = true
            quit.keyEquivalent = ""
            cancel.keyEquivalent = "\r"
        }
        return alert.runModal() == .alertFirstButtonReturn
    }
    var terminationReply: (NSApplication) -> Void = { $0.reply(toApplicationShouldTerminate: true) }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        sessions.catalog = catalog
        // Notification Center and the helper's socket need an app bundle, so package tests and the CLI never reach
        // them.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        // The agenthesia-mcp helper's socket (ADR-0049); sessions pass the helper to their agents once it listens.
        do {
            let path = MCPSocket.path(dataFolder: AppSupport.directory)
            let sessions = sessions
            mcpSocket = try MCPSocket(path: path, tokens: sessions.mcpTokens) { session, transport in
                await sessions.serveMCP(session: session, over: transport)
            }
            sessions.mcp = MCPEndpoint(
                tokens: sessions.mcpTokens,
                helper: Bundle.main.bundleURL.appending(path: "Contents/Helpers/agenthesia-mcp")
                    .path(percentEncoded: false),
                socket: path
            )
        } catch {
            Logger(subsystem: "io.github.anesthetised.Agenthesia", category: "MCP")
                .error("Cannot listen for agenthesia-mcp: \(error, privacy: .public)")
        }
        let system = SystemAttention()
        let attention = SessionAttention(sessions: sessions, sink: system)
        system.attention = attention
        self.attention = attention
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let hasEdits = SessionWindowModel.hasUnsavedQueueEdits(in: sessions)
        // A merge in saved history has no owner but must finish before the app quits.
        guard hasEdits || !sessions.owners.isEmpty || !sessions.mergingIDs.isEmpty || catalog.signIn != nil else {
            return .terminateNow
        }
        if !terminating {
            let activeCount = sessions.owners.count { [.working, .needsInput].contains($0.activity) }
            guard (activeCount == 0 && !hasEdits) || confirmQuit(activeCount, hasEdits) else { return .terminateCancel }
            terminating = true
            Task {
                await catalog.closeSignInForQuit()
                await sessions.closeAll()
                terminationReply(sender)
            }
        }
        return .terminateLater
    }
}

/// Detaches the window model when its window closes, which stops its file observation.
struct SessionWindowLifetime: NSViewRepresentable {
    let model: SessionWindowModel
    final class View: NSView {
        var model: SessionWindowModel?
        private weak var observedWindow: NSWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== observedWindow else { return }
            if let observedWindow {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSWindow.willCloseNotification,
                    object: observedWindow
                )
            }
            observedWindow = window
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowClosing),
                name: NSWindow.willCloseNotification,
                object: window
            )
        }
        @objc private func windowClosing(_ notification: Notification) { model?.close() }
    }
    func makeNSView(context: Context) -> View { let view = View(); view.model = model; return view }
    func updateNSView(_ view: View, context: Context) {}
}

import AgentRuntime
public import AgenthesiaCore
import AppKit
import Persistence
public import SwiftUI

public struct RootView: View {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.openWindow) private var openWindow
    @State private var model: SessionWindowModel
    /// The window's persisted value: the system restores it after relaunch (ADR-0026).
    @Binding private var target: WindowTarget
    @State private var submitting = false
    @State private var showingLog = false
    /// The window's remembered inspector visibility; `SessionWindowModel.showingInspector` is the working copy.
    @SceneStorage("showingInspector") private var storedInspector = true
    /// The window's remembered shelf states; `SessionWindowModel.workingShelfExpanded` and `settledShelfExpanded` are
    /// the working copies.
    @SceneStorage("sidebar.workingExpanded") private var storedWorkingShelf = true
    @SceneStorage("sidebar.settledExpanded") private var storedSettledShelf = false
    @State private var showingQuickOpen = false
    @State private var fileQuery = ""

    public init(
        sessions: SessionManager,
        catalog: AgentCatalog? = nil,
        target: Binding<WindowTarget> = .constant(.launch)
    ) {
        self.init(model: SessionWindowModel(sessions: sessions, catalog: catalog), target: target)
    }

    init(model: SessionWindowModel, target: Binding<WindowTarget> = .constant(.launch)) {
        _model = State(initialValue: model)
        _target = target
    }

    public var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SessionSidebarColumn(model: model)
                .navigationTitle("Agenthesia")
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
                .toolbar {
                    Button("New Session", systemImage: "plus") { model.showingSetup = true }
                        .disabled(!model.canStart)
                }
        } detail: {
            VStack(spacing: 0) {
                // Stacked, so the draft keeps its size while Send's transition moves its card to the bottom.
                ZStack {
                    if model.showingBoard {
                        SessionBoard(model: model)
                    } else if model.inDraft {
                        SessionDraftView(model: model)
                            .id(ObjectIdentifier(model.draftForm))
                            .transition(DraftSendTransition())
                    } else if model.isLoadingHistory {
                        ProgressView("Loading history…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let session = model.displayed {
                        GeometryReader { geometry in panes(session, size: geometry.size) }
                    } else if let held = model.heldPrompt {
                        GeometryReader { geometry in startingColumn(held, size: geometry.size) }
                    } else if model.owner?.isStarting == true {
                        ContentUnavailableView("Starting session…", systemImage: "bubble.left.and.bubble.right")
                    } else if let edit = QueueEditRecovery(model: model, saving: submitting),
                        let card = ContinueCard.State(
                            status: model.owner?.state == .ended(.closed) ? .closed : .failed,
                            isMerging: false,
                            outcome: nil,
                            canContinue: false
                        )
                    {
                        // Continue ended before it could load a controller for the saved session.
                        ContinueCard(state: card, edit: edit, onContinue: {})
                            .frame(maxWidth: TranscriptColumn.maxWidth).padding()
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    } else {
                        SessionBoard(model: model)
                    }
                }
                if !model.inDraft, model.restored == nil, let diagnostic = model.owner?.diagnostic {
                    Text(diagnostic).font(.caption).foregroundStyle(.secondary).padding(8)
                }
                // Composer errors show above the composer card while it is displayed.
                let composerShown = model.displayed != nil && model.signIn == nil
                if let error = (composerShown ? nil : model.errorMessage)
                    ?? (!model.inDraft && model.restored == nil ? model.owner?.errorMessage : nil)
                {
                    FailureBanner(error, offering: failureActions, perform: perform).padding()
                }
                if showingLog, model.restored == nil, let owner = model.owner {
                    Divider()
                    ScrollView {
                        Text(owner.stderrLog.isEmpty ? "No stderr output." : owner.stderrLog)
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.frame(height: 150)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(model.windowTitle)
            .navigationSubtitle(model.windowSubtitle)
            .toolbar {
                Button("Quick Open", systemImage: "doc.text.magnifyingglass") {
                    fileQuery = ""
                    model.files.setQuery("")
                    showingQuickOpen = true
                }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(model.showingSetup || !filesMatchSession)
                Button(model.showingInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.right") {
                    model.showingInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.showingSetup || model.displayed == nil)
                .help("Show or hide the inspector (⌥⌘I)")
                if let settle = model.toolbarSettle {
                    Button(settle.title, systemImage: settle.systemImage) {
                        Task { await model.endSession() }
                    }.disabled(!model.canEnd)
                }
            }
        }
        .frame(minWidth: 740, minHeight: 500)
        .focusedSceneValue(\.sessionWindow, model)
        .background(SessionWindowLifetime(model: model).frame(width: 0, height: 0))
        // Startup persists the session after assigning its ID; refresh only once that write has settled.
        // Ended sessions move to saved history in every window.
        // A finished discard or merge records its outcome, which every window reads with history.
        .task(
            id: HistoryKey(
                owners: model.sessions.owners.filter { !$0.isStarting }.map(\.sessionID),
                discarding: model.sessions.discardingIDs,
                merging: model.sessions.mergingIDs,
                deleting: model.sessions.deletingIDs
            )
        ) {
            await model.refresh()
        }
        // Notifications lead back to a session through its URL (ADR-0030).
        .onOpenURL { open($0) }
        .handlesExternalEvents(preferring: [], allowing: ["*"])
        // A session in front of the user needs no notification (ADR-0026).
        .onChange(of: model.shownSessionID(appearsActive: appearsActive), initial: true) { _, id in
            model.sessions.setShown(id, in: model)
        }
        // Nor does it pass through done when its turn ends.
        .onChange(of: watchedOwner.map(ObjectIdentifier.init), initial: true) { model.watch(watchedOwner) }
        .onAppear {
            model.showingInspector = storedInspector
            model.workingShelfExpanded = storedWorkingShelf
            model.settledShelfExpanded = storedSettledShelf
        }
        .onChange(of: model.showingInspector) { storedInspector = model.showingInspector }
        .onChange(of: model.workingShelfExpanded) { storedWorkingShelf = model.workingShelfExpanded }
        .onChange(of: model.settledShelfExpanded) { storedSettledShelf = model.settledShelfExpanded }
        .task {
            await model.restore(target)
            target = model.target
        }
        .onChange(of: model.abandonedStart?.id, initial: true) { model.prepareRetry() }
        // Another window retried or discarded the failed attempt this window was showing.
        .onChange(of: model.owner?.initialDraft == nil) {
            guard let owner = model.owner, owner.initialDraft == nil, owner.initialPrompt != nil,
                case .ended = owner.state, !model.showingSetup, model.restored == nil
            else { return }
            model.owner = nil
            model.showingSetup = true
        }
        .onChange(of: model.target) { target = model.target }
        .task(id: model.filesSession?.id) { await model.attachSessionFiles() }
        .onChange(of: model.displayed?.fileRevision) { model.files.invalidate() }
        .onChange(of: model.displayed?.session.id) {
            model.closeFind(); showingQuickOpen = false; fileQuery = ""
            model.review = nil; model.showingReview = false
        }
        .onChange(of: model.queueEdits, initial: true) { model.settleQueueEdit() }
        .dismissalConfirmationDialog("Discard unsaved queue edits?", shouldPresent: model.hasUnsavedQueueEdits) {
            Button("Keep Editing", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Discard Edits and Close", role: .destructive) {}
        } message: {
            Text("Closing this window discards your edits. The original queued messages may be sent.")
        }
        .onChange(of: model.files.sessionID) {
            if model.review?.id != model.files.sessionID { model.review = nil }
        }
        .onChange(of: fileQuery) { model.files.setQuery(fileQuery) }
        .modifier(SessionAlerts(model: model))
        .modifier(PullRequestFlow(model: model))
        .sheet(isPresented: $showingQuickOpen) {
            let id = model.files.sessionID
            QuickOpen(
                query: $fileQuery,
                paths: model.files.matches,
                isLoading: model.files.isLoadingIndex || model.files.isSearching,
                error: model.files.indexError,
                onSelect: { path in
                    guard model.files.query == fileQuery, model.files.matches.contains(path) else { return }
                    openFile(path, for: id)
                },
                onDismiss: { showingQuickOpen = false }
            )
        }
        .sheet(item: $model.signInTerminal) { terminal in
            SignInTerminalSheet(terminal: terminal) { model.signInTerminal = nil }
        }
        .sheet(item: $model.merge) { request in
            MergeSheet(request: request) { Task { await model.confirmMerge(request) } }
        }
    }

    private struct HistoryKey: Equatable {
        let owners: [UUID?]
        let discarding: Set<UUID>
        let merging: Set<UUID>
        let deleting: Set<UUID>
    }

    private func open(_ url: URL) {
        guard let opened = WindowTarget(url: url) else { return }
        let windows = NSApp.windows.count { $0.isVisible && $0.canBecomeMain }
        Task {
            await model.activate(opened, isBlank: model.draft.isEmpty, windowCount: windows) { openWindow(value: $0) }
            target = model.target
        }
    }

    private var watchedOwner: LiveSession? { model.watchedOwner(appearsActive: appearsActive) }

    private var filesMatchSession: Bool {
        model.files.root != nil && model.files.sessionID == model.displayed?.session.id
    }

    /// Empty until the file pane's index belongs to the displayed session.
    private func pathIndex(for session: SessionController) -> TranscriptPathIndex {
        guard filesMatchSession, let root = model.files.root else { return TranscriptPathIndex() }
        return TranscriptPathIndex(
            paths: model.files.indexedPaths,
            roots: [root.path(percentEncoded: false), session.session.workingDirectory],
            revision: model.files.indexRevision
        )
    }

    /// The transcript, the file pane or the review pane, and the inspector side by side. Widths are computed from
    /// the column's width (`DetailPanes`) instead of an `HSplitView`, whose split view kept stale divider positions
    /// when a pane appeared or the window shrank (ADR-0039, amendment 2026-10-30).
    private func panes(_ session: SessionController, size: CGSize) -> some View {
        let width = size.width
        let review = model.isReviewShown ? model.review : nil
        let panes = DetailPanes(
            width: width,
            filePane: review != nil || (filesMatchSession && model.files.selectedPath != nil),
            inspector: model.showingInspector
        )
        let widths = panes.widths(
            filePane: review != nil ? model.reviewWidth : model.filePaneWidth,
            inspector: model.inspectorWidth
        )
        return HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let held = model.heldPrompt {
                    HeldTranscript(prompt: held)
                } else {
                    // A finished turn's Done mark clears once its end was on screen in an active window.
                    LiveTranscript(
                        session: session,
                        pathIndex: pathIndex(for: session),
                        originLabel: model.sessions.originLabel,
                        find: model.find,
                        unseenResult: model.unseenResult(appearsActive: appearsActive),
                        onResultShown: { [weak owner = model.owner] in owner?.markSeen(reaching: $0) },
                        jumpRequests: model.jumpRequests,
                        onPositionChange: { [weak model] in model?.endPosition = $0 }
                    ) {
                        openFile($0.path, line: $0.line, for: $1)
                    }
                    .id(session.session.id)
                    .overlay(alignment: .topTrailing) {
                        if model.find.isOpen { TranscriptFindBar(model: model) }
                    }
                    .overlay(alignment: .bottom) {
                        if model.endPosition == .newBelow { NewResponseButton(action: model.jumpToLatest) }
                    }
                }
                if let signIn = model.signIn {
                    SignInPanel(
                        agentName: model.owner?.agentName ?? "the agent",
                        signIn: signIn,
                        continuing: session.session.agentSessionID != nil,
                        onSignIn: model.signIn(with:),
                        onCancel: model.cancelSignIn
                    )
                } else {
                    composer(session, height: size.height)
                }
            }.frame(width: widths.transcript)
            if panes.showsFilePane {
                Group {
                    if let review {
                        SessionReviewPane(review: review, files: model.files, model: model, height: size.height)
                    } else {
                        SessionFilePane(files: model.files) { openFile($0, line: $1, for: $2) }
                    }
                }
                .frame(width: widths.filePane)
                .overlay(alignment: .leading) {
                    PaneDivider(width: widths.filePane) {
                        let width = max($0, DetailPanes.filePaneMinWidth)
                        if review != nil { model.reviewWidth = width } else { model.filePaneWidth = width }
                    }
                }
            }
            if panes.showsInspector {
                SessionInspector(model: model, showingLog: $showingLog) { openFile($0, for: $1) }
                    .frame(width: widths.inspector)
                    .overlay(alignment: .leading) {
                        PaneDivider(width: widths.inspector) {
                            model.inspectorWidth = min(
                                max($0, DetailPanes.inspectorMinWidth),
                                DetailPanes.inspectorMaxWidth
                            )
                        }
                    }
            }
        }
        .frame(width: width)
    }

    /// The detail column of a session that is starting and has no controller yet: the first message, the status line
    /// and the `Starting…` card. The columns are those of `panes`, so the message does not move when the transcript
    /// replaces it; the inspector's width stays empty until the session exists.
    private func startingColumn(_ held: PromptDraft, size: CGSize) -> some View {
        let widths = DetailPanes(width: size.width, filePane: false, inspector: model.showingInspector)
            .widths(filePane: model.filePaneWidth, inspector: model.inspectorWidth)
        return HStack(spacing: 0) {
            VStack(spacing: 0) {
                HeldTranscript(prompt: held)
                startingCard
            }.frame(width: widths.transcript)
            Spacer(minLength: 0)
        }
        .frame(width: size.width)
    }

    /// The status line and the card that stands for the composer while the session starts.
    private var startingCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let line = model.owner?.startLine { StartingLine(text: line) }
            if let state = ContinueCard.State(status: .starting, isMerging: false, outcome: nil, canContinue: false) {
                ContinueCard(state: state, onContinue: {})
            }
        }
        .frame(maxWidth: TranscriptColumn.maxWidth)
        .padding(.horizontal, 16).padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    /// What a failure banner can do here. Reconnecting is the Continue card's button, so the banner has no Retry.
    private let failureActions: Set<SessionFailure.Action> = [.agentLog, .newSession, .manageAgents]

    private func perform(_ action: SessionFailure.Action) {
        switch action {
        case .agentLog: showingLog = true
        case .newSession: model.showingSetup = true
        case .manageAgents: break  // A Settings link in the banner.
        }
    }

    private func openFile(_ path: String, line: Int? = nil, for id: UUID?) {
        guard let id, model.displayed?.session.id == id, model.files.sessionID == id else { return }
        showingQuickOpen = false
        // The file takes the slot; the review keeps its state for ⌃⌘R (ADR-0041).
        model.showingReview = false
        Task {
            guard model.displayed?.session.id == id, !model.closed else { return }
            await model.files.open(path: path, line: line, in: id)
        }
    }

    /// The docked permission card, failures, the status line, and the composer card or the Continue card; `height` is
    /// the column's.
    private func composer(_ session: SessionController, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PermissionDock(session: session, maxHeight: 0.4 * height)
            if let error = model.errorMessage {
                FailureBanner(error, offering: failureActions, perform: perform)
            } else if let failure = session.configError ?? session.queueError {
                FailureBanner(failure, offering: failureActions, perform: perform)
            }
            if session.modeChangedDuringTurn {
                ComposerNote(text: "The agent decides when the new mode applies; some apply it from the next turn.")
            }
            if session.isModeDeferred {
                ComposerNote(text: "The agent did not change the mode during the turn; it changes from the next turn.")
            }
            if model.heldPrompt != nil, let line = model.owner?.startLine { StartingLine(text: line) }
            if let startedAt = session.turnStartedAt {
                WorkingTimeLine(
                    startedAt: startedAt,
                    waiting: !session.pendingPermissions.isEmpty || !session.pendingInputs.isEmpty,
                    plan: PlanProgress(session.transcript.plan)
                )
            }
            if let card = ContinueCard.State(
                status: session.status,
                isMerging: session.isMerging,
                outcome: model.outcome(of: session.session.id),
                canContinue: model.canContinue
            ) {
                // What Continue brings back (ADR-0039): the retained queue and the last confirmed settings.
                if card.showsContinue, !session.queuedPrompts.isEmpty {
                    PromptQueue(
                        session: session,
                        editable: false,
                        caption: "Queue stays paused after Continue",
                        onEdit: { _ in },
                        onError: { _ in }
                    )
                }
                ContinueCard(
                    state: card,
                    settings: card.showsContinue ? ContinueCard.settingsLine(session.transcript.configOptions) : nil,
                    edit: QueueEditRecovery(model: model, saving: submitting),
                    onContinue: model.continueRestored
                )
            } else {
                editorCard(session)
                    .disabled(model.sessions.isDiscarding(session.session.id))
            }
        }
        .frame(maxWidth: TranscriptColumn.maxWidth)
        .padding(.horizontal, 16).padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    private func editorCard(_ session: SessionController) -> some View {
        let form = model.dockedInput(session)
        return VStack(alignment: .leading, spacing: 8) {
            // A new identity per form resets the dock and announces its first step.
            if let form { InputDock(form: form).id(form.input.id) }
            if !session.queuedPrompts.isEmpty {
                PromptQueue(
                    session: session,
                    editable: !submitting,
                    editingID: model.composer.editingQueueID,
                    onEdit: editQueuedPrompt,
                    onError: { model.errorMessage = $0.localizedDescription }
                )
            }
            if model.composer.editingQueueID != nil, form == nil {
                let conflict = model.composer.conflicts(with: session.queuedPrompts)
                if conflict {
                    Text("Another window changed this message. Either choice allows the saved version to be sent.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if conflict {
                        Button("Keep as Draft") { model.composer.keepEditAsDraft(.changed) }.disabled(submitting)
                    } else {
                        Text("Editing queued message · Return saves").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    // A Save in flight would write the cancelled text afterwards.
                    Button("Cancel Edit") { model.composer.finishEditing() }.disabled(submitting)
                }
            } else if let left = model.composer.editLeftQueue, form == nil {
                Text(left.line).font(.caption).foregroundStyle(.secondary)
            }
            // While a form waits, the text is its answer and the draft waits in `model.composer` (#326).
            ComposerInput(
                text: form.map { form in
                    Binding {
                        form.text
                    } set: {
                        form.text = $0
                    }
                }
                    ?? Bindable(model).composer.message.text,
                attachments: form == nil ? Bindable(model).composer.message.attachments : .constant([]),
                commands: form == nil ? session.transcript.commands : [],
                isEnabled: !submitting,
                onSubmit: submit,
                onAttachments: { model.attach($0, to: session) },
                attachmentsEditable: model.composer.editingQueueID == nil && form == nil,
                onRecall: recallQueuedPrompt,
                onStop: { Task { await model.stop() } },
                focusRequests: model.composerFocusRequests,
                insertion: model.composerInsertion,
                form: form
            )
            composerControls(session, form: form)
        }
        .padding(12)
        .background(.bar, in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.separator) }
        .dropDestination(
            for: ComposerAttachment.self,
            isEnabled: model.composer.editingQueueID == nil && !submitting && form == nil
        ) { items, _ in
            guard !submitting else { return }
            model.attach(items, to: session)
        }
    }

    /// The card's bottom row: attach and the session's settings, then the round Send/Stop button.
    private func composerControls(_ session: SessionController, form: DockedInput?) -> some View {
        HStack(spacing: 8) {
            Button("Attach Files…", systemImage: "paperclip", action: chooseAttachments)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .help("Attach files or folders (⇧⌘A)")
                .disabled(model.composer.editingQueueID != nil || submitting || form != nil)
            SessionConfigControls(session: session).id(session.session.id)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let usage = ContextUsage(session.transcript.usage) { ContextRing(usage: usage) }
            let turnActive =
                session.status == .running || session.status == .stopping || !session.pendingInputs.isEmpty
            let action = ComposerPrimaryAction(
                turnActive: turnActive,
                hasDraft: hasDraft,
                editingQueued: model.composer.editingQueueID != nil,
                idleWithEmptyQueue: session.canSendDraftImmediately,
                answering: form?.isLast
            )
            let disabled =
                switch action {
                case .stop: session.status == .stopping && session.queuePaused
                case .next, .answer: form?.canAdvance != true
                case .save:
                    !hasDraft || submitting || session.isChangingConfig
                        || model.composer.conflicts(with: session.queuedPrompts)
                default: !hasDraft || submitting || session.isChangingConfig
                }
            Menu("Send options", systemImage: "chevron.down") {
                Button(ComposerPrimaryAction.sendNowTitle(hasDraft: hasDraft, turnActive: turnActive)) {
                    submit(.now)
                }.keyboardShortcut(
                    .return,
                    modifiers: .command
                )
                .disabled(
                    (!hasDraft && session.queuedPrompts.isEmpty) || submitting || model.composer.editingQueueID != nil
                        || session.isChangingConfig || form != nil
                )
                Button("Send Whole Queue Now") { submit(.allNow) }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(
                        (!hasDraft && session.queuedPrompts.isEmpty) || submitting
                            || model.composer.editingQueueID != nil
                            || session.isChangingConfig || form != nil
                    )
                if model.canStop {
                    Divider()
                    Button("Stop Turn") { Task { await model.stop() } }
                }
            }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            Button {
                switch action {
                case .stop: Task { await model.stop() }
                case .next, .answer: form?.advance()
                default: send()
                }
            } label: {
                if action.showsTitle {
                    Label(action.title, systemImage: action.symbol)
                } else {
                    Label(action.title, systemImage: action.symbol).labelStyle(.iconOnly)
                }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(action.showsTitle ? .capsule : .circle)
            .help(action.help)
            .disabled(disabled)
        }
    }

    private var hasDraft: Bool {
        !model.composer.message.isEmpty
    }

    private func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = model.owner?.workingDirectory
        if panel.runModal() == .OK { ComposerInput.add(panel.urls, to: &model.composer.message.attachments) }
    }

    private func send() { submit(.whenReady) }

    private func submit(_ intent: SessionController.SubmissionIntent) {
        // While a form waits, Return answers it and never queues; nothing is sent now (#326).
        if let form = model.displayed.flatMap(model.dockedInput) {
            if intent == .whenReady { form.advance() }
            return
        }
        guard model.composer.editingQueueID == nil || intent == .whenReady else { return }
        guard model.restored == nil, !submitting, let owner = model.owner,
            let session = owner.controller, !session.isChangingConfig,
            [.idle, .running, .stopping].contains(session.status),
            hasDraft || (intent != .whenReady && !session.queuedPrompts.isEmpty),
            !model.composer.conflicts(with: session.queuedPrompts)
        else { return }
        let id = session.session.id
        let draft = model.composer
        model.errorMessage = nil
        submitting = true
        Task {
            defer { submitting = false }
            if draft.editingQueueID != nil {
                await model.saveQueueEdit(draft, in: session)
            } else if await owner.submit(draft.message.text, attachments: draft.message.attachments, intent: intent) {
                // Acceptance is durable; a failed append leaves the composed draft intact. The window may show another
                // session by now, so this clears the draft that was sent.
                model.composerDrafts[id] = nil
            }
        }
    }

    private func editQueuedPrompt(_ entry: QueuedPrompt) {
        guard !submitting, model.composer.editingQueueID == nil, model.displayed.flatMap(model.dockedInput) == nil
        else { return }
        model.composer.edit(entry)
    }

    private func recallQueuedPrompt() {
        guard model.composer.message == PromptDraft(), let entry = model.displayed?.queuedPrompts.last else { return }
        editQueuedPrompt(entry)
    }

    static func launchCommand(executable: String, arguments: String) -> (executable: String, arguments: [String]) {
        let path = (executable.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        return (path, arguments.split(separator: "\n").map(String.init))
    }
}

#Preview { RootView(sessions: SessionManager()) }

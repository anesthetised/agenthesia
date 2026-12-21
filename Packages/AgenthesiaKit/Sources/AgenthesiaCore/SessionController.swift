public import ACP
public import Foundation
import JSONRPC
import Observation
public import Persistence

/// One live session. The caller owns the process and passes its connection using this controller as delegate.
/// Call `publishTranscript()` from the view's display link; terminal states always publish immediately.
@MainActor @Observable
public final class SessionController: ACP.AgentConnectionDelegate {
    public enum Status: Equatable, Sendable {
        case ready, starting, idle, running, stopping, readOnly, failed, closed
    }

    /// A request awaiting the user's choice, oldest first. Its transcript row carries the tool context.
    public struct PendingPermission: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let options: [ACP.PermissionOption]
        /// What the agent wants to do, as named when it asked.
        public let toolTitle: String?
        /// The sidebar follows the latest title, even when the request named the call only by ID.
        public var callTitle: String? { toolCall.title.isEmpty ? nil : toolCall.title }
        /// A stale action stays stale even if the agent later restores the original command.
        package private(set) var operationID = UUID()
        /// The operation as recorded so far, including updates that arrive while the session is in the background.
        public internal(set) var toolCall: ACP.ToolCall {
            didSet { operationID = UUID() }
        }
    }

    /// A committed form awaiting an answer, oldest first. Draft values belong to the view.
    public struct PendingInput: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let request: ACP.ElicitationRequest
    }

    public enum SessionError: Error, Equatable {
        case invalidState
        case queueEditConflict
        case emptyPrompt
        case missingRawNotification
        case startupBufferFull
        case sessionNotFound
        case unsupportedAdditionalDirectories
        /// The agent can neither resume nor load sessions.
        case cannotReopen
        /// The agent answered the session request with `-32000`; sign in, then `retry` or start again (ADR-0033).
        case authenticationRequired
        /// The agent refused a change picked during the turn, so the prompt was not sent; `configError` says why.
        case configRefused
    }

    /// A mode or model hint the agent no longer offers or refused: the start fails and the draft returns (ADR-0040).
    public struct HintRejected: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    public private(set) var isChangingConfig = false
    /// Changes picked during a turn, one per option, applied in the agent's order when the turn has ended and before
    /// the next prompt (ADR-0019's amendment). Not stored: after a relaunch the confirmed values stand.
    public private(set) var pendingConfig: [ACP.ConfigOptionID: ACP.ConfigValue] = [:]
    /// Why the last settings change failed; it stays until the next change starts.
    public private(set) var configError: SessionFailure?
    /// The agent confirmed a mode change while this turn runs; when it applies is the agent's choice. Not stored.
    public private(set) var modeChangedDuringTurn = false
    /// The agent refused a mode change during the turn, so it waits for the next turn like any other option.
    public var isModeDeferred: Bool {
        (status == .running || status == .stopping)
            && transcript.configOptions.contains { $0.category == .mode && pendingConfig[$0.id] != nil }
    }
    /// A merge is committing the worktree; no turn starts meanwhile (ADR-0032).
    public private(set) var isMerging = false
    public enum SubmissionIntent: Equatable, Sendable { case whenReady, now, allNow }
    public enum Disposition: Equatable, Sendable {
        case started, queued, held, refused(String)
    }

    public var queuedPrompts: [QueuedPrompt] { transcript.queuedPrompts }
    public private(set) var queuePaused = false
    /// A failed log cannot safely record a second write. Keep its cause for the live banner.
    private var unrecordedDrainError: SessionFailure?
    public var queueError: SessionFailure? { unrecordedDrainError ?? transcript.queueError }
    /// Queued messages open for editing in windows (#390). While any is open, no turn's end drains the queue; closing
    /// the last one drains it as that would have. Not stored: an edit lives only as long as its window.
    public private(set) var queueEdits = 0
    /// The minute of the last event written to the log (ADR-0039), for the sidebar's time. It changes at most
    /// once a minute, because `enqueue` runs for every streamed batch and the row has no use for finer resolution.
    public private(set) var lastActivity: Date?
    /// Turns that ended on their own, not by Stop; the sidebar compares it with what the user has seen.
    public private(set) var completedTurns = 0
    /// The transcript's last item when such a turn last ended: where its result ends (ADR-0026's amendment).
    public private(set) var lastResultItem: Int64?
    public private(set) var status: Status = .ready {
        didSet {
            switch status {
            case .running: if turnStartedAt == nil { turnStartedAt = .now }
            case .stopping: break
            default:
                turnStartedAt = nil
                modeChangedDuringTurn = false
            }
        }
    }
    /// When the running turn began; kept while stopping, nil otherwise. Not persisted.
    public private(set) var turnStartedAt: Date?
    public private(set) var transcript = TranscriptState()
    /// Observed separately so window chrome does not re-render on every published transcript frame.
    public private(set) var title: String?
    public var errorMessage: String? { failure.map { String(describing: $0) } }
    public private(set) var session: SessionRecord
    public private(set) var profile: ACP.AgentProfile?
    public private(set) var pendingInputs: [PendingInput] = []
    public private(set) var pendingPermissions: [PendingPermission] = []
    /// Successful ACP writes invalidate file browsing without waiting for FSEvents delivery.
    public private(set) var fileRevision: UInt64 = 0
    /// Explicit roots for this launch; read-only history never re-enables filesystem access.
    public let additionalDirectories: [String]
    @ObservationIgnored var fileSystem: SessionFileSystem?
    /// Receives each confirmed list of settings once it is recorded, and the agent's list when a hint fails the
    /// start, so `AgentCatalog` can keep them as the next draft's hints (ADR-0040).
    @ObservationIgnored public var onConfigOptions: (([ACP.ConfigOption]) -> Void)?
    /// Passed to the agent in `session/new`, `session/load` and `session/resume`: the agenthesia server (ADR-0049).
    @ObservationIgnored public var mcpServers: [ACP.MCPServer] = []
    /// Receives the end of every turn this controller starts, right after it is recorded (#356).
    @ObservationIgnored var onTurnEnded: ((TurnEnd) -> Void)?

    func fileDidChange() { fileRevision &+= 1 }

    @ObservationIgnored var startupTimeout = AgentLaunch.timeout
    private var failure: (any Error)?
    @ObservationIgnored private let store: PersistenceStore
    /// Supplied by the receiver's owner. An unknown parent never has steering rights.
    private let parentSessionID: UUID?
    /// The session's append chain, shared with the other writers of its log (#355).
    @ObservationIgnored let log: SessionLog
    @ObservationIgnored private var connection: (any ACP.AgentConnection)?
    @ObservationIgnored private var reduced = TranscriptState()
    @ObservationIgnored private var tail: Task<Void, any Error>?
    @ObservationIgnored private var configTask: Task<Void, any Error>?
    @ObservationIgnored private var turnTask: Task<Void, any Error>?
    @ObservationIgnored private var stopTask: Task<Void, any Error>?
    @ObservationIgnored private var turnID: UUID?
    /// Tools that start work need a running turn, never one being stopped or already committed.
    var runningTurnID: UUID? { status == .running ? turnID : nil }
    @ObservationIgnored private var queueTask: Task<Void, any Error>?
    @ObservationIgnored private var steering = false
    @ObservationIgnored private var injectionTask: Task<Bool, any Error>?
    @ObservationIgnored private var stopGeneration = 0
    @ObservationIgnored private var promptStarted = false
    // An injection may be acknowledged after the turn's prompt was rejected and paused the queue.
    @ObservationIgnored private var promptRejected = false
    @ObservationIgnored private var recording = false
    @ObservationIgnored private var startupUpdates: [(ACP.SessionID, ACP.SessionUpdate, Data)] = []
    @ObservationIgnored private var startupBytes = 0
    /// Applied after `session/new` and before the record exists (ADR-0040), each with the wanted current value.
    @ObservationIgnored private let configHints: [ACP.ConfigOption]
    /// The list the latest hint's response confirmed.
    @ObservationIgnored private var hintedOptions: [ACP.ConfigOption] = []
    @ObservationIgnored private var inputCloseWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var inputGeneration: UInt64 = 0
    @ObservationIgnored private var inputs: [UUID: Input] = [:]
    @ObservationIgnored private var permissions: [UUID: Permission] = [:]
    // Internal seam for deterministic disk-failure and suspended-write tests; production uses the store.
    @ObservationIgnored var createSession: @Sendable (SessionRecord) async throws -> Void
    @ObservationIgnored var appendEvents: @Sendable ([NewEvent], UUID) async throws -> [StoredEvent]

    /// The project and agent install must already exist. The draft session is inserted after session/new succeeds
    /// and the `configHints` were applied: the draft's model and effort and a mode picked in it (ADR-0040). `log` is
    /// the session's log from `SessionManager`; without one the controller is its only writer.
    public convenience init(
        session: SessionRecord,
        store: PersistenceStore,
        additionalDirectories: [String] = [],
        configHints: [ACP.ConfigOption] = []
    ) {
        self.init(
            session: session,
            store: store,
            log: nil,
            additionalDirectories: additionalDirectories,
            configHints: configHints
        )
    }

    init(
        session: SessionRecord,
        store: PersistenceStore,
        log: SessionLog?,
        parentSessionID: UUID? = nil,
        additionalDirectories: [String] = [],
        configHints: [ACP.ConfigOption] = []
    ) {
        self.session = session
        self.parentSessionID = parentSessionID
        self.store = store
        self.log = log ?? SessionLog(sessionID: session.id, store: store)
        self.additionalDirectories = additionalDirectories
        self.configHints = configHints
        createSession = { try await store.createSession($0) }
        appendEvents = { try await store.append($0, to: $1) }
        self.log.controller = self
    }

    public func start(connection: any ACP.AgentConnection, client: ACP.Implementation) async throws {
        guard status == .ready else { throw SessionError.invalidState }
        try await open(connection: connection, client: client)
    }

    /// Reattaches a saved session from `history(id:store:)` (ADR-0017). Writes nothing unless the agent accepts.
    public func reopen(connection: any ACP.AgentConnection, client: ACP.Implementation) async throws {
        guard status == .ready, session.agentSessionID != nil else { throw SessionError.invalidState }
        try await open(connection: connection, client: client)
    }

    /// Repeats the session request of a start or reopen that required sign-in, on the same connection, after
    /// the caller authenticated it (ADR-0033). A terminal sign-in starts a new connection with `start` or
    /// `reopen` instead.
    public func retry() async throws {
        guard status == .ready, connection != nil, profile != nil else { throw SessionError.invalidState }
        try await open(connection: nil, client: nil)
    }

    /// Initializes `connection` when given, then creates the remote session, or reopens it when the record
    /// already has its agent's id. `-32000` from that request leaves the controller ready, having written
    /// nothing, and throws ``SessionError/authenticationRequired``.
    private func open(connection: (any ACP.AgentConnection)?, client: ACP.Implementation?) async throws {
        status = .starting
        do {
            if let connection, let client {
                self.connection = connection
                profile = nil
                let profile = try await AgentLaunch.initialize(connection, client: client, timeout: startupTimeout)
                guard status == .starting else { throw SessionError.invalidState }
                self.profile = profile
                guard additionalDirectories.isEmpty || profile.acceptsAdditionalDirectories else {
                    throw SessionError.unsupportedAdditionalDirectories
                }
            }
            guard let connection = self.connection, let profile else { throw SessionError.invalidState }
            do {
                if let agentID = session.agentSessionID {
                    try await reopenRemote(agentID, connection: connection)
                } else {
                    try await createRemote(connection: connection, profile: profile)
                }
            } catch let error as RPCError where error.code == RPCError.authRequiredCode && status == .starting {
                status = .ready
                startupUpdates.removeAll()
                startupBytes = 0
                throw SessionError.authenticationRequired
            }
        } catch SessionError.authenticationRequired {
            throw SessionError.authenticationRequired
        } catch {
            if status == .closed, failure == nil { throw CancellationError() }
            throw await fail(error)
        }
    }

    private func createRemote(connection: any ACP.AgentConnection, profile: ACP.AgentProfile) async throws {
        let remote = try await AgentLaunch.request("session/new", on: connection, timeout: startupTimeout) {
            [cwd = session.workingDirectory, additionalDirectories, mcpServers] in
            try await connection.newSession(
                cwd: cwd,
                additionalDirectories: additionalDirectories,
                mcpServers: mcpServers
            )
        }
        guard status == .starting else { throw SessionError.invalidState }
        let options = try await applyHints(to: remote.configOptions, in: remote.sessionId, connection: connection)
        session.agentSessionID = remote.sessionId
        session.protocolVersion = profile.protocolVersion
        do {
            try await createSession(session)
        } catch {
            failure = failure ?? error
            throw error
        }
        guard status == .starting else { throw SessionError.invalidState }
        let started = try SessionEvent.started(configOptions: options).storedEvent()
        try await begin { [started] }
    }

    /// Sets each hint whose value differs from the agent's, one at a time in the agent's order; each response is the
    /// complete list the next hint is checked against (ADR-0040). Config notifications buffered before a response
    /// are superseded by it and not recorded, so the started event holds what the agent confirmed last.
    private func applyHints(
        to reported: [ACP.ConfigOption],
        in agentID: ACP.SessionID,
        connection: any ACP.AgentConnection
    ) async throws -> [ACP.ConfigOption] {
        let order = reported.map(\.id)
        let hints = configHints.sorted { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
        var options = reported
        for hint in hints {
            guard case .select(let wanted, let choices) = hint.value else { continue }
            let name = choices.allOptions.first { $0.value == wanted }?.name ?? wanted
            guard let option = options.first(where: { $0.id == hint.id }),
                case .select(let current, let offered) = option.value,
                offered.allOptions.contains(where: { $0.value == wanted })
            else { throw rejectHint("The agent does not offer “\(name)” any more.", options: options) }
            guard current != wanted else { continue }
            do {
                try await connection.setConfigOption(hint.id, to: .select(wanted), in: agentID) { @MainActor in
                    self.hintedOptions = $0
                    self.startupUpdates.removeAll { if case .configOptions = $0.1 { true } else { false } }
                }
            } catch let error as RPCError where error.code != RPCError.authRequiredCode && status == .starting {
                throw rejectHint("The agent did not accept “\(name)”: \(error.message)", options: options)
            }
            guard status == .starting else { throw SessionError.invalidState }
            options = hintedOptions
        }
        return options
    }

    /// The rejected start still confirmed `options`, which become the next draft's hints.
    private func rejectHint(_ message: String, options: [ACP.ConfigOption]) -> HintRejected {
        onConfigOptions?(options)
        return HintRejected(description: message)
    }

    private func reopenRemote(_ agentID: ACP.SessionID, connection: any ACP.AgentConnection) async throws {
        let reopened = try await connection.reopenSession(
            agentID,
            cwd: session.workingDirectory,
            additionalDirectories: additionalDirectories,
            mcpServers: mcpServers
        )
        guard status == .starting else { throw SessionError.invalidState }
        let state: ACP.SessionState
        let method: SessionEvent.ReopenMethod
        switch reopened {
        case .resumed(let resumed): (state, method) = (resumed, .resume)
        case .loaded(let loaded): (state, method) = (loaded, .load)
        case .unavailable: throw SessionError.cannotReopen
        }
        // Close what an earlier run left open, so the new baseline starts with no turn or request pending. It is
        // built in its write, after whatever another writer appended while the agent reopened the session, also one
        // that wrote to the store past the log.
        try await begin { [self] in
            try await load()
            var events: [NewEvent] = []
            if let turn = reduced.activeTurn {
                events.append(
                    try SessionEvent.failed(id: turn, message: "Interrupted: Agenthesia stopped during this turn.")
                        .storedEvent()
                )
            }
            for id in reduced.unansweredPermissions {
                events.append(try SessionEvent.permissionResolved(id: id, outcome: .cancelled).storedEvent())
            }
            queuePaused = !reduced.queuedPrompts.isEmpty
            events.append(try SessionEvent.queuePaused(queuePaused).storedEvent())
            for id in reduced.unansweredInputs {
                events.append(try SessionEvent.inputResolved(id: id, response: .init(action: .cancel)).storedEvent())
            }
            events.append(try SessionEvent.reopened(configOptions: state.configOptions, method: method).storedEvent())
            return events
        }
    }

    /// Enqueues the baseline and all early updates without yielding, before accepting live writes.
    private func begin(_ baseline: @escaping @MainActor () async throws -> [NewEvent]) async throws {
        var updates: [NewEvent] = []
        for (id, update, raw) in startupUpdates where id == session.agentSessionID {
            updates += try updateEvents(update, raw: raw).events
        }
        startupUpdates.removeAll()
        startupBytes = 0
        recording = true
        let task = enqueue { try await baseline() + updates }
        do { try await task.value } catch { throw await fail(error) }
        guard status == .starting else { throw SessionError.invalidState }
        status = .idle
        publishTranscript()
    }

    /// Reads history in bounded pages into a read-only controller. Does not contact the agent.
    public static func restore(id: UUID, store: PersistenceStore) async throws -> SessionController {
        let controller = try await history(id: id, store: store)
        controller.status = .readOnly
        controller.publishTranscript()
        return controller
    }

    /// Reads history in bounded pages into a controller that can `reopen` the session.
    public static func history(
        id: UUID,
        store: PersistenceStore,
        additionalDirectories: [String] = []
    ) async throws -> SessionController {
        try await history(id: id, store: store, log: nil, additionalDirectories: additionalDirectories)
    }

    /// Reads history like `history(id:store:additionalDirectories:)`, for a controller that writes through `log`.
    static func history(
        id: UUID,
        store: PersistenceStore,
        log: SessionLog?,
        additionalDirectories: [String] = []
    ) async throws -> SessionController {
        guard let session = try await store.session(id: id) else { throw SessionError.sessionNotFound }
        let controller = SessionController(
            session: session,
            store: store,
            log: log,
            additionalDirectories: additionalDirectories
        )
        // A step of the log, so no other writer appends while the history loads.
        try await controller.log.run { try await controller.load() }.value
        controller.queuePaused = !controller.reduced.queuedPrompts.isEmpty || controller.reduced.queuePaused
        controller.publishTranscript()
        return controller
    }

    /// Changes a setting while idle, and during a turn the mode at once and any other option from the next turn, as its
    /// pending change; choosing the confirmed value drops it (ADR-0019's amendment). A mode the agent refuses during the
    /// turn becomes pending too. The agent's full response becomes visible after durable recording. Like a turn,
    /// accepted config work belongs to the controller rather than the waiting UI task.
    public func setConfigOption(_ id: ACP.ConfigOptionID, to value: ACP.ConfigValue) async throws {
        try Task.checkCancellation()
        configError = nil
        let option = reduced.configOptions.first { $0.id == id }
        do {
            guard status == .running || status == .stopping else { return try await changeConfig(id, to: value) }
            guard let option else { throw SessionError.invalidState }
            if option.isCurrent(value) {
                pendingConfig[id] = nil
            } else if option.category != .mode {
                pendingConfig[id] = value
            } else {
                do { try await changeConfig(id, to: value) } catch is RPCError
                    where status == .running || status == .stopping
                {
                    pendingConfig[id] = value
                }
            }
        } catch {
            if status != .closed { configError = SessionFailure(String(describing: error)) }
            throw error
        }
    }

    private func changeConfig(_ id: ACP.ConfigOptionID, to value: ACP.ConfigValue) async throws {
        guard [.idle, .running, .stopping].contains(status), !isChangingConfig, let connection,
            let agentID = session.agentSessionID
        else { throw SessionError.invalidState }
        let isMode = reduced.configOptions.first { $0.id == id }?.category == .mode
        isChangingConfig = true
        let task = Task {
            defer {
                isChangingConfig = false
                configTask = nil
            }
            try await connection.setConfigOption(id, to: value, in: agentID) { @MainActor options in
                // The adapter keeps this commit in wire order, ahead of later config notifications.
                guard [.idle, .running, .stopping].contains(self.status) else { throw SessionError.invalidState }
                try await self.record([try SessionEvent.configOptions(options).storedEvent()])
                self.pendingConfig[id] = nil
                if isMode, self.status == .running || self.status == .stopping { self.modeChangedDuringTurn = true }
                self.publishTranscript()
            }
        }
        configTask = task
        try await task.value
    }

    /// Applies the pending changes once the turn has ended; each stays shown until the agent's answer is recorded. A
    /// refusal drops the change, pauses the queue and says why, so the next prompt does not go out with the old settings.
    private func applyPendingConfig(draining: Bool = false) async throws {
        guard status == .idle, !pendingConfig.isEmpty else { return }
        var refused: [(name: String, error: any Error)] = []
        for option in reduced.configOptions {
            // A pick while idle may slip in between two changes; let it finish first.
            while let task = configTask { _ = await task.result }
            guard let value = pendingConfig[option.id] else { continue }
            do { try await changeConfig(option.id, to: value) } catch let error as RPCError where status == .idle {
                pendingConfig[option.id] = nil
                refused.append(("\(option.name): \(option.valueName(value))", error))
            }
        }
        // Options the agent no longer lists.
        pendingConfig = [:]
        guard !refused.isEmpty else { return }
        let failure = SessionFailure(
            refused.map { String(describing: $0.error) }.joined(separator: "\n"),
            summary: "The agent refused \(refused.map(\.name).joined(separator: ", ")); the queue is paused."
        )
        if !queuePaused { try await pauseQueue(draining ? failure : nil) }
        configError = failure
        throw SessionError.configRefused
    }

    /// Accepts a composed message without making the caller own the wire turn. The composer keeps its draft on error.
    public func submit(_ content: [ACP.ContentBlock], intent: SubmissionIntent = .whenReady) async throws {
        _ = try await accept(content, intent: intent, origin: .user)
    }

    /// Reports whether the receiver started a turn, saved the message for later, or could not accept it (ADR-0051).
    public func submit(
        _ content: [ACP.ContentBlock],
        intent: SubmissionIntent = .whenReady,
        origin: QueuedPrompt.Origin
    ) async -> Disposition {
        do {
            return try await accept(content, intent: intent, origin: origin)
        } catch SessionError.emptyPrompt {
            return .refused("The message is empty.")
        } catch SessionError.invalidState {
            return .refused("The session cannot accept a message now.")
        } catch {
            return .refused(String(describing: error))
        }
    }

    private func accept(
        _ content: [ACP.ContentBlock],
        intent: SubmissionIntent,
        origin: QueuedPrompt.Origin
    ) async throws -> Disposition {
        try Task.checkCancellation()
        let generation = stopGeneration
        let target = turnID
        let user = origin == .user
        if !user, intent == .allNow { return .refused("Only the user can send the whole queue.") }
        let intent = user && intent == .now && (try? Self.validate(content)) == nil ? .allNow : intent
        if intent != .allNow { try Self.validate(content) }
        var disposition = Disposition.started
        try await coordinateQueue {
            await self.log.settled()
            guard [.idle, .running, .stopping].contains(self.status) else { throw SessionError.invalidState }
            if !user {
                let prompt = QueuedPrompt(content: content, origin: origin)
                disposition = try await self.acceptAgentPrompt(
                    prompt,
                    intent: intent,
                    target: target,
                    generation: generation
                )
                return
            }
            if intent != .whenReady, self.stopGeneration != generation { throw SessionError.invalidState }
            if intent == .whenReady {
                let prompt = QueuedPrompt(content: content)
                if self.canSendDraftImmediately, self.stopGeneration == generation {
                    disposition = try await self.dispatch([prompt], removingQueued: false)
                } else {
                    disposition = try await self.appendPrompt(prompt)
                }
                return
            }
            let draft = (try? Self.validate(content)) != nil ? QueuedPrompt(content: content) : nil
            var prompts = intent == .allNow ? self.reduced.queuedPrompts : []
            if let draft { prompts.append(draft) }
            guard !prompts.isEmpty else { throw SessionError.emptyPrompt }
            self.steering = true
            defer { self.steering = false }
            if self.status == .running, self.promptStarted, self.profile?.steering == .inject,
                self.reduced.turnOrigin == .user, prompts.allSatisfy({ $0.origin == .user }),
                let connection = self.connection, let agentID = self.session.agentSessionID, let turnID = self.turnID
            {
                let task = Task {
                    // Keep the complete draft durable without claiming it was delivered or dequeuing anything.
                    try await self.record([try SessionEvent.injectionPrepared(prompts).storedEvent()])
                    // Close keeps a prepared draft in the journal. No wire request has started here.
                    if self.status == .closed { return false }
                    guard self.stopGeneration == generation, self.status == .running else { throw CancellationError() }
                    guard self.turnID == turnID, self.promptStarted else { return false }
                    try await connection.inject(prompts.flatMap { $0.origin.wrapped($0.content) }, in: agentID)
                    try await self.enqueue {
                        try self.promptEvents(
                            prompts,
                            turnID: turnID,
                            startsTurn: false,
                            removingQueued: true,
                            resumeEmptyQueue: self.stopGeneration == generation && !self.promptRejected
                        )
                    }.value
                    return true
                }
                self.injectionTask = task
                let inserted: Bool
                do { inserted = try await task.value } catch {
                    self.injectionTask = nil
                    self.publishTranscript()
                    if error is CancellationError, self.stopGeneration != generation {
                        disposition = .held
                        return
                    }
                    throw await self.fail(error)
                }
                self.injectionTask = nil
                self.publishTranscript()
                if inserted { return }
                // The prior wire turn ended while the preparation was committed. A deliberate close may
                // cancel that turn before or during this wait; the unsent draft stays in the saved queue.
                do { try await self.waitForTurn() } catch is CancellationError where self.status == .closed {}
                if self.status == .closed || self.stopGeneration != generation {
                    disposition = .held
                    return
                }
                guard self.status == .idle else { throw SessionError.invalidState }
                disposition = try await self.dispatch(prompts, removingQueued: true)
                return
            }
            if self.status == .running { try await self.requestStop(interrupted: true) }
            try await self.waitForTurn()
            guard self.status == .idle, self.stopGeneration == generation else { throw SessionError.invalidState }
            if intent == .allNow {
                // Cancellation may have returned an earlier, not-yet-sent turn to the queue.
                prompts = self.reduced.queuedPrompts
                if let draft { prompts.append(draft) }
            }
            guard !prompts.isEmpty else { throw SessionError.emptyPrompt }
            let group = self.firstGroup(prompts)
            let more = group.count < prompts.count
            // A mixed Send Whole Queue Now admits the first group and saves the draft behind the rest atomically.
            disposition = try await self.dispatch(
                group,
                removingQueued: intent == .allNow,
                appending: more ? draft : nil,
                resumeFollowingGroups: more
            )
            if more, draft != nil, disposition == .started { disposition = .queued }
        }
        return disposition
    }

    /// Only held entries from other sessions leave Return free to start the user's own turn.
    public var canSendDraftImmediately: Bool {
        status == .idle && (queuedPrompts.isEmpty || (queuePaused && !queuedPrompts.contains { $0.origin == .user }))
    }

    private func appendPrompt(_ prompt: QueuedPrompt) async throws -> Disposition {
        try await record([SessionEvent.queueAppended(prompt)])
        publishTranscript()
        return queuePaused ? .held : .queued
    }

    private func acceptAgentPrompt(
        _ prompt: QueuedPrompt,
        intent: SubmissionIntent,
        target: UUID?,
        generation: Int
    ) async throws -> Disposition {
        guard !queuePaused, generation == stopGeneration else { return try await appendPrompt(prompt) }
        let interrupt = status == .running && intent == .now && promptStarted && turnID == target
        if interrupt {
            // Check admitted requests, including those still being written. Reserve stopping without yielding.
            guard case .session(let source, _, _) = prompt.origin, source == parentSessionID,
                reduced.turnOrigin != .user, permissions.isEmpty, inputs.isEmpty
            else { return try await appendPrompt(prompt) }
        } else if status != .idle || !reduced.queuedPrompts.isEmpty || isMerging || !inputs.isEmpty {
            return try await appendPrompt(prompt)
        }
        steering = interrupt
        defer { steering = false }
        if interrupt {
            try await requestStop(interrupted: true)
            try await waitForTurn()
            guard status == .idle else { throw SessionError.invalidState }
            if queuePaused || generation != stopGeneration || !inputs.isEmpty { return try await appendPrompt(prompt) }
        }
        do {
            return try await dispatch([prompt], removingQueued: false)
        } catch let error as SessionError where status == .idle && (error == .invalidState || error == .configRefused) {
            // Stop, a form, a refused setting or a merge may have arrived during config confirmation.
            return try await appendPrompt(prompt)
        }
    }

    /// A user message and a message the user did not send must never share a turn.
    private func firstGroup(_ prompts: [QueuedPrompt]) -> [QueuedPrompt] {
        let user = prompts.first?.origin == .user
        return Array(prompts.prefix { ($0.origin == .user) == user })
    }

    /// Edits only the text, retaining all attachment blocks and the message identity.
    public func updateQueuedPrompt(_ id: UUID, replacing original: String, text: String) async throws {
        try await changeQueue { prompts in
            guard let index = prompts.firstIndex(where: { $0.id == id }) else { throw SessionError.invalidState }
            // A second window can save after we checked the visible queue, before this write reaches the log.
            guard prompts[index].text == original else { throw SessionError.queueEditConflict }
            let attachments = prompts[index].content.filter { if case .text = $0 { false } else { true } }
            let content: [ACP.ContentBlock] = text.isEmpty ? attachments : [.init(text: text)] + attachments
            try Self.validate(content)
            prompts[index].content = content
        }
    }

    /// A window started editing a queued message; the queue waits until `releaseQueue()`.
    public func holdQueue() { queueEdits += 1 }

    /// A window saved, cancelled or left its edit; the last release drains the queue if it is due.
    public func releaseQueue() {
        guard queueEdits > 0 else { return }
        queueEdits -= 1
        if queueEdits == 0, status == .idle, !queuePaused, !steering {
            scheduleDrain()
        }
    }

    public func removeQueuedPrompt(_ id: UUID) async throws {
        try await changeQueue { $0.removeAll { $0.id == id } }
    }

    public func moveQueuedPrompt(_ id: UUID, to destination: Int) async throws {
        try await changeQueue { prompts in
            guard let index = prompts.firstIndex(where: { $0.id == id }) else { return }
            let prompt = prompts.remove(at: index)
            prompts.insert(prompt, at: min(max(destination, 0), prompts.count))
        }
    }

    public func resumeQueue() async throws {
        let generation = stopGeneration
        try await coordinateQueue {
            guard self.stopGeneration == generation else { throw SessionError.invalidState }
            guard self.status == .idle || self.status == .running else { throw SessionError.invalidState }
            try await self.record([try SessionEvent.queuePaused(false).storedEvent()])
            guard self.stopGeneration == generation else { return }
            self.queuePaused = false
            self.configError = nil
            self.publishTranscript()
            if self.status == .idle { try await self.drainQueue(send: true, manual: true) }
        }
    }

    private func changeQueue(_ change: @escaping @MainActor (inout [QueuedPrompt]) throws -> Void) async throws {
        try await coordinateQueue {
            guard [.idle, .running, .stopping].contains(self.status) else { throw SessionError.invalidState }
            var rejection: (any Error)?
            let write = self.enqueue {
                var prompts = self.reduced.queuedPrompts
                do { try change(&prompts) } catch {
                    // A stale edit or an invalid draft must not fail the write chain.
                    rejection = error
                    return []
                }
                return [try SessionEvent.queueChanged(prompts).storedEvent()]
            }
            do { try await write.value } catch { throw await self.fail(error) }
            if let rejection { throw rejection }
            self.publishTranscript()
        }
    }

    private func coordinateQueue(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        let previous = queueTask
        let task = Task {
            _ = await previous?.result
            try await self.tail?.value
            try await operation()
        }
        queueTask = task
        try await task.value
    }

    private func promptEvents(
        _ prompts: [QueuedPrompt],
        turnID: UUID,
        startsTurn: Bool,
        removingQueued: Bool,
        resumeEmptyQueue: Bool,
        appending draft: QueuedPrompt? = nil,
        resumeFollowingGroups: Bool = false
    ) throws -> [NewEvent] {
        var events: [NewEvent] = []
        let ids = Set(prompts.map(\.id))
        let remaining = removingQueued ? reduced.queuedPrompts.filter { !ids.contains($0.id) } : reduced.queuedPrompts
        if removingQueued {
            events.append(try SessionEvent.queueChanged(remaining).storedEvent())
        }
        if let draft { events.append(try SessionEvent.queueAppended(draft)) }
        for (index, prompt) in prompts.enumerated() {
            events.append(
                try SessionEvent.promptMessage(
                    prompt: prompt,
                    turnID: turnID,
                    startsTurn: startsTurn && index == 0,
                    sentTogether: prompts.count > 1
                ).storedEvent()
            )
        }
        if resumeEmptyQueue, queuePaused, resumeFollowingGroups || !remaining.contains(where: { $0.origin == .user }) {
            events.append(try SessionEvent.queuePaused(false).storedEvent())
            // Like Stop's pause, publish before the write; a newer Stop must win while it is pending.
            queuePaused = false
            // A refusal's banner says the queue is paused.
            configError = nil
        }
        return events
    }

    private func dispatch(
        _ prompts: [QueuedPrompt],
        removingQueued: Bool,
        appending draft: QueuedPrompt? = nil,
        resumeFollowingGroups: Bool = false
    ) async throws -> Disposition {
        let generation = stopGeneration
        try await applyPendingConfig()
        // A new turn never overtakes a change in flight (ADR-0019), also a mode change made during the last turn.
        while let task = configTask { _ = await task.result }
        guard status == .idle, !isMerging, !isChangingConfig, stopGeneration == generation,
            prompts.first?.origin == .user || inputs.isEmpty,
            let connection, let agentID = session.agentSessionID
        else { throw SessionError.invalidState }
        let id = UUID()
        // Only performTurn knows whether Stop or close overtook the initial write.
        let result: Disposition = try await withCheckedThrowingContinuation { admission in
            startTurn(
                id: id,
                content: prompts.flatMap { $0.origin.wrapped($0.content) },
                events: {
                    try self.promptEvents(
                        prompts,
                        turnID: id,
                        startsTurn: true,
                        removingQueued: removingQueued,
                        resumeEmptyQueue: self.stopGeneration == generation,
                        appending: draft,
                        resumeFollowingGroups: resumeFollowingGroups
                    )
                },
                connection: connection,
                agentID: agentID,
                unsentPrompts: prompts,
                admission: admission
            )
        }
        publishTranscript()
        return result
    }

    /// Reserves the idle session for a merge (ADR-0032): refused while a turn runs or queued prompts wait to be
    /// sent, and no turn starts until `endMerge`.
    func beginMerge() -> Bool {
        guard canBeginMerge else { return false }
        isMerging = true
        return true
    }

    var canBeginMerge: Bool {
        status == .idle && !isMerging && !isChangingConfig && !steering && injectionTask == nil
            && (queuePaused || reduced.queuedPrompts.isEmpty)
    }

    func endMerge() {
        isMerging = false
        // A queue resumed during the merge drains now.
        if status == .idle, !queuePaused, !steering {
            scheduleDrain()
        }
    }

    private func pauseQueue(_ failure: SessionFailure?) async throws {
        queuePaused = true
        var events = [try SessionEvent.queuePaused(true).storedEvent()]
        if let failure { events.append(try QueueDrainFailure(failure).storedEvent()) }
        try await record(events)
        publishTranscript()
    }

    private func scheduleDrain(send: Bool = true) {
        Task {
            do {
                try await self.coordinateQueue { try await self.drainQueue(send: send) }
            } catch { await self.fail(error) }
        }
    }

    /// A settings change still applies after Stop, even though the session must not send another prompt.
    private func drainQueue(send: Bool, manual: Bool = false) async throws {
        let draining = send && !queuePaused && !reduced.queuedPrompts.isEmpty
        do {
            try await applyPendingConfig(draining: draining)
            if send { try await dispatchQueuedGroup() }
        } catch {
            if draining, !reduced.queuedPrompts.isEmpty {
                let failure = SessionFailure(
                    String(describing: error),
                    summary: "Could not send the queued messages. The queue is paused."
                )
                if status == .failed {
                    unrecordedDrainError = failure
                } else if status == .idle, !queuePaused {
                    // A merge or form can defer admission. Neither clears a real settings or transport failure.
                    let deferred = (error as? SessionError) == .invalidState && (isMerging || !inputs.isEmpty)
                    if !deferred { try await pauseQueue(failure) }
                }
            }
            if manual { throw error }
        }
    }

    private func dispatchQueuedGroup() async throws {
        // A config change can enter while idle, or a mode change during the turn, before a scheduled drain acquires the
        // queue coordinator. Wait for its confirmation rather than rejecting the drain and stranding an unpaused queue.
        while let task = configTask { _ = await task.result }
        await log.settled()
        guard status == .idle, !isMerging, !queuePaused, !steering, queueEdits == 0, !reduced.queuedPrompts.isEmpty,
            inputs.isEmpty
        else { return }
        _ = try await dispatch(firstGroup(reduced.queuedPrompts), removingQueued: true)
    }

    private static func validate(_ content: [ACP.ContentBlock]) throws {
        guard
            content.contains(where: {
                if case .text(let text) = $0 {
                    !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } else {
                    true
                }
            })
        else { throw SessionError.emptyPrompt }
    }

    /// Owns the turn task: cancelling a UI task waiting here cannot silently cancel the wire request.
    public func send(_ content: [ACP.ContentBlock]) async throws {
        try Task.checkCancellation()
        guard status == .idle, !isMerging, !isChangingConfig, let connection, let agentID = session.agentSessionID
        else { throw SessionError.invalidState }
        try Self.validate(content)
        let id = UUID()
        let event = try SessionEvent.prompt(id: id, content: content).storedEvent()
        let task = startTurn(
            id: id,
            content: content,
            events: { [event] },
            connection: connection,
            agentID: agentID
        )
        try await task.value
    }

    /// Steering can follow a rejected prompt on the same usable connection.
    private func waitForTurn() async throws {
        do { try await turnTask?.value } catch is RPCError where status == .idle && failure == nil {}
    }

    @discardableResult private func startTurn(
        id: UUID,
        content: [ACP.ContentBlock],
        events: @escaping @MainActor () throws -> [NewEvent],
        connection: any ACP.AgentConnection,
        agentID: ACP.SessionID,
        unsentPrompts: [QueuedPrompt] = [],
        admission: CheckedContinuation<Disposition, any Error>? = nil
    ) -> Task<Void, any Error> {
        turnID = id
        status = .running
        let committed = enqueue(events)
        let task = Task {
            try await performTurn(
                id: id,
                content: content,
                connection: connection,
                agentID: agentID,
                committed: committed,
                unsentPrompts: unsentPrompts,
                admission: admission
            )
        }
        turnTask = task
        return task
    }

    private func performTurn(
        id: UUID,
        content: [ACP.ContentBlock],
        connection: any ACP.AgentConnection,
        agentID: ACP.SessionID,
        committed: Task<Void, any Error>,
        unsentPrompts: [QueuedPrompt],
        admission: CheckedContinuation<Disposition, any Error>?
    ) async throws {
        var admitted = false
        var deferredForInput = false
        // Clear the gate as soon as the terminal event commits, even if a cancel has yet to settle.
        func report(_ reason: TurnEnd.Reason) {
            turnID = nil
            onTurnEnded?(
                TurnEnd(
                    sessionID: session.id,
                    turnID: id,
                    origin: unsentPrompts.first?.origin ?? .user,
                    replyTaskIDs: admitted ? Set(unsentPrompts.compactMap { $0.origin.replyTaskID }) : [],
                    reason: reason,
                    lastAgentMessage: reduced.lastAgentMessage(in: id)
                )
            )
        }
        defer {
            // A storage or session failure can prevent even the terminal write.
            if turnID != nil { report(.failed(errorMessage ?? "Could not record the turn.")) }
            if !admitted, let admission {
                if let failure {
                    admission.resume(throwing: failure)
                } else if let first = unsentPrompts.first, reduced.queuedPrompts.contains(where: { $0.id == first.id })
                {
                    admission.resume(returning: deferredForInput && !queuePaused && status == .idle ? .queued : .held)
                } else {
                    admission.resume(throwing: SessionError.invalidState)
                }
            }
            turnTask = nil
            stopTask = nil
            promptStarted = false
            promptRejected = false
            // Keep a session form that prevented admission available to the user.
            cancelPermissions()
            if !deferredForInput { cancelInputs() }
            publishTranscript()
            // Pending changes apply also after Stop, and after a steering prompt that Stop overtook; a steering prompt that
            // goes out applies them itself, so this finds the session running and leaves them alone.
            let drains = !queuePaused && (!steering || deferredForInput)
            if status == .idle, drains || !pendingConfig.isEmpty { scheduleDrain(send: drains) }
        }
        do {
            try await committed.value
            guard status == .running || status == .stopping else { throw SessionError.invalidState }
            let reason: ACP.StopReason
            // A session form may have arrived during the prompt write. Defer the group without pausing it.
            if status == .running, let first = unsentPrompts.first, first.origin != .user, !inputs.isEmpty {
                deferredForInput = true
            }
            if status == .stopping || deferredForInput {
                reason = .cancelled
            } else {
                promptStarted = true
                admitted = true
                admission?.resume(returning: .started)
                do { reason = try await connection.prompt(content, in: agentID) } catch let error as RPCError {
                    promptRejected = true
                    throw error
                }
                promptStarted = false
            }
            do { _ = try await injectionTask?.value } catch {
                if !(error is CancellationError && status == .stopping) { throw error }
            }
            if let failure { throw failure }
            var events = [try SessionEvent.finished(id: id, reason: reason).storedEvent()]
            if !admitted, !unsentPrompts.isEmpty {
                events.append(try SessionEvent.promptsNotSent(turnID: id, prompts: unsentPrompts).storedEvent())
            }
            if !queuePaused, reason == .refusal || (reason == .cancelled && !steering && !deferredForInput) {
                queuePaused = true
                events.append(try SessionEvent.queuePaused(true).storedEvent())
            }
            try await record(events)
            report(.finished(reason))
            // A delayed cancel must reach the connection before a subsequent prompt is allowed.
            try await stopTask?.value
            if reason != .cancelled {
                completedTurns += 1
                lastResultItem = reduced.items.last?.id
            }
            if status == .running || status == .stopping { status = .idle }
        } catch {
            promptStarted = false
            guard turnID != nil else { throw await fail(error) }
            if promptRejected, status == .running || status == .stopping {
                queuePaused = true
                cancelPermissions()
                cancelInputs()
                do {
                    try await record(
                        [
                            try SessionEvent.queuePaused(true).storedEvent(),
                            try SessionEvent.failed(id: id, message: String(describing: error)).storedEvent(),
                        ],
                        failingTurn: id
                    )
                    report(.failed(String(describing: error)))
                    do { _ = try await injectionTask?.value } catch {
                        if !(error is CancellationError && status == .stopping) { throw error }
                    }
                    // An admitted cancel must settle before steering can start another prompt.
                    try await stopTask?.value
                } catch { throw await fail(error) }
                if status == .running || status == .stopping {
                    status = .idle
                }
                throw error
            }
            if status == .closed, failure == nil {
                // Deliberate close is a cancellation, not an agent failure.
                var events = [try SessionEvent.finished(id: id, reason: .cancelled).storedEvent()]
                if !admitted, !unsentPrompts.isEmpty {
                    events.append(try SessionEvent.promptsNotSent(turnID: id, prompts: unsentPrompts).storedEvent())
                }
                try await record(events)
                report(.finished(.cancelled))
                throw CancellationError()
            }
            // A failed steering send can close the connection while prompt is still waiting.
            // Record its original cause, not the cancellation that wakes prompt.
            let cause = failure ?? error
            let message = String(describing: cause)
            try await record(
                [
                    try SessionEvent.queuePaused(true).storedEvent(),
                    try SessionEvent.failed(id: id, message: message).storedEvent(),
                ],
                failingTurn: id
            )
            report(.failed(message))
            throw await fail(cause)
        }
    }

    /// Stop All overtook launch. The first draft predates Stop, so save it with the pause instead of
    /// submitting it as a fresh user message that would clear an empty pause.
    func holdInitialPrompt(_ content: [ACP.ContentBlock]) async throws {
        guard status == .idle else { throw SessionError.invalidState }
        try Self.validate(content)
        queuePaused = true
        try await record([
            try SessionEvent.queuePaused(true).storedEvent(),
            try SessionEvent.queueAppended(QueuedPrompt(content: content)),
        ])
        publishTranscript()
    }

    /// Requests cancellation, but keeps recording updates until the prompt response arrives.
    public func stop() async throws {
        cancelInputs()
        guard [.idle, .running, .stopping].contains(status) else { return }
        stopGeneration += 1
        queuePaused = true
        let paused = enqueue([try SessionEvent.queuePaused(true).storedEvent()])
        // Reserve stopping synchronously; turn completion cannot slip an automatic drain past Stop.
        if status == .running { try await requestStop(interrupted: false) }
        do { try await paused.value } catch { throw await fail(error) }
        publishTranscript()
    }

    private func requestStop(interrupted: Bool) async throws {
        cancelInputs()
        guard status == .running, let id = turnID, let connection, let agentID = session.agentSessionID else { return }
        var events = [try SessionEvent.stopRequested(id: id).storedEvent()]
        if interrupted { events.append(try SessionEvent.interrupted(id: id).storedEvent()) }
        status = .stopping
        let committed = enqueue(events)
        // ACP: after session/cancel, every pending request is answered with `cancelled`.
        cancelPermissions()
        let task = Task {
            do {
                try await committed.value
                if turnID == id, status == .stopping, promptStarted { try await connection.cancel(agentID) }
            } catch {
                throw await fail(error)
            }
        }
        stopTask = task
        try await task.value
    }

    /// If process exit wins the race with EOF, let the prompt fail before close could count it as a user cancellation.
    func agentExited() async {
        guard let turnTask else { return }
        await connection?.close()
        _ = await turnTask.result
    }

    public func close() async {
        guard status != .closed else {
            await waitForInputs()
            _ = try? await configTask?.value
            _ = try? await turnTask?.value
            _ = try? await injectionTask?.value
            _ = try? await queueTask?.value
            _ = try? await tail?.value
            await fileSystem?.close()
            return
        }
        status = .closed
        fileSystem?.stopAccepting()
        cancelPermissions()
        cancelInputs()
        await connection?.close()
        await fileSystem?.close()
        _ = try? await configTask?.value
        _ = try? await turnTask?.value
        _ = try? await injectionTask?.value
        _ = try? await queueTask?.value
        _ = try? await tail?.value
        await waitForInputs()
        connection = nil
        publishTranscript()
    }

    /// Overview samples committed work on its existing clock, even without a transcript display link.
    /// A newly started turn may still be waiting for its first event to commit.
    package var currentPlanStep: String? {
        guard let turnID, reduced.activeTurn == turnID else { return nil }
        return PlanProgress(reduced.plan)?.current
    }

    package var currentAgentLine: String? {
        guard let turnID, reduced.activeTurn == turnID else { return nil }
        return reduced.agentLastLine
    }

    /// Publishes all committed changes in one observable assignment. No-op on frames with no changes.
    public func publishTranscript() {
        guard transcript.sequence != reduced.sequence else { return }
        transcript = reduced
        if title != reduced.title { title = reduced.title }
    }

    /// A session on Overview may have no window publishing its transcript.
    private func refreshPendingCalls() {
        for index in pendingPermissions.indices {
            guard let call = reduced.permissionCall(pendingPermissions[index].id) else { continue }
            if call != pendingPermissions[index].toolCall { pendingPermissions[index].toolCall = call }
        }
    }

    @MainActor public func sessionUpdate(_ update: ACP.SessionUpdate, in sessionId: ACP.SessionID) async {
        // Re-encoding would silently discard unknown fields; a recording client requires a lossless adapter.
        if status == .starting || sessionId == session.agentSessionID {
            await fail(SessionError.missingRawNotification)
        }
    }

    @MainActor public func sessionUpdate(
        _ update: ACP.SessionUpdate,
        in sessionId: ACP.SessionID,
        rawNotification: Data
    ) async {
        guard status != .failed, status != .closed, status != .readOnly else { return }
        if status == .starting, !recording {
            guard startupBytes + rawNotification.count <= 16 * 1024 * 1024 else {
                await fail(SessionError.startupBufferFull)
                return
            }
            startupUpdates.append((sessionId, update, rawNotification))
            startupBytes += rawNotification.count
            return
        }
        guard recording, sessionId == session.agentSessionID else { return }
        do {
            let (events, operation) = try updateEvents(update, raw: rawNotification)
            // Reserve before yielding. The log would otherwise put a new operation before an answer to the
            // old one. An overlapping update keeps its own hold, and cancellation can still settle the request.
            let affected = operation.map { call in permissions.keys.filter { permissions[$0]?.call == call } } ?? []
            for id in affected { permissions[id]?.updates += 1 }
            defer { for id in affected { permissions[id]?.updates -= 1 } }
            try await record(events)
        } catch { await fail(error) }
    }

    @MainActor public func requestPermission(
        for toolCall: ACP.ToolCallUpdate,
        options: [ACP.PermissionOption],
        in sessionId: ACP.SessionID
    ) async -> ACP.PermissionOutcome {
        guard recording, sessionId == session.agentSessionID, status == .running || status == .stopping else {
            return .cancelled
        }
        let id = UUID()
        // Turn completion can cancel a request while its initial write is still suspended.
        permissions[id] = Permission(call: toolCall.toolCallId, options: options)
        do {
            try await record([
                try SessionEvent.permissionRequested(id: id, toolCall: toolCall, options: options).storedEvent()
            ])
        } catch {
            permissions.removeValue(forKey: id)
            return .cancelled
        }
        if status == .running, !Task.isCancelled, permissions[id]?.response == nil {
            // The request may name the call only by id; the log has the title the agent reported earlier.
            let reported =
                reduced.permissionCall(id)
                ?? .init(toolCallId: toolCall.toolCallId, title: toolCall.title ?? "")
            pendingPermissions.append(
                PendingPermission(id: id, options: options, toolTitle: toolCall.title, toolCall: reported)
            )
            publishTranscript()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if permissions[id]?.response == nil {
                        permissions[id]?.waiter = continuation
                    } else {
                        continuation.resume()
                    }
                }
            } onCancel: {
                // The agent withdrew this request with `$/cancel_request`, or the connection closed.
                Task { @MainActor in self.cancelPermission(id) }
            }
        } else {
            cancelPermission(id)
        }
        // A cancellation may supersede a decision while it is committed. Respond only after the last write.
        while let committed = permissions[id]?.committed {
            do { try await committed.value } catch {
                await fail(error)
                break
            }
            guard permissions[id]?.committed == committed else { continue }
            if Task.isCancelled, case .selected = permissions[id]?.response {
                cancelPermission(id)
                continue
            }
            break
        }
        let response = permissions.removeValue(forKey: id)?.response
        publishTranscript()
        guard status != .failed, case .selected(let option) = response else { return .cancelled }
        return .selected(option)
    }

    /// Answers a pending request with one of its offered options. Returns `false` for stale or repeated answers.
    @discardableResult public func answerPermission(_ id: UUID, with option: ACP.PermissionOptionID) -> Bool {
        guard status == .running, let permission = permissions[id], permission.response == nil, permission.updates == 0,
            permission.options.contains(where: { $0.optionId == option })
        else { return false }
        resolvePermission(id, .selected(option))
        return true
    }

    /// Settles a request with `cancelled`. Supersedes a decision that has not been returned yet.
    private func cancelPermission(_ id: UUID) {
        guard let permission = permissions[id], permission.response != .cancelled else { return }
        resolvePermission(id, .cancelled)
    }

    private func cancelPermissions() {
        for id in permissions.keys { cancelPermission(id) }
    }

    /// Enqueues the outcome synchronously, so closing waits for it and later writes are ordered after it.
    private func resolvePermission(_ id: UUID, _ outcome: ACP.PermissionOutcome) {
        permissions[id]?.response = outcome
        if status != .failed, let event = try? SessionEvent.permissionResolved(id: id, outcome: outcome).storedEvent() {
            permissions[id]?.committed = enqueue([event])
        }
        permissions[id]?.waiter?.resume()
        permissions[id]?.waiter = nil
        pendingPermissions.removeAll { $0.id == id }
    }

    private struct Permission {
        let call: ACP.ToolCallID
        let options: [ACP.PermissionOption]
        var updates = 0
        var response: ACP.PermissionOutcome?
        var waiter: CheckedContinuation<Void, Never>?
        /// The latest resolution write.
        var committed: Task<Void, any Error>?
    }

    /// Handles forms belonging to this established session; request-scoped startup input is declined (#111).
    @MainActor public func requestInput(_ request: ACP.ElicitationRequest) async -> ACP.ElicitationResponse {
        guard case .session(let sessionID, _) = request.scope else { return .init(action: .decline) }
        guard recording,
            sessionID == session.agentSessionID, case .form = request.mode,
            status == .running || status == .idle
        else { return .init(action: .cancel) }
        let id = UUID()
        let generation = inputGeneration
        // Register before yielding to persistence so close can cancel and drain this admitted caller.
        inputs[id] = Input(request: request)
        defer {
            inputs.removeValue(forKey: id)
            if inputs.isEmpty {
                for waiter in inputCloseWaiters { waiter.resume() }
                inputCloseWaiters.removeAll()
                // A submission waiting on the form may still be writing its entry. Check the queue in the coordinator.
                if status == .idle, !queuePaused { scheduleDrain() }
            }
        }
        do { try await record([try SessionEvent.inputRequested(id: id, request: request).storedEvent()]) } catch {
            return .init(action: .cancel)
        }
        if generation == inputGeneration, (status == .running || status == .idle), !Task.isCancelled {
            pendingInputs.append(PendingInput(id: id, request: request))
            publishTranscript()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if inputs[id]?.response == nil { inputs[id]?.waiter = continuation } else { continuation.resume() }
                }
            } onCancel: {
                Task { @MainActor in self.cancelInput(id) }
            }
        } else {
            cancelInput(id)
        }
        while let committed = inputs[id]?.committed {
            do { try await committed.value } catch { await fail(error); break }
            guard inputs[id]?.committed == committed else { continue }
            if Task.isCancelled, inputs[id]?.response?.action != .cancel { cancelInput(id); continue }
            break
        }
        let response = inputs[id]?.response
        publishTranscript()
        guard status != .failed else { return .init(action: .cancel) }
        return response ?? .init(action: .cancel)
    }

    /// Validates and commits the response before delivery. Stale or repeated answers return `false`.
    @discardableResult public func answerInput(_ id: UUID, with response: ACP.ElicitationResponse) -> Bool {
        guard status == .running || status == .idle, let input = inputs[id], input.response == nil,
            case .form(let schema) = input.request.mode
        else { return false }
        switch response.action {
        case .accept(let values):
            guard InputValidation.errors(in: values ?? [:], schema: schema).isEmpty else { return false }
        case .decline, .cancel: break
        case .unknown: return false
        }
        resolveInput(id, response)
        return true
    }

    private func cancelInput(_ id: UUID) {
        guard let input = inputs[id], input.response?.action != .cancel else { return }
        resolveInput(id, .init(action: .cancel))
    }

    private func waitForInputs() async {
        guard !inputs.isEmpty else { return }
        await withCheckedContinuation { inputCloseWaiters.append($0) }
    }

    private func cancelInputs() {
        inputGeneration &+= 1
        for id in inputs.keys { cancelInput(id) }
    }

    private func resolveInput(_ id: UUID, _ response: ACP.ElicitationResponse) {
        inputs[id]?.response = response
        if status != .failed, let event = try? SessionEvent.inputResolved(id: id, response: response).storedEvent() {
            inputs[id]?.committed = enqueue([event])
        }
        inputs[id]?.waiter?.resume()
        inputs[id]?.waiter = nil
        pendingInputs.removeAll { $0.id == id }
    }

    private struct Input {
        let request: ACP.ElicitationRequest
        var response: ACP.ElicitationResponse?
        var waiter: CheckedContinuation<Void, Never>?
        var committed: Task<Void, any Error>?
    }

    private func updateEvents(
        _ update: ACP.SessionUpdate,
        raw: Data
    ) throws -> (events: [NewEvent], operation: ACP.ToolCallID?) {
        let original = try ACP.RecordedSessionUpdate(rawNotification: raw)
        guard original.sessionId == session.agentSessionID else { throw SessionError.invalidState }
        var events = [NewEvent(kind: SessionEvent.updateKind, payload: raw)]
        // Keep the wire payload intact and record adapter normalization explicitly for deterministic replay.
        if case .configOptions(let options) = update, update != original.update {
            events.append(try SessionEvent.configOptions(options.configOptions).storedEvent())
        }
        // Use the operation replay will see. Status and output alone leave a permission unchanged.
        let operation: ACP.ToolCallID?
        switch original.update {
        case .toolCall(let call): operation = call.toolCallId
        case .toolCallUpdate(let call)
        where call.title != nil || call.name != nil || call.kind != nil
            || call.content != nil || call.locations != nil || call.rawInput != nil:
            operation = call.toolCallId
        default: operation = nil
        }
        return (events, operation)
    }

    /// An ordinary write lost a race with session failure. The log itself may still be writable.
    private struct WriteRefused: Error {}

    private func enqueue(_ events: [NewEvent]) -> Task<Void, any Error> { enqueue { events } }

    /// Writes as a step of the session's log; `build` runs in the step, after every earlier write was applied.
    private func enqueue(
        failingTurn: UUID? = nil,
        _ build: @escaping @MainActor () async throws -> [NewEvent]
    ) -> Task<Void, any Error> {
        // MainActor reentrancy does not serialize async writes. Capture and replace the tail BEFORE awaiting.
        let previous = tail
        let append = appendEvents
        let id = session.id
        let task = log.run {
            do { try await previous?.value } catch is WriteRefused where failingTurn != nil {
                // A refused write changed nothing. Storage and replay errors still stop the chain.
            }
            // Close ignores other writers' pushes. Refresh before building a snapshot or checking which
            // turn is active; a terminal write following a connection failure needs the same check.
            if self.status == .closed || (failingTurn != nil && self.failure != nil) { try await self.load() }
            if let failingTurn {
                // Only the active turn can still be failed after a connection error. Check for a
                // broken log or a terminal event another writer already committed before appending.
                guard self.turnID == failingTurn, self.reduced.activeTurn == failingTurn else {
                    throw SessionError.invalidState
                }
            } else if self.status == .failed {
                throw WriteRefused()
            }
            let events = try await build()
            guard !events.isEmpty else { return }
            let stored: [StoredEvent]
            do {
                stored = try await append(events, id)
            } catch {
                // A disk error racing with deliberate close must still reach the caller as a disk error.
                if self.failure == nil { self.failure = error }
                throw error
            }
            try await self.receive(stored)
            if self.status == .failed || self.status == .closed { self.publishTranscript() }
        }
        tail = task
        return task
    }

    /// Applies events stored in the session's log. Events that another writer appended before them and this controller
    /// has not applied are read first, instead of failing the session (#355); events it applied already are skipped.
    private func receive(_ stored: [StoredEvent]) async throws {
        let previous = reduced.sequence
        let options = reduced.sequence == 0 ? nil : reduced.configOptions
        if let first = stored.first, first.sequence > reduced.sequence + 1 {
            try await load(through: first.sequence - 1)
        }
        for event in stored where event.sequence > reduced.sequence { try reduced.apply(event) }
        if reduced.lastPermissionUpdate > previous { refreshPendingCalls() }
        if reduced.configOptions != options {
            onConfigOptions?(reduced.configOptions)
            // The agent may itself move an option to its pending value.
            for option in reduced.configOptions {
                if let value = pendingConfig[option.id], option.isCurrent(value) {
                    pendingConfig[option.id] = nil
                }
            }
        }
        if let last = stored.last { noteActivity(at: last.event.timestamp) }
        await adoptTitle()
    }

    /// Shows what another writer appended to the session's log, such as a pull request. A failed or closed controller
    /// keeps what it has; continuing the session reads the log again.
    func didAppend(_ stored: [StoredEvent]) async {
        guard status != .failed, status != .closed else { return }
        do { try await receive(stored) } catch {
            // Failed at once, so later steps refuse to write; closing is not awaited, since it must not hold the
            // log's step.
            markFailed(error)
            Task { await self.closeAfterFailure() }
            return
        }
        publishTranscript()
    }

    /// Reads the log in bounded pages after the last applied event, up to `last`.
    private func load(through last: Int64 = .max) async throws {
        while reduced.sequence < last {
            let page = try await store.events(in: session.id, after: reduced.sequence).prefix { $0.sequence <= last }
            guard let end = page.last else { return }
            for event in page { try reduced.apply(event) }
            noteActivity(at: end.event.timestamp)
        }
    }

    func noteActivity(at date: Date) {
        let minute = Date(
            timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60
        )
        if minute != lastActivity { lastActivity = minute }
    }

    /// The agent's title wins; an untitled session is named after its first accepted prompt, once. The title is
    /// stored so the sidebar needs no replay, and a failed write leaves it in memory only.
    private func adoptTitle() async {
        let agentTitle = reduced.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proposed =
            agentTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? (session.title == nil
                ? reduced.items.lazy.compactMap(\.message).first { $0.role == .user }
                    .flatMap { SessionTitle.fromPrompt($0.text) } : nil)
        guard let proposed, proposed != session.title else { return }
        session.title = proposed
        try? await store.updateTitle(proposed, of: session.id)
    }

    private func record(_ events: [NewEvent], failingTurn: UUID? = nil) async throws {
        let task = enqueue(failingTurn: failingTurn) { events }
        do { try await task.value } catch {
            throw await fail(error)
        }
    }

    /// Keep the first cause when closing the connection produces follow-up errors.
    @discardableResult private func fail(_ error: any Error) async -> any Error {
        guard status != .failed, status != .closed else { return failure ?? error }
        let cause = markFailed(error)
        await closeAfterFailure()
        return cause
    }

    /// The failed state without the closing, which the caller does next.
    @discardableResult private func markFailed(_ error: any Error) -> any Error {
        let cause = failure ?? error
        failure = cause
        queuePaused = true
        status = .failed
        fileSystem?.stopAccepting()
        cancelPermissions()
        cancelInputs()
        startupUpdates.removeAll()
        startupBytes = 0
        publishTranscript()
        return cause
    }

    private func closeAfterFailure() async {
        await connection?.close()
        await fileSystem?.close()
        connection = nil
    }
}

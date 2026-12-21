public import Foundation
import Observation
public import Persistence
public import Workspace

/// A window's read-only review. Reads are lazy, and refreshes keep a still-differing file selected.
///
/// A refresh reads the selected file before replacing anything (ADR-0041): an equal document changes nothing, and
/// while the view has text selected in the shown diff of that file, a change is held until `showLatest()` or the
/// selection ends.
@MainActor @Observable public final class SessionReview: Identifiable {
    public let id: UUID
    public let baseBranch: String?
    /// The session works in the project folder (ADR-0043): the review compares with its start, not the merge base
    /// with its branch, which is the checkout itself.
    public let inProjectFolder: Bool
    private var comparisonRevision: String?
    public private(set) var changes: [SessionWorkspace.Review.Change] = []
    /// Line counts against the review's own merge base; a path without an entry has none to show.
    public private(set) var stats = ChangeStats()
    /// Shared with the window, so the marks outlive this review (ADR-0041).
    public let viewed: ViewedMarks
    public var selectedPath: String?
    public private(set) var document: Document?
    public private(set) var error: String?
    public private(set) var previewFailure: PreviewFailure?
    public var documentError: String? { previewFailure?.message }
    public private(set) var isLoading = false
    /// The diff view has text selected; only the view knows what. Clearing it applies a held change.
    public var hasSelection = false {
        didSet { if !hasSelection { showLatest() } }
    }
    /// What a refresh read while a selection held the shown diff: `File changed · Show latest`.
    public var isHolding: Bool { held != nil }
    /// The view keeps displaying its last rendered diff until the replacement finishes rendering.
    public var renderedDocument: Document?
    /// Keep the heading with the visible diff while the newly selected file is rendering.
    public var previewPath: String? { previewFailure?.path ?? renderedDocument?.path ?? document?.path ?? selectedPath }
    public var renderedFailure: PreviewFailure?
    public var isShowingPreviousVersion: Bool {
        isHolding
            || (renderedDocument != nil && (renderedDocument != document || renderedDocument?.path != selectedPath))
            || (renderedFailure != nil && (renderedFailure != previewFailure || renderedFailure?.path != selectedPath))
    }
    private var held: (document: Document?, error: PreviewFailure?)?
    /// A refresh can change contents without changing the selected path or base revision.
    public private(set) var revision = UUID()
    private let root: URL
    public let subdirectory: String?

    /// Paths in the list are repository-relative for a nested worktree. Quotes use the agent's working folder.
    public func quotePath(_ path: String) -> String {
        guard let subdirectory else { return path }
        if path.hasPrefix(subdirectory + "/") { return String(path.dropFirst(subdirectory.count + 1)) }
        return String(repeating: "../", count: subdirectory.split(separator: "/").count) + path
    }

    public func isOutside(_ change: SessionWorkspace.Review.Change) -> Bool {
        guard let subdirectory else { return false }
        let prefix = subdirectory + "/"
        return !change.path.hasPrefix(prefix) || change.previousPath.map { !$0.hasPrefix(prefix) } == true
    }
    private let baseRevision: String?
    private var refreshToken = UUID()
    private var readToken = UUID()
    /// Captured before reading. A write racing the read or the next refresh must not mark an unseen version.
    private var loadedFingerprint: ViewedMarks.Fingerprint?

    public struct Document: Equatable, Sendable {
        public let path: String
        public let old: String?
        public let new: String
    }

    /// Two files or two revisions of one file can fail to preview with the same message.
    public struct PreviewFailure: Equatable, Sendable {
        public let path: String
        public let message: String
        fileprivate let fingerprint: ViewedMarks.Fingerprint?
    }

    /// `root` is the canonical directory captured by `SessionFiles` when the session was attached.
    public init(
        session: SessionRecord,
        root: URL,
        viewed: ViewedMarks = ViewedMarks(),
        inProjectFolder: Bool = false,
        worktree: SessionWorkspace.Worktree? = nil
    ) {
        id = session.id
        self.viewed = viewed
        // SessionFiles uses realpath. Foundation may retain a /var alias for the same worktree.
        if let worktree, let folder = worktree.subdirectory, !inProjectFolder,
            let base = ScopedFileAccess(roots: [worktree.directory]).roots.first,
            base.appending(path: folder).path == root.path
        {
            self.root = base
            subdirectory = folder
        } else {
            self.root = root
            subdirectory = nil
        }
        self.inProjectFolder = inProjectFolder
        baseBranch = inProjectFolder ? nil : session.baseBranch
        baseRevision = session.baseRevision
    }

    /// What the review compares with, for its header.
    public var title: String {
        if inProjectFolder { return "Changes since the session started" }
        return baseBranch.map { "Changes against \($0)" } ?? "Session changes"
    }

    public func refresh() async {
        let token = UUID()
        refreshToken = token
        isLoading = comparisonRevision == nil
        defer { if refreshToken == token { isLoading = false } }
        do {
            try await checkRoot()
            let updated = try await SessionWorkspace.review(
                in: root,
                baseBranch: baseBranch,
                baseRevision: baseRevision
            )
            // Counts are decoration: a failure to count must not hide the review.
            let counted = (try? await SessionWorkspace.changeStats(in: root, baseRevision: updated.baseRevision))
            let snapshot = viewed.fingerprints
            let marked = updated.changes.filter { snapshot[$0.path] != nil }
            let root = root
            let current = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        returning: Dictionary(
                            uniqueKeysWithValues: marked.map { ($0.path, ViewedMarks.Fingerprint.read($0, in: root)) }
                        )
                    )
                }
            }
            try await checkRoot()
            guard refreshToken == token else { return }
            comparisonRevision = updated.baseRevision
            // Keyboard advance follows the two sections, including renames crossing the folder boundary.
            changes =
                subdirectory == nil
                ? updated.changes
                : updated.changes.filter { !isOutside($0) } + updated.changes.filter { isOutside($0) }
            stats = counted ?? ChangeStats()
            viewed.keep(matching: current, from: snapshot)
            error = nil
            // A held diff keeps its path while the file is gone from the list; Show latest moves on.
            if !changes.contains(where: { $0.path == selectedPath }), !holdsShownDocument {
                selectedPath = changes.first?.path
            }
            revision = UUID()
        } catch {
            guard refreshToken == token, !Task.isCancelled else { return }
            comparisonRevision = nil
            changes = []
            stats = ChangeStats()
            selectedPath = nil
            document = nil
            previewFailure = nil
            held = nil
            self.error = error.localizedDescription
            revision = UUID()
        }
    }

    public func loadSelection() async {
        let token = UUID()
        readToken = token
        guard let comparisonRevision, let change = changes.first(where: { $0.path == selectedPath }) else {
            show(nil, error: nil)
            return
        }
        let revision = revision
        var fingerprint: ViewedMarks.Fingerprint?
        do {
            try await checkRoot()
            // Even a failure reading the base belongs to this version of the working file.
            fingerprint = .read(change, in: root)
            let old: String?
            if change.status == .added || change.status == .untracked {
                old = nil
            } else {
                let data = try await SessionWorkspace.reviewContents(
                    in: root,
                    path: change.previousPath ?? change.path,
                    revision: comparisonRevision,
                    maximumBytes: SessionFileDocument.maximumBytes
                )
                guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                    throw SessionFileDocument.Failure.notText
                }
                old = text
            }
            let new: String
            if change.status == .deleted {
                new = ""
            } else {
                new = try await SessionFileDocument.load(root: root, url: root.appending(path: change.path)).text
            }
            try await checkRoot()
            guard readToken == token, selectedPath == change.path, self.revision == revision else { return }
            loadedFingerprint = fingerprint
            show(Document(path: change.path, old: old, new: new), error: nil)
        } catch {
            guard readToken == token, !Task.isCancelled, selectedPath == change.path, self.revision == revision else {
                return
            }
            let message =
                switch error {
                case SessionWorkspace.ReviewFailure.tooLarge: SessionFileDocument.Failure.tooLarge.localizedDescription
                case SessionWorkspace.ReviewFailure.notRegularFile:
                    SessionFileDocument.Failure.notRegularFile.localizedDescription
                default: error.localizedDescription
                }
            show(nil, error: PreviewFailure(path: change.path, message: message, fingerprint: fingerprint))
        }
    }

    public var viewedCount: Int { viewed.count(in: changes) }
    /// The footer's `2 of 5 viewed`.
    public var viewedSummary: String { "\(viewedCount) of \(changes.count) viewed" }

    /// A held or outdated preview blocks only its own rows. Unmarking is always safe.
    public func canToggleViewed(_ path: String) -> Bool {
        guard isShowingPreviousVersion, !viewed.isViewed(path) else { return true }
        return document?.path != path && renderedDocument?.path != path
            && previewFailure?.path != path && renderedFailure?.path != path
    }

    /// Marks or unmarks a file, remembering what it looks like now.
    public func toggleViewed(_ path: String) {
        guard let change = changes.first(where: { $0.path == path }) else { return }
        if viewed.isViewed(path) {
            viewed.unmark(path)
        } else {
            guard canToggleViewed(path) else { return }
            let fingerprint = ViewedMarks.Fingerprint.read(change, in: root)
            guard document?.path != path || loadedFingerprint == fingerprint else { return }
            guard previewFailure?.path != path || previewFailure?.fingerprint == fingerprint else { return }
            viewed.mark(path, as: fingerprint)
        }
    }

    /// Unlike a row's circle, ⌥⌘V acts on the preview. Selection can change before the next read even starts.
    public var canMarkSelectedViewed: Bool {
        guard let selectedPath, !isShowingPreviousVersion else { return false }
        return renderedDocument?.path == selectedPath || renderedFailure?.path == selectedPath
    }

    /// ⌥⌘V: marks the selected file and selects the next unviewed one, if any.
    public func markSelectedViewedAndAdvance() {
        guard canMarkSelectedViewed, let path = selectedPath, changes.contains(where: { $0.path == path }) else {
            return
        }
        if !viewed.isViewed(path) { toggleViewed(path) }
        guard viewed.isViewed(path) else { return }
        if let next = viewed.nextUnviewed(after: path, in: changes) { selectedPath = next }
    }

    /// Applies a held change; the selected file moves on if the held one left the list.
    public func showLatest() {
        guard let held else { return }
        self.held = nil
        document = held.document
        previewFailure = held.error
        if !changes.contains(where: { $0.path == selectedPath }) { selectedPath = changes.first?.path }
    }

    /// A selection is in the shown diff of the selected file.
    private var holdsShownDocument: Bool { hasSelection && document != nil && document?.path == selectedPath }

    /// Replaces what is shown with what was read, unless it is equal or a selection holds the shown diff.
    private func show(_ document: Document?, error: PreviewFailure?) {
        guard document != self.document || error != previewFailure else {
            // Even an equal assignment would invalidate the views that read it.
            if held != nil { held = nil }
            return
        }
        if holdsShownDocument {
            held = (document, error)
        } else {
            held = nil
            self.document = document
            previewFailure = error
        }
    }

    private func checkRoot() async throws {
        try Task.checkCancellation()
        let root = root
        let unchanged = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ScopedFileAccess.isCanonical(root))
            }
        }
        try Task.checkCancellation()
        guard unchanged else { throw SessionFileDocument.Failure.outsideScope }
    }
}

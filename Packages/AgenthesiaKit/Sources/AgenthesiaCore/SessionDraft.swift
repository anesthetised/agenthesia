public import Foundation
public import Persistence
import Workspace

/// A first message written before its session exists (ADR-0040). `LiveSession` holds it until the session is
/// idle for the first time.
public struct PromptDraft: Equatable, Sendable {
    public var text: String
    public var attachments: [URL] {
        didSet {
            if !staged.isEmpty { staged = staged.filter { attachments.contains($0.key) } }
        }
    }

    /// The first prompt can outlive a failed launch. Its temporary files belong to the draft, never to the
    /// failed session. Copies of the draft (including the held prompt) share their lifetime.
    private final class StagedImage: Sendable, Equatable {
        let url: URL
        init(_ url: URL) { self.url = url }
        deinit { unlink(url.path) }
        static func == (lhs: StagedImage, rhs: StagedImage) -> Bool { lhs === rhs }
    }
    private var staged: [URL: StagedImage] = [:]

    public init(text: String = "", attachments: [URL] = []) {
        self.text = text
        self.attachments = attachments
    }

    /// A live session has a scratch folder. Before Send there is no session yet (ADR-0040).
    package mutating func attachImage(_ data: Data, extension ext: String, in folder: URL?) throws {
        let directory = try folder.map(Self.prepareFolder) ?? FileManager.default.temporaryDirectory
        let name = UUID().uuidString.suffix(12).lowercased()
        let url = directory.appending(component: "Image-\(name).\(ext)")
        try data.write(to: url, options: .withoutOverwriting)
        attachments.append(url)
        if folder == nil { staged[url] = StagedImage(url) }
    }

    /// A scratch file can be replaced while the log write is in flight, especially in a session's working
    /// directory. Rollback unlinks only a file we successfully copied and that is still ours.
    struct ImageCopy {
        let url: URL
        private let file: stat

        init(_ original: URL, in folder: URL) throws {
            url = folder.appending(component: original.lastPathComponent)
            try FileManager.default.copyItem(at: original, to: url)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            file = info
        }

        func discard() {
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_dev == file.st_dev, info.st_ino == file.st_ino {
                unlink(url.path)
            }
        }
    }

    /// Copy only our own staged files. A failed submission leaves the originals available for another start.
    func attachmentsForSubmission(in folder: URL) throws -> (urls: [URL], copies: [ImageCopy]) {
        guard !staged.isEmpty else { return (attachments, []) }
        let directory = try Self.prepareFolder(folder)
        var copies: [ImageCopy] = []
        do {
            let urls = try attachments.map { url in
                guard staged[url] != nil else { return url }
                let copy = try ImageCopy(url, in: directory)
                copies.append(copy)
                return copy.url
            }
            return (urls, copies)
        } catch {
            for copy in copies { copy.discard() }
            throw error
        }
    }

    private static func prepareFolder(_ folder: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // A session folder replaced by a symlink must never redirect a paste into a checkout.
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return folder
    }

    /// Nothing to send: no attachments and only whitespace.
    public var isEmpty: Bool { attachments.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// Where a session started from the draft works (ADR-0006, ADR-0040, ADR-0043).
public enum DraftCheckout: Equatable, Sendable {
    /// A Git project: a new worktree from `base` (the upstream, the branch, or the short commit of a detached
    /// `HEAD`), or the project folder itself, where `checkout` (the branch or that commit) is checked out.
    case worktree(from: String, checkout: String)
    case folder

    public static func of(_ directory: URL) async -> DraftCheckout {
        await SessionWorkspace.worktreeBase(of: directory).map { .worktree(from: $0.base, checkout: $0.checkout) }
            ?? .folder
    }

    /// The chip's text; `inProjectFolder` is the draft's choice, which only a Git project offers.
    public func title(inProjectFolder: Bool) -> String {
        switch self {
        case .worktree(let base, _) where !inProjectFolder: "New worktree from \(base)"
        case .worktree, .folder: "Project folder"
        }
    }

    public func help(inProjectFolder: Bool) -> String {
        switch self {
        case .worktree where !inProjectFolder:
            "The session works in a new Git worktree of the committed files. Uncommitted and untracked files are not copied."
        case .worktree(_, let checkout):
            "The agent works in your checkout. Edits land on \(checkout) directly and are not isolated from your own changes."
        case .folder: "Not a Git repository: the session works in the folder itself."
        }
    }
}

extension ProjectRecord {
    /// The name of the one project that sessions without a project belong to (ADR-0048).
    public static let scratchName = "No project"

    /// Whether this is the project of sessions without a project, whose root is the scratch root (ADR-0048).
    /// `scratchPath` is `SessionWorkspace.scratchProjectPath(_:)`.
    public func isScratch(scratchPath: String) -> Bool { rootPath == scratchPath }

    /// Most recently used first, by each project's newest session; projects without sessions follow in the given
    /// order. The project of sessions without a project is never offered (ADR-0048).
    public static func recent(
        _ projects: [ProjectRecord],
        history: [SessionRecord],
        scratchPath: String
    ) -> [ProjectRecord] {
        var latest: [UUID: Date] = [:]
        for session in history {
            latest[session.projectID] = max(latest[session.projectID] ?? .distantPast, session.createdAt)
        }
        let projects = projects.filter { !$0.isScratch(scratchPath: scratchPath) }
        return projects.enumerated().sorted { first, second in
            let (a, b) = (latest[first.element.id], latest[second.element.id])
            if a != b { return (a ?? .distantPast) > (b ?? .distantPast) }
            return first.offset < second.offset
        }.map(\.element)
    }
}

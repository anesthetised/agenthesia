import Foundation
import Persistence
import Testing
import Workspace

@testable import AgenthesiaCore
@testable import AgenthesiaUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct MergeWindowTests {
    struct Fixture {
        let directory: URL
        let repo: URL
        let model: SessionWindowModel
        let owner: LiveSession
        let record: SessionRecord
    }

    /// A repository on `main` and a MockAgent session in its worktree, shown in a window.
    func fixture(nested: Bool = false) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "window-merge-\(UUID())")
        let repo = directory.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await shell(
            "git init -q -b main && git config user.name T && git config user.email t@example.com "
                + "&& git config commit.gpgSign false && git config core.hooksPath /dev/null "
                + "&& echo initial > file && git add file && git commit -qm Initial",
            in: repo
        )
        let sessions = SessionManager(
            library: SessionLibrary(databaseURL: directory.appending(path: "history.sqlite")),
            worktreesRoot: directory.appending(path: "trees")
        )
        sessions.environment = { (ProcessInfo.processInfo.environment, nil) }
        let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let binary = try #require(
            [".build/debug/MockAgent", ".build/out/Products/Debug/MockAgent"]
                .map { package.appending(path: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        )
        let model = SessionWindowModel(sessions: sessions)
        if nested {
            try await shell(
                "mkdir -p Packages/A && echo original > Packages/A/file.swift && git add . && git commit -qm Package",
                in: repo
            )
        }
        let start = nested ? repo.appending(path: "Packages/A") : repo
        model.start(directory: start, executable: binary.path, arguments: ["--reopen"])
        let owner = try #require(model.owner)
        #expect(!model.canMerge)
        await owner.startup?.value
        await model.refresh()
        return Fixture(
            directory: directory,
            repo: repo,
            model: model,
            owner: owner,
            record: try #require(owner.controller?.session)
        )
    }

    func shell(_ command: String, in directory: URL) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        // Waiting synchronously would block the main actor shared by the other suites.
        let status = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        #expect(status == 0)
    }

    @Test func nestedReviewShowsOutsidePathsAndRechecksThemOnMerge() async throws {
        let fixture = try await fixture(nested: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let model = fixture.model
        let folder = URL(filePath: fixture.record.workingDirectory)
        let worktree = try #require(model.displayedWorktree)
        #expect(worktree.subdirectory == "Packages/A")
        let root = worktree.directory
        try "edited\n".write(to: root.appending(path: "file"), atomically: true, encoding: .utf8)
        await model.files.attach(fixture.record)
        #expect(model.files.worktree == nil)
        await model.attachSessionFiles()
        #expect(model.files.worktree == worktree)
        #expect(model.files.root?.path == ScopedFileAccess(roots: [folder]).roots.first?.path)
        #expect(model.files.hasNoChanges && model.canMerge)
        model.toggleReview()
        let review = try #require(model.review)
        await review.refresh()
        await review.loadSelection()
        #expect(review.changes.map(\.path) == ["file"])
        #expect(review.document?.old == "initial\n" && review.document?.new == "edited\n")
        #expect(review.quotePath("file") == "../../file")
        try "changed\n".write(to: folder.appending(path: "file.swift"), atomically: true, encoding: .utf8)
        await review.refresh()
        #expect(review.changes.filter { review.isOutside($0) }.map(\.path) == ["file"])
        #expect(review.quotePath("Packages/A/file.swift") == "file.swift")
        await model.requestMerge()
        let first = try #require(model.merge)
        #expect(first.outsidePaths == ["file"])
        #expect(first.paths == ["Packages/A/file.swift", "file"])
        first.message = "Update package"
        // A different file, even at the same count, requires a new confirmation.
        try await shell("git restore file && echo dependency > Package.resolved", in: root)
        await model.confirmMerge(first)
        #expect(first.failure != nil && model.merge === first)
        #expect(!FileManager.default.fileExists(atPath: fixture.repo.appending(path: "Package.resolved").path))
        await model.requestMerge()
        let second = try #require(model.merge)
        #expect(second.outsidePaths == ["Package.resolved"])
        second.message = "Update package"
        await model.confirmMerge(second)
        #expect(model.merge == nil && second.failure == nil)
        #expect(
            try String(contentsOf: fixture.repo.appending(path: "Package.resolved"), encoding: .utf8) == "dependency\n"
        )
        #expect(
            try String(contentsOf: fixture.repo.appending(path: "Packages/A/file.swift"), encoding: .utf8)
                == "changed\n"
        )
        model.close()
        await model.sessions.closeAll()
    }

    @Test func mergeShowsTheSessionReadOnlyAndClosesTheSheets() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let model = fixture.model
        await fixture.owner.send("Add a greeting\nPlease")
        try "hello".write(
            to: URL(filePath: fixture.record.workingDirectory).appending(path: "greeting"),
            atomically: true,
            encoding: .utf8
        )
        #expect(model.canMerge && model.mergeCommandTitle == "Merge into main…")
        await model.files.attach(fixture.record)
        model.toggleReview()
        #expect(model.isReviewShown)

        await model.requestMerge()
        let request = try #require(model.merge)
        #expect(request.title == "Merge into main")
        #expect(request.check == .ready(baseBranch: "main", files: 1, commits: 0, paths: ["greeting"]))
        #expect(request.message == "Add a greeting" && request.canMerge && !request.isBlocked)
        request.message = "  \n"
        #expect(!request.canMerge)
        request.message = "Add a greeting"

        await model.confirmMerge(request)
        #expect(model.merge == nil && model.review == nil && !model.showingReview && model.alertMessage == nil)
        #expect(model.sessions.owners.isEmpty)
        guard case .merged(let commit, "main") = try #require(model.restored?.transcript.worktreeOutcome) else {
            Issue.record("The merge was not recorded.")
            return
        }
        #expect(model.outcome(of: try #require(model.restored).session.id) == .merged(commit: commit, into: "main"))
        #expect(!model.canMerge && !model.canDiscard && !model.canContinue && model.filesSession == nil)
        #expect(try String(contentsOf: fixture.repo.appending(path: "greeting"), encoding: .utf8) == "hello")
    }

    @Test func blockersAndConflictsStayInTheSheet() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let model = fixture.model
        try "session".write(
            to: URL(filePath: fixture.record.workingDirectory).appending(path: "file"),
            atomically: true,
            encoding: .utf8
        )
        try "edited".write(to: fixture.repo.appending(path: "file"), atomically: true, encoding: .utf8)
        await model.requestMerge()
        let blocked = try #require(model.merge)
        #expect(
            blocked.check
                == .blocked(
                    "The project checkout has uncommitted changes to tracked files. Commit or stash them to merge."
                )
        )
        #expect(blocked.isBlocked && !blocked.canMerge)

        try await shell("git commit -qam Base", in: fixture.repo)
        await model.requestMerge()
        let request = try #require(model.merge)
        #expect(
            request !== blocked && request.check == .ready(baseBranch: "main", files: 1, commits: 0, paths: ["file"])
        )
        request.message = "Conflicting"
        await model.confirmMerge(request)
        #expect(model.merge === request && !request.isMerging)
        #expect(request.failure == .conflicts(["file"]))
        #expect(request.message == "Conflicting" && request.canMerge)
        #expect(fixture.owner.isLive && model.canMerge && model.outcomes.isEmpty)
        await model.sessions.closeAll()
    }

    @Test func aKeptWorktreeIsReportedAfterTheSheetsCloseAndDiscardFinishesIt() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let model = fixture.model
        let path = fixture.record.workingDirectory
        try "hello".write(to: URL(filePath: path).appending(path: "greeting"), atomically: true, encoding: .utf8)
        // A locked worktree needs a second --force, so Git refuses to remove it after the commit.
        try await shell("git worktree lock '\(path)'", in: fixture.repo)
        await model.requestMerge()
        let request = try #require(model.merge)
        request.message = "Locked"

        await model.confirmMerge(request)
        #expect(model.merge == nil && request.failure == nil)
        #expect(model.alertTitle == "The Merge Did Not Finish")
        #expect(model.alertMessage?.contains("Use Discard Worktree… to remove it.") == true)
        #expect(model.leftoverWorktrees == [fixture.record.id] && model.canDiscard(fixture.record))
        guard case .merged(_, "main") = model.outcomes[fixture.record.id] else {
            Issue.record("The merge was not recorded.")
            return
        }
        await model.requestDiscard(fixture.record)
        let pending = try #require(model.pendingDiscard)
        #expect(pending.message.contains("0 uncommitted files"))
        #expect(!pending.message.contains("1 commit"))

        try await shell("git worktree unlock '\(path)'", in: fixture.repo)
        model.alertMessage = nil
        await model.confirmDiscard(pending)
        #expect(model.alertMessage == nil && model.leftoverWorktrees.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path) && !model.canDiscard(fixture.record))
        guard case .merged = model.outcomes[fixture.record.id] else {
            Issue.record("Discard replaced the merge.")
            return
        }
        #expect(try await model.sessions.deleteSummary(fixture.record) == .merged)
    }

    @Test func bothConfirmationsWarnAboutWorkCreatedDuringTheFinalCommit() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let model = fixture.model
        let record = fixture.record
        let root = URL(filePath: record.workingDirectory)
        try await shell("echo updated > file", in: root)
        let hook = fixture.repo.appending(path: ".git/hooks/pre-commit")
        try "#!/bin/sh\necho late > '\(root.path)/late'\n".write(to: hook, atomically: true, encoding: .utf8)
        try await shell("chmod +x .git/hooks/pre-commit && git config core.hooksPath .git/hooks", in: fixture.repo)
        await model.requestMerge()
        let request = try #require(model.merge)
        request.message = "Update"
        await model.confirmMerge(request)
        #expect(model.leftoverWorktrees == [record.id])
        model.alertMessage = nil

        func checkWarnings(_ expected: String) async throws {
            await model.requestDiscard(record)
            let discard = try #require(model.pendingDiscard)
            model.pendingDiscard = nil
            await model.requestDelete(record)
            let delete = try #require(model.pendingDelete)
            model.pendingDelete = nil
            #expect(delete.summary == .worktree(discard.summary))
            #expect(discard.summary?.commits == nil)
            for message in [discard.message, delete.message] {
                #expect(message.contains(expected))
                #expect(message.contains("will be deleted"))
                #expect(message.contains("commits outside the merge will be lost"))
                #expect(!message.contains("already merged"))
                #expect(!message.contains("1 commit") && !message.contains("2 commits"))
            }
        }
        try await checkWarnings("1 uncommitted file")
        try await shell("git add late && git -c core.hooksPath=/dev/null commit -qm Late", in: root)
        try await checkWarnings("0 uncommitted files")
        #expect(try String(contentsOf: root.appending(path: "late"), encoding: .utf8) == "late\n")
    }

    @Test func theSummaryCountsFilesAndCommits() {
        #expect(
            MergeSheet.summary(base: "main", files: 1, commits: 1)
                == "1 changed file and 1 commit become one commit on main. Uncommitted changes are included."
        )
        #expect(MergeSheet.summary(base: "dev", files: 3, commits: 0).hasPrefix("3 changed files and 0 commits"))
    }
}

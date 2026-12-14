//
//  SyncSafetyTests.swift
//  PathDiffTests
//
//  Large folders and safe syncing: free space checks, conflicts, the sync log, iCloud
//  placeholders and long-running scans.
//

import Foundation
import Synchronization
import Testing

@Suite("Sync safety and scale", .serialized)
struct SyncSafetyTests {
    private let rules = ScanRules(matcher: IgnoreMatcher(patterns: IgnoreMatcher.defaultPatterns), respectsGitIgnore: false)

    private func scan(_ fixture: FolderFixture, moves detect: Bool = false) async throws -> (nodes: [DiffNode], moves: MoveMap) {
        let scanner = FolderScanner(cacheDirectory: nil)
        let nodes = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions()).nodes
        return (nodes, detect ? try await scanner.detectMoves(in: nodes) : MoveMap())
    }

    /// A service that copies for real (no clones), as on exFAT or a network drive.
    private func service(_ fixture: FolderFixture) -> FileManagerService {
        FileManagerService(backupDirectory: fixture.root.appending(path: "backups"), allowsCloning: false)
    }

    private func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path(percentEncoded: false))
    }

    // MARK: Planning is linear

    @Test func planningA150000FileTreeWith20000MovesIsFast() {
        let root = URL(fileURLWithPath: "/nonexistent-pathdiff")
        let left = root.appending(path: "L")
        let right = root.appending(path: "R")
        let date = Date(timeIntervalSinceReferenceDate: 700_000_000)
        func file(_ path: String, _ status: FileStatus) -> DiffNode {
            let metadata = ItemMetadata(kind: .file, size: 1_000, modificationDate: date)
            return DiffNode(
                name: (path as NSString).lastPathComponent, relativePath: path,
                leftURL: status == .rightOnly ? nil : left.appending(path: path), rightURL: status == .leftOnly ? nil : right.appending(path: path),
                leftMetadata: status == .rightOnly ? nil : metadata, rightMetadata: status == .leftOnly ? nil : metadata,
                status: status, children: nil
            )
        }
        func folder(_ path: String, _ status: FileStatus, _ children: [DiffNode]) -> DiffNode {
            let metadata = ItemMetadata(kind: .directory, size: 0, modificationDate: date)
            return DiffNode(
                name: path, relativePath: path,
                leftURL: status == .rightOnly ? nil : left.appending(path: path), rightURL: status == .leftOnly ? nil : right.appending(path: path),
                leftMetadata: status == .rightOnly ? nil : metadata, rightMetadata: status == .leftOnly ? nil : metadata,
                status: status, children: children
            )
        }
        var tree: [DiffNode] = []
        var moves = MoveMap()
        for index in 0..<150 {
            var children = (0..<866).map { file("d\(index)/same\($0).jpg", .identical) }
            var moved: [DiffNode] = []
            for item in 0..<134 {
                children.append(file("d\(index)/moved\(item).jpg", .leftOnly))
                moved.append(file("old\(index)/moved\(item).jpg", .rightOnly))
                moves.insert(MoveMatch(leftPath: "d\(index)/moved\(item).jpg", rightPath: "old\(index)/moved\(item).jpg", isExact: true, isDirectory: false))
            }
            tree.append(folder("d\(index)", .modified, children))
            tree.append(folder("old\(index)", .rightOnly, moved))
        }
        var options = BatchSyncOptions()
        options.deleteExtras = true

        let clock = ContinuousClock()
        let start = clock.now
        let plan = BatchSyncPlanner.plan(scope: nil, tree: tree, moves: moves, options: options, leftRoot: left, rightRoot: right)
        let elapsed = clock.now - start
        if let output = ProcessInfo.processInfo.environment["PATHDIFF_BENCH_OUT"] {
            try? "Planning 150,000 files and 20,100 moves: \(elapsed)\n".write(toFile: output, atomically: true, encoding: .utf8)
        }

        #expect(plan.operations(of: .rename).count == 20_100)
        #expect(plan.operations(of: .trash).count == 150, "each emptied folder is trashed after its files are renamed out")
        #expect(plan.operations(of: .copy).isEmpty)
        // 1.0 took minutes here (quadratic). The plan's target is 0.5 s in a release build;
        // this debug-build bound only catches a return to quadratic time.
        #expect(elapsed < .seconds(3), "planned in \(elapsed)")
    }

    @MainActor
    @Test func theDryRunIsMadeOffTheMainThread() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "a.txt", "new\n")
        try fixture.write(.right, "a.txt", "old\n")
        let viewModel = try await makeWindow(fixture)
        viewModel.beginBatchSync()
        #expect(viewModel.batchSync?.isPlanning == true, "the sheet opens at once and shows Planning…")
        await viewModel.batchPlanIsReady()
        #expect(viewModel.batchSync?.isPlanning == false)
        #expect(viewModel.batchSync?.plan.operations.map(\.path) == ["a.txt"])
    }

    // MARK: Unticks are kept; newer destination files start unticked

    @MainActor
    @Test func unticksSurviveOptionChangesAndNewerFilesStartUnticked() async throws {
        let fixture = try FolderFixture()
        let old = Date(timeIntervalSinceNow: -86_400)
        try setModified(try fixture.write(.left, "older-at-source.txt", "source\n"), old)
        try setModified(try fixture.write(.right, "older-at-source.txt", "edited later in the backup\n"), Date())
        try fixture.write(.left, "a.txt", "new\n")
        try setModified(try fixture.write(.right, "a.txt", "old\n"), old)
        try fixture.write(.left, "b.txt", "new\n")
        try setModified(try fixture.write(.right, "b.txt", "old\n"), old)
        try fixture.write(.right, "extra.txt", "extra\n")
        let viewModel = try await makeWindow(fixture)

        viewModel.beginBatchSync()
        await viewModel.batchPlanIsReady()
        func operation(_ path: String) -> SyncOperation? { viewModel.batchSync?.plan.operations.first { $0.path == path } }
        func isIncluded(_ path: String) -> Bool {
            guard let session = viewModel.batchSync, let operation = operation(path) else { return false }
            return !session.excluded.contains(operation.id)
        }
        #expect(operation("older-at-source.txt")?.destinationIsNewer == true)
        #expect(!isIncluded("older-at-source.txt"), "a newer file in the destination isn't replaced by default")
        #expect(isIncluded("a.txt") && isIncluded("b.txt"))

        // The user unticks a file, then changes an option: the untick stays.
        viewModel.setBatchOperation(try #require(operation("a.txt")).id, included: false)
        viewModel.updateBatchSync { $0.options.deleteExtras = true }
        await viewModel.batchPlanIsReady()
        #expect(operation("extra.txt")?.kind == .trash, "the plan was made again")
        #expect(!isIncluded("a.txt"), "1.0 cleared the user's unticks here")
        #expect(isIncluded("b.txt"))

        // Turning the protection off ticks the newer file; turning it on unticks it again.
        viewModel.updateBatchSync { $0.options.keepNewerFiles = false }
        await viewModel.batchPlanIsReady()
        #expect(isIncluded("older-at-source.txt"))
        #expect(!isIncluded("a.txt"))
        viewModel.updateBatchSync { $0.options.keepNewerFiles = true }
        await viewModel.batchPlanIsReady()
        #expect(!isIncluded("older-at-source.txt"))

        // Ticking it by hand is a choice that is kept too.
        viewModel.setBatchOperation(try #require(operation("older-at-source.txt")).id, included: true)
        viewModel.updateBatchSync { $0.options.deleteExtras = false }
        await viewModel.batchPlanIsReady()
        #expect(isIncluded("older-at-source.txt"))
        viewModel.cancelBatchSync()
    }

    // MARK: A drive without a Trash

    @Test func onADriveWithoutATrashExtrasAreDeletedOnlyAfterConfirmingAndComeBackOnUndo() async throws {
        let fixture = try FolderFixture()
        try fixture.writeBoth("same.txt", "same\n")
        try fixture.write(.right, "extra.txt", "extra\n")
        try fixture.write(.right, "old/inside.txt", "inside\n")
        let (nodes, moves) = try await scan(fixture)
        var options = BatchSyncOptions()
        options.deleteExtras = true
        let plan = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right, sidesWithoutTrash: [.right])
        #expect(plan.operations(of: .trash).allSatisfy { $0.deletesPermanently })
        #expect(plan.operations(of: .trash).count == 2)

        let (record, _) = await service(fixture).execute(plan, excluding: []) { _ in }
        #expect(record.failures.isEmpty)
        #expect(record.trashed.isEmpty, "nothing went to a Trash")
        #expect(!fixture.exists(.right, "extra.txt") && !fixture.exists(.right, "old"))
        #expect(record.snapshots != nil)

        try await service(fixture).revert(record)
        #expect(try fixture.read(.right, "extra.txt") == "extra\n")
        #expect(try fixture.read(.right, "old/inside.txt") == "inside\n")
    }

    @MainActor
    @Test func permanentDeletionMustBeConfirmed() throws {
        let viewModel = DiffViewModel(settings: testSettings(), scanner: FolderScanner(cacheDirectory: nil))
        var session = BatchSyncSession(selectionIDs: [])
        var operation = SyncOperation(id: 0, kind: .trash, destination: .right, path: "x", previousPath: nil, isFolder: false,
                                      fileCount: 1, bytes: 1, overwrites: false, steps: [], targetURL: nil, renameDestination: nil)
        operation.deletesPermanently = true
        session.plan.operations = [operation]
        #expect(viewModel.batchSyncBlocker(session) != nil)
        session.confirmsPermanentDeletion = true
        #expect(viewModel.batchSyncBlocker(session) == nil)
        session.excluded = [0]
        session.confirmsPermanentDeletion = false
        #expect(viewModel.batchSyncBlocker(session) == nil, "nothing is deleted once it is unticked")
    }

    // MARK: Free space, failures, the log, verify

    @MainActor
    @Test func aSyncThatDoesntFitIsRefusedBeforeWritingAnything() throws {
        let viewModel = DiffViewModel(settings: testSettings(), scanner: FolderScanner(cacheDirectory: nil))
        var session = BatchSyncSession(selectionIDs: [])
        var update = SyncOperation(id: 0, kind: .copy, destination: .right, path: "big.mov", previousPath: nil, isFolder: false,
                                   fileCount: 1, bytes: 5_000, overwrites: true, steps: [], targetURL: nil, renameDestination: nil)
        update.replacedBytes = 4_000
        let add = SyncOperation(id: 1, kind: .copy, destination: .right, path: "new.mov", previousPath: nil, isFolder: false,
                                fileCount: 1, bytes: 2_000, overwrites: false, steps: [], targetURL: nil, renameDestination: nil)
        session.plan.operations = [update, add]
        #expect(session.plan.addedBytes(excluding: []) == [.right: 3_000], "an update only adds the difference")
        session.volumes.availableBytes = [.right: 2_500, .left: 1]
        let shortfall = try #require(viewModel.batchSyncSpaceShortfall(session))
        #expect(shortfall.side == .right && shortfall.needed == 3_000 && shortfall.available == 2_500)
        #expect(viewModel.batchSyncBlocker(session) != nil)
        session.excluded = [1]
        #expect(viewModel.batchSyncSpaceShortfall(session) == nil)
        session.excluded = []
        session.volumes.copiesAreClones = true
        #expect(viewModel.batchSyncSpaceShortfall(session) == nil, "clones on the same APFS volume take no space")
    }

    @Test func oneUnreadableFileDoesntStopTheSyncAndHoldsBackDeletions() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "a.txt", "a\n")
        try fixture.write(.left, "b.txt", "b\n")
        try fixture.write(.left, "c.txt", "c\n")
        try fixture.write(.right, "extra.txt", "extra\n")
        let (nodes, moves) = try await scan(fixture)
        var options = BatchSyncOptions()
        options.deleteExtras = true
        let plan = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right, sidesWithoutTrash: [.right])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.url(.left, "b.txt").path(percentEncoded: false))

        let (record, _) = await service(fixture).execute(plan, excluding: []) { _ in }
        #expect(record.stopReason == nil, "the sync went on")
        #expect(record.failures.map(\.path) == ["b.txt"])
        #expect(try fixture.read(.right, "a.txt") == "a\n")
        #expect(try fixture.read(.right, "c.txt") == "c\n")
        #expect(!fixture.exists(.right, "b.txt"))
        #expect(record.held.map(\.path) == ["extra.txt"], "after a failure nothing is deleted permanently")
        #expect(fixture.exists(.right, "extra.txt"))

        let log = BatchSyncLog.text(record: record, plan: plan, excluded: [], options: options, leftName: "main", rightName: "other")
        #expect(log.contains("FAILED  b.txt — "))
        #expect(log.contains("HELD    extra.txt — "))
        #expect(log.contains("ADD     a.txt"))
        #expect(log.contains("2 done, 1 failed, 1 skipped"))
    }

    @Test func copiesReportBytesAndStopInsideALargeFile() throws {
        let fixture = try FolderFixture()
        let source = fixture.url(.left, "big.bin")
        try Data(count: 48 << 20).write(to: source)
        let destination = fixture.url(.right, "big.bin")

        var reports: [Int64] = []
        try FileManagerService.copyFile(from: source, to: destination, cloning: false) { copied in
            reports.append(copied)
            return true
        }
        #expect(!reports.isEmpty)
        #expect(reports == reports.sorted(), "bytes only go up")
        #expect(FileManager.default.contentsEqual(atPath: source.path(percentEncoded: false), andPath: destination.path(percentEncoded: false)))

        let stopped = fixture.url(.right, "stopped.bin")
        #expect(throws: CancellationError.self) {
            try FileManagerService.copyFile(from: source, to: stopped, cloning: false) { copied in copied < 4 << 20 }
        }
        #expect(!fixture.exists(.right, "stopped.bin"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.right.path(percentEncoded: false)).filter { $0.contains(".pathdiff-") }
        #expect(leftovers.isEmpty, "the temporary file is removed")
    }

    @Test func verifyComparesWhatReachedTheDisk() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "one.txt", String(repeating: "a", count: 100_000))
        try fixture.write(.right, "two.txt", String(repeating: "a", count: 99_999) + "b")
        #expect(try !FileManagerService.contentsMatch(fixture.url(.left, "one.txt"), fixture.url(.right, "two.txt")))
        #expect(try FileManagerService.contentsMatch(fixture.url(.left, "one.txt"), fixture.url(.left, "one.txt")))

        try fixture.write(.left, "folder/x.txt", "x\n")
        let (nodes, moves) = try await scan(fixture)
        var options = BatchSyncOptions()
        options.verifyCopies = true
        let plan = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right)
        let (record, _) = await service(fixture).execute(plan, excluding: [], verify: true) { _ in }
        #expect(record.failures.isEmpty)
        #expect(try fixture.read(.right, "folder/x.txt") == "x\n")
    }

    // MARK: Merge conflicts

    @Test func aConflictIsWrittenOnlyWhenResolvedAndUndoRestoresIt() async throws {
        let fixture = try FolderFixture()
        let date = Date(timeIntervalSinceNow: -3_600)
        try setModified(try fixture.write(.left, "notes.txt", "left version\n"), date)
        try setModified(try fixture.write(.right, "notes.txt", "right version\n"), date)
        let (nodes, moves) = try await scan(fixture)
        var options = BatchSyncOptions()
        options.mode = .merge

        let unresolved = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right)
        #expect(unresolved.conflicts.map(\.path) == ["notes.txt"])
        #expect(unresolved.operations.isEmpty, "an unresolved conflict is never written")

        options.conflictResolutions["notes.txt"] = .left
        let resolved = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right)
        #expect(resolved.conflicts.first?.resolution == .left)
        let copies = resolved.operations(of: .copy)
        #expect(copies.count == 1 && copies[0].destination == .right && copies[0].resolvesConflict && copies[0].overwrites)

        let service = service(fixture)
        let (record, _) = await service.execute(resolved, excluding: []) { _ in }
        #expect(record.completedOperations == 1)
        #expect(try fixture.read(.right, "notes.txt") == "left version\n")
        try await service.revert(record)
        #expect(try fixture.read(.right, "notes.txt") == "right version\n")
        #expect(try fixture.read(.left, "notes.txt") == "left version\n")
    }

    // MARK: Move detection keeps its work

    @Test func cancelledMoveDetectionKeepsWhatItHashed() async throws {
        let fixture = try FolderFixture()
        // Same sizes on both sides, so every file must be read.
        for index in 0..<200 {
            try Data(repeating: UInt8(index % 251), count: 128 << 10).write(to: fixture.url(.left, "l\(index).bin"))
            try Data(repeating: UInt8((index + 7) % 251), count: 128 << 10).write(to: fixture.url(.right, "r\(index).bin"))
        }
        let scanner = FolderScanner(cacheDirectory: nil)
        let nodes = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions()).nodes

        let firstTotal = Mutex(0)
        // Its own task, cancelled as soon as the first batch is done, as a change in the
        // folders would.
        let first = Task {
            try await scanner.detectMoves(in: nodes) { progress in
                firstTotal.withLock { $0 = max($0, progress.totalFiles) }
                if progress.hashedFiles > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let outcome = await first.result
        guard case .failure(let error) = outcome else {
            Issue.record("detection finished before it could be cancelled")
            return
        }
        #expect(error is CancellationError)
        #expect(firstTotal.withLock { $0 } == 400)

        let secondTotal = Mutex(0)
        _ = try await scanner.detectMoves(in: nodes) { progress in
            secondTotal.withLock { $0 = max($0, progress.totalFiles) }
        }
        let remaining = secondTotal.withLock { $0 }
        #expect(remaining < 400, "1.0 threw away everything a cancelled run had hashed; \(remaining) files were read again")
    }

    @Test func onlyChangesToOneSidedItemsRestartMoveDetection() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "edited.txt", "new\n")
        try fixture.write(.right, "edited.txt", "old\n")
        try fixture.write(.left, "folder/new.txt", "new\n")
        try fixture.writeBoth("folder/same.txt", "same\n")
        let (nodes, _) = try await scan(fixture)
        #expect(!DiffViewModel.affectsMoveCandidates(["edited.txt"], old: nodes, new: nodes), "an edit of a file on both sides can't create a move")
        #expect(!DiffViewModel.affectsMoveCandidates(["gone.txt"], old: nodes, new: nodes))
        #expect(DiffViewModel.affectsMoveCandidates(["folder/new.txt"], old: nodes, new: nodes))
        #expect(DiffViewModel.affectsMoveCandidates(["folder"], old: nodes, new: nodes), "a folder with a one-sided file inside")
        #expect(DiffViewModel.affectsMoveCandidates([""], old: nodes, new: nodes))
    }

    // MARK: Helpers

    private func testSettings() -> AppSettings {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "PathDiffTests-\(UUID().uuidString)")!)
        settings.watchForChanges = false
        return settings
    }

    @MainActor
    private func makeWindow(_ fixture: FolderFixture) async throws -> DiffViewModel {
        let viewModel = DiffViewModel(settings: testSettings(), scanner: FolderScanner(cacheDirectory: nil))
        viewModel.setFolder(fixture.left, for: .left)
        viewModel.setFolder(fixture.right, for: .right)
        try await waitUntil("scan") { viewModel.hasScanned && !viewModel.isScanning && !viewModel.isDetectingMoves }
        return viewModel
    }
}

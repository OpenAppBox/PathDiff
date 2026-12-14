//
//  DataSafetyTests.swift
//  PathDiffTests
//
//  Regression tests for data safety: backups that never load files into memory, edited
//  moves that never overwrite, and Trash undo that puts items back.
//

import Darwin
import Foundation
import SwiftUI
import Testing

@Suite("Data safety", .serialized)
struct DataSafetyTests {
    private let rules = ScanRules(matcher: IgnoreMatcher(patterns: IgnoreMatcher.defaultPatterns), respectsGitIgnore: false)

    // MARK: Helpers

    /// A file of `size` bytes that takes almost no disk space: a few bytes at each end.
    private func makeSparseFile(at url: URL, size: Int64, marker: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: Data(marker.utf8))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.seek(toOffset: UInt64(size) - UInt64(marker.utf8.count))
        try handle.write(contentsOf: Data(marker.utf8))
        try handle.close()
    }

    /// The first and last bytes of a file, without reading the rest.
    private func ends(of url: URL, count: Int = 16) throws -> (Data, Data, Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        let head = try handle.read(upToCount: count) ?? Data()
        try handle.seek(toOffset: UInt64(max(0, size - Int64(count))))
        let tail = try handle.read(upToCount: count) ?? Data()
        return (head, tail, size)
    }

    /// The process's peak physical memory footprint so far.
    private func peakFootprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.ledger_phys_footprint_peak) : 0
    }

    private func tag(of url: URL) -> Data? {
        let name = "com.apple.metadata:_kMDItemUserTags"
        let size = getxattr(url.path(percentEncoded: false), name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path(percentEncoded: false), name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        return read == size ? data : nil
    }

    private func setTag(_ url: URL) throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0)
        let result = plist.withUnsafeBytes {
            setxattr(url.path(percentEncoded: false), "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, plist.count, 0, XATTR_NOFOLLOW)
        }
        #expect(result == 0)
    }

    private func creationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.creationDate] as? Date
    }

    // MARK: Backups never load files into memory

    @Test func captureOfAHugeFileNeverLoadsIt() async throws {
        let fixture = try FolderFixture()
        let huge = fixture.url(.right, "video.mov")
        try makeSparseFile(at: huge, size: 1 << 30, marker: "1GB-sparse-video")
        let backups = fixture.root.appending(path: "backups", directoryHint: .isDirectory)

        // Without clones (exFAT, HFS+, SMB): over the limit, so no backup, decided from the size
        // alone. 1.0 read the whole file first (peak memory +1 GB).
        let before = peakFootprint()
        let copied = try await FileManagerService(backupDirectory: backups, allowsCloning: false).capture([huge])
        #expect(copied == nil)

        // With clones (APFS): backed up at any size, instantly.
        let cloned = try #require(try await FileManagerService(backupDirectory: backups).capture([huge]))
        let after = peakFootprint()
        // The peak is the whole test process's, and other suites run alongside (the 150,000-node
        // planning test among them), so the bound leaves room for them. Reading the file
        // would add 1 GB.
        #expect(after - before < 512 * 1024 * 1024, "peak memory grew by \((after - before) / 1_048_576) MB")
        guard case .file(let blob, _) = cloned.first?.state else {
            Issue.record("expected a file backup")
            return
        }
        #expect(blob.size == 1 << 30)
        let (_, tail, size) = try ends(of: blob.url)
        #expect(size == 1 << 30)
        #expect(String(decoding: tail, as: UTF8.self) == "1GB-sparse-video")
    }

    @Test func undoOf300MegabytesWorksWithClonesAndNeedsCopiesWithin128() async throws {
        let fixture = try FolderFixture()
        var urls: [URL] = []
        for index in 0..<3 {
            let url = fixture.url(.right, "media/part\(index).bin")
            try makeSparseFile(at: url, size: 100 << 20, marker: "original-\(index)")
            urls.append(url)
        }
        let backups = fixture.root.appending(path: "backups", directoryHint: .isDirectory)

        // Without clones, 300 MB is over the 128 MB undo limit: the Copy confirmation says
        // "too large to undo" before anything is written.
        let copying = FileManagerService(backupDirectory: backups, allowsCloning: false)
        #expect(!copying.clonesBackups(of: fixture.right))
        #expect(try await copying.capture(urls) == nil)

        // With clones: back up, overwrite, undo.
        let service = FileManagerService(backupDirectory: backups)
        #expect(service.clonesBackups(of: fixture.right))
        let snapshots = try #require(try await service.capture(urls))
        for (index, url) in urls.enumerated() {
            try Data("replaced-\(index)".utf8).write(to: url)
        }
        try await service.restore(snapshots)
        for (index, url) in urls.enumerated() {
            let (head, _, size) = try ends(of: url, count: "original-\(index)".utf8.count)
            #expect(size == 100 << 20)
            #expect(String(decoding: head, as: UTF8.self) == "original-\(index)")
        }
    }

    @Test func historyBackupsAreFilesAndRevert() async throws {
        let fixture = try FolderFixture()
        let file = try fixture.write(.right, "notes.txt", "before\n")
        let service = FileManagerService(backupDirectory: fixture.root.appending(path: "backups"))
        let snapshots = try #require(try await service.capture([file]))
        try Data("after\n".utf8).write(to: file)

        let store = HistoryStore(directory: fixture.root.appending(path: "History", directoryHint: .isDirectory))
        let entry = HistoryEntry(
            id: UUID(), date: .now, kind: .copy, title: "Copy", leftRoot: fixture.left.path(percentEncoded: false),
            rightRoot: fixture.right.path(percentEncoded: false), leftBookmark: nil, rightBookmark: nil, direction: .leftToRight,
            items: [], itemCount: 1
        )
        let stored = await store.record(entry, snapshots: snapshots, renames: [])
        #expect(stored.hasBackup)
        #expect(stored.backupBytes == 7)

        // The undo backup can go (quitting removes this launch's); the History has its own copy.
        try FileManager.default.removeItem(at: fixture.root.appending(path: "backups"))
        let data = try #require(await store.revertData(for: entry.id))
        try await service.restore(data.snapshots)
        #expect(try fixture.read(.right, "notes.txt") == "before\n")
    }

    // MARK: Trash undo puts items back

    @Test func trashUndoPutsBackAnySizeWithTagsAndDates() async throws {
        let fixture = try FolderFixture()
        let big = fixture.url(.right, "Footage/raw.mov")
        try makeSparseFile(at: big, size: 500 << 20, marker: "raw-footage")
        let small = try fixture.write(.right, "Footage/notes.txt", "shot list\n")
        try setTag(small)
        let created = Date(timeIntervalSinceReferenceDate: 600_000_000)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: small.path(percentEncoded: false))
        let folder = fixture.url(.right, "Footage")

        let service = FileManagerService(backupDirectory: fixture.root.appending(path: "backups"), allowsCloning: false)
        let result = try await service.trashWithBackup([folder])
        #expect(result.snapshots == nil, "500 MB without clones is over the backup limit")
        #expect(result.trashed.count == 1)
        #expect(!fixture.exists(.right, "Footage"))

        try await service.restore(result.snapshots ?? [], trashed: result.trashed)
        #expect(fixture.exists(.right, "Footage/raw.mov"))
        #expect(try ends(of: big).2 == 500 << 20)
        #expect(tag(of: small) != nil, "Finder tags survive")
        #expect(creationDate(of: small) == created, "the creation date survives")
        #expect(!FileManager.default.fileExists(atPath: result.trashed[0].trashed), "the item left the Trash")
    }

    @Test func trashUndoUsesTheBackupWhenTheTrashWasEmptied() async throws {
        let fixture = try FolderFixture()
        let file = try fixture.write(.right, "old/report.txt", "keep me\n")
        let service = FileManagerService(backupDirectory: fixture.root.appending(path: "backups"))
        let result = try await service.trashWithBackup([fixture.url(.right, "old")])
        #expect(result.snapshots != nil)
        try FileManager.default.removeItem(atPath: try #require(result.trashed.first).trashed)   // the Trash was emptied

        try await service.restore(result.snapshots ?? [], trashed: result.trashed)
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep me\n")
    }

    @Test func trashUndoSaysSoWhenTheItemIsGone() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.right, "gone.txt", "bye\n")
        let service = FileManagerService(backupDirectory: fixture.root.appending(path: "backups"))
        let (trashed, error) = await service.moveToTrash([fixture.url(.right, "gone.txt")])
        #expect(error == nil)
        try FileManager.default.removeItem(atPath: try #require(trashed.first).trashed)

        await #expect(throws: FileOperationError.self) {
            try await service.restore([], trashed: trashed)
        }
    }

    // MARK: An edited move never overwrites

    @Test func differentVideosWithTheSameNameAreNotPaired() async throws {
        let fixture = try FolderFixture()
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: fixture.url(.left, "Trip/clip.mov").creatingParent())
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: fixture.url(.right, "Old/clip.mov").creatingParent())
        let scanner = FolderScanner(cacheDirectory: nil)
        let nodes = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions()).nodes
        let moves = try await scanner.detectMoves(in: nodes)
        #expect(moves.isEmpty)
    }

    @Test func mirrorOfAnEditedMoveTrashesTheOldFileInsteadOfOverwritingIt() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "Trip/clip.mov", "the new video")
        try fixture.write(.right, "Old/clip.mov", "a different video")
        let scanner = FolderScanner(cacheDirectory: nil)
        let nodes = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions()).nodes
        // As if the two had been paired as "moved and edited" (a guess that can be wrong).
        var moves = MoveMap()
        moves.insert(MoveMatch(leftPath: "Trip/clip.mov", rightPath: "Old/clip.mov", isExact: false, isDirectory: false))

        var options = BatchSyncOptions()
        options.deleteExtras = true
        let plan = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right)
        #expect(plan.operations(of: .rename).isEmpty)
        #expect(plan.operations.allSatisfy { !$0.overwrites }, "nothing is overwritten")
        #expect(plan.operations(of: .trash).map(\.path).contains("Old/clip.mov"))

        let service = FileManagerService(backupDirectory: fixture.root.appending(path: "backups"))
        let (record, error) = await service.execute(plan, excluding: []) { _ in }
        #expect(error == nil)
        #expect(try fixture.read(.right, "Trip/clip.mov") == "the new video")
        let trashedVideo = try #require(record.trashed.first { $0.original.hasSuffix("Old/clip.mov") })
        #expect(try String(contentsOfFile: trashedVideo.trashed, encoding: .utf8) == "a different video", "the old video is in the Trash")

        try await service.revert(record)
        #expect(try fixture.read(.right, "Old/clip.mov") == "a different video")
        #expect(!fixture.exists(.right, "Trip/clip.mov"))
    }
}

private extension URL {
    /// The URL, after creating its parent folder.
    func creatingParent() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}

// MARK: - The subscription ending never tears down an open window

@MainActor
@Suite("Subscription ending in an open window", .serialized)
struct SubscriptionEndingTests {
    private func makeWindow(_ fixture: FolderFixture) async throws -> (DiffViewModel, SyncHistory, UndoManager) {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "PathDiffTests-\(UUID().uuidString)")!)
        settings.watchForChanges = false
        let history = SyncHistory(store: HistoryStore(directory: fixture.root.appending(path: "history")))
        let viewModel = DiffViewModel(settings: settings, scanner: FolderScanner(cacheDirectory: nil), history: history)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        viewModel.undoManager = undoManager
        viewModel.setFolder(fixture.left, for: .left)
        viewModel.setFolder(fixture.right, for: .right)
        try await waitUntil("scan") { viewModel.hasScanned && !viewModel.isScanning && !viewModel.isDetectingMoves }
        return (viewModel, history, undoManager)
    }

    @Test func aWindowThatShowedItsComparisonKeepsIt() {
        typealias Gate = SubscriptionGate<EmptyView>
        #expect(Gate.screen(access: .notSubscribed, hasShownContent: true) == .content)
        #expect(Gate.screen(access: .checking, hasShownContent: true) == .content)
        #expect(Gate.screen(access: .notSubscribed, hasShownContent: false) == .offer, "new windows show the offer")
        #expect(Gate.screen(access: .checking, hasShownContent: false) == .checking)
        #expect(Gate.screen(access: .subscribed, hasShownContent: false) == .content)
    }

    @Test func aSyncRunningWhenItEndsIsRecordedAndUndoable() async throws {
        let fixture = try FolderFixture()
        for index in 0..<40 {
            try fixture.write(.left, "files/f\(index).txt", "new \(index)\n")
            try fixture.write(.right, "files/f\(index).txt", "old \(index)\n")
        }
        let (viewModel, history, undoManager) = try await makeWindow(fixture)
        var subscribed = true
        viewModel.writeAccess = { subscribed }

        viewModel.beginBatchSync()
        undoManager.beginUndoGrouping()
        viewModel.runBatchSync()
        subscribed = false   // the subscription ends while the sync runs
        try await waitUntil("sync") { viewModel.batchSync?.result != nil && !viewModel.isPerformingFileOperation }
        undoManager.endUndoGrouping()
        await history.flush()

        #expect(history.entries.first?.kind == .sync)
        #expect(undoManager.canUndo)
        #expect(try fixture.read(.right, "files/f0.txt") == "new 0\n")

        // New writes are refused with the offer; nothing changes.
        try fixture.write(.left, "late.txt", "late\n")
        viewModel.rescan()
        try await waitUntil("rescan") { !viewModel.isScanning && DiffTree.node(at: "late.txt", in: viewModel.rootNodes) != nil }
        viewModel.copy(try #require(DiffTree.node(at: "late.txt", in: viewModel.rootNodes)), direction: .leftToRight)
        #expect(viewModel.isShowingSubscriptionOffer)
        #expect(viewModel.pendingConfirmation == nil)
        #expect(!fixture.exists(.right, "late.txt"))

        // Undo still puts back what PathDiff changed.
        undoManager.undo()
        try await waitUntil("undo") { !viewModel.isPerformingFileOperation && (try? fixture.read(.right, "files/f0.txt")) == "old 0\n" }
    }

    @Test func unsavedEditsAreKeptAndSavingShowsTheOffer() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "a.txt", "left\n")
        try fixture.write(.right, "a.txt", "right\n")
        let (viewModel, _, _) = try await makeWindow(fixture)
        viewModel.select(nodeID: "a.txt")
        try await waitUntil("diff") { viewModel.textDiff != nil }
        viewModel.beginEditing()
        viewModel.updateEditedText("my unsaved edit\n", side: .right)

        viewModel.writeAccess = { false }
        viewModel.saveEdits()
        #expect(viewModel.isShowingSubscriptionOffer)
        #expect(viewModel.editSession?.isDirty == true, "the edits stay in the editor")
        #expect(viewModel.editSession?.text(.right) == "my unsaved edit\n")
        #expect(try fixture.read(.right, "a.txt") == "right\n")

        // Subscribed again (a purchase in the offer): saving works.
        viewModel.writeAccess = { true }
        viewModel.saveEdits()
        try await waitUntil("save") { viewModel.editSession?.isDirty == false && !viewModel.isPerformingFileOperation }
        #expect(try fixture.read(.right, "a.txt") == "my unsaved edit\n")
    }
}

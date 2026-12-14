//
//  FileManagerService.swift
//  PathDiff
//

import Foundation

nonisolated enum SyncDirection: String, Sendable, Hashable, Codable {
    case leftToRight
    case rightToLeft

    var source: Side { self == .leftToRight ? .left : .right }
    var destination: Side { self == .leftToRight ? .right : .left }
    var title: String { self == .leftToRight ? String(localized: "Left → Right") : String(localized: "Right → Left") }
}

nonisolated enum FileOperationError: LocalizedError {
    case fileChangedOnDisk(String)
    case destinationExists(String)
    case notInTrash(String)
    case verificationFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileChangedOnDisk(let name):
            String(localized: "“\(name)” changed on disk after it was loaded. The diff has been reloaded; please review it and try again.")
        case .destinationExists(let path):
            String(localized: "Something already exists at “\(path)”.")
        case .notInTrash(let name):
            String(localized: "“\(name)” is no longer in the Trash, so it couldn’t be put back.")
        case .verificationFailed(let name):
            String(localized: "The copy of “\(name)” doesn’t match the original. The drive may be unreliable; check the file.")
        }
    }
}

/// A copy of a file's previous contents, kept on disk rather than in memory: a clone on
/// APFS (instant, and sharing storage until either copy changes), a streamed copy elsewhere.
nonisolated struct BackupBlob: Sendable, Hashable {
    let url: URL
    let size: Int64
}

/// The state of one path before a write, used to undo (and redo) file operations.
nonisolated struct FileSnapshot: Sendable {
    enum State: Sendable {
        case file(BackupBlob, permissions: Int?)
        case symlink(destination: String)
        case directory
        case missing
    }

    let url: URL
    let state: State
}

/// An item an operation moved to the Trash, and where it went: undo moves it back, which is
/// instant at any size and keeps everything about it (tags, dates, permissions).
nonisolated struct TrashedItem: Sendable, Hashable, Codable {
    let original: String
    let trashed: String

    var originalURL: URL { URL(fileURLWithPath: original) }
    var trashedURL: URL { URL(fileURLWithPath: trashed) }
}

/// Where undo backups live while PathDiff runs. Each launch uses its own folder; folders
/// from earlier launches are removed at the next launch, since their undo steps are gone.
nonisolated enum BackupArea {
    static let root: URL = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory)
        .appending(path: Bundle.main.bundleIdentifier ?? "PathDiff", directoryHint: .isDirectory)
        .appending(path: "Undo Backups", directoryHint: .isDirectory)
    static let session: URL = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    /// Removes the folders of earlier launches. Call once at launch, before any write.
    static func removeEarlierSessions() {
        let fileManager = FileManager()
        guard let folders = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for folder in folders where folder.lastPathComponent != session.lastPathComponent {
            try? fileManager.removeItem(at: folder)
        }
    }

    /// Removes this launch's backups, when no undo step can use them any more (quitting).
    static func removeSession() {
        try? FileManager().removeItem(at: session)
    }
}

/// The concrete steps for copying a node (and, for folders, its differing contents).
nonisolated struct SyncPlan: Sendable {
    enum Step: Sendable {
        case createDirectory(URL)
        /// `replacing` is false when the destination didn't exist when planned. If something
        /// is there by the time the step runs (it appeared since, or the name differs only in
        /// case on a case-insensitive volume), the step refuses rather than overwrite it.
        case copyFile(from: URL, to: URL, replacing: Bool = true)
        case copySymlink(from: URL, to: URL, replacing: Bool = true)

        var destination: URL {
            switch self {
            case .createDirectory(let url): url
            case .copyFile(_, let url, _), .copySymlink(_, let url, _): url
            }
        }
    }

    var steps: [Step] = []
    var fileCount = 0
    var directoryCount = 0
    var totalBytes: Int64 = 0
    /// Size of the destination files that will be replaced: what undo has to back up.
    var replacedBytes: Int64 = 0
    /// Items skipped because a file and a folder share a name.
    var skippedCount = 0
    /// The shallowest paths whose tree nodes must be rescanned afterwards.
    var refreshPaths: Set<String> = []

    var isEmpty: Bool { steps.isEmpty }
    var destinationURLs: [URL] { steps.map(\.destination) }

    /// Appends another plan, skipping folders that are already being created.
    mutating func merge(_ other: SyncPlan) {
        let existingFolders = Set(steps.compactMap { step -> String? in
            if case .createDirectory(let url) = step { return url.path(percentEncoded: false) }
            return nil
        })
        for step in other.steps {
            if case .createDirectory(let url) = step, existingFolders.contains(url.path(percentEncoded: false)) { continue }
            if case .createDirectory = step { directoryCount += 1 }
            steps.append(step)
        }
        fileCount += other.fileCount
        totalBytes += other.totalBytes
        replacedBytes += other.replacedBytes
        skippedCount += other.skippedCount
        refreshPaths.formUnion(other.refreshPaths)
    }
}

nonisolated enum SyncPlanner {
    /// Plans copying `node` in `direction`. Only differing items are copied; items that exist
    /// only on the destination side are left untouched (nothing is ever deleted).
    /// Plans several nodes at once; nodes inside another selected folder are covered by it.
    static func plan(for nodes: [DiffNode], direction: SyncDirection, leftRoot: URL, rightRoot: URL) -> SyncPlan {
        let paths = Set(nodes.map(\.relativePath))
        let topLevel = nodes
            .filter { node in !DiffTree.ancestorPaths(of: node.relativePath).contains(where: paths.contains) }
            .sorted { $0.relativePath < $1.relativePath }
        var combined = SyncPlan()
        for node in topLevel {
            combined.merge(plan(for: node, direction: direction, leftRoot: leftRoot, rightRoot: rightRoot))
        }
        return combined
    }

    static func plan(for node: DiffNode, direction: SyncDirection, leftRoot: URL, rightRoot: URL) -> SyncPlan {
        let destinationRoot = direction.destination == .left ? leftRoot : rightRoot
        var refreshPath = node.relativePath

        // Parent folders that don't exist yet on the destination side.
        let fileManager = FileManager()
        var missingAncestors: [URL] = []
        var ancestor = DiffTree.parentPath(of: node.relativePath)
        while !ancestor.isEmpty {
            let url = destinationRoot.appending(path: ancestor)
            if fileManager.fileExists(atPath: url.path(percentEncoded: false)) { break }
            missingAncestors.insert(url, at: 0)
            refreshPath = ancestor
            ancestor = DiffTree.parentPath(of: ancestor)
        }

        var body = SyncPlan(refreshPaths: [refreshPath])
        collect(node, direction: direction, destinationRoot: destinationRoot, into: &body)
        guard !body.isEmpty else { return body }

        var plan = SyncPlan(refreshPaths: [refreshPath])
        plan.steps = missingAncestors.map { .createDirectory($0) } + body.steps
        plan.directoryCount = missingAncestors.count + body.directoryCount
        plan.fileCount = body.fileCount
        plan.totalBytes = body.totalBytes
        plan.replacedBytes = body.replacedBytes
        plan.skippedCount = body.skippedCount
        return plan
    }

    private static func collect(_ node: DiffNode, direction: SyncDirection, destinationRoot: URL, into plan: inout SyncPlan) {
        guard node.status != .ignored, node.status != .identical else { return }
        guard let sourceURL = node.url(on: direction.source),
              let sourceMetadata = node.metadata(on: direction.source)
        else { return }
        let destinationMetadata = node.metadata(on: direction.destination)
        let destinationURL = node.url(on: direction.destination) ?? destinationRoot.appending(path: node.relativePath)

        switch sourceMetadata.kind {
        case .directory:
            if let destinationMetadata, destinationMetadata.kind != .directory {
                plan.skippedCount += 1
                return
            }
            if destinationMetadata == nil {
                plan.steps.append(.createDirectory(destinationURL))
                plan.directoryCount += 1
            }
            for child in node.children ?? [] {
                collect(child, direction: direction, destinationRoot: destinationRoot, into: &plan)
            }
        case .file, .symlink:
            if destinationMetadata?.kind == .directory {
                plan.skippedCount += 1
                return
            }
            let replacing = destinationMetadata != nil
            plan.steps.append(sourceMetadata.kind == .file
                ? .copyFile(from: sourceURL, to: destinationURL, replacing: replacing)
                : .copySymlink(from: sourceURL, to: destinationURL, replacing: replacing))
            plan.fileCount += 1
            plan.totalBytes += sourceMetadata.size
            plan.replacedBytes += destinationMetadata?.size ?? 0
        }
    }
}

/// All file-system writes. Heavy work runs off the main actor.
nonisolated struct FileManagerService: Sendable {
    /// Undo is only offered when the backups that must really be copied fit in this budget.
    /// Clones (APFS, same volume as the backup folder) cost nothing and don't count.
    static let undoSnapshotLimit: Int64 = 128 * 1024 * 1024
    /// Best-effort backups of what goes to the Trash (undo puts the items back from the Trash;
    /// the backup only helps if the Trash was emptied meanwhile) stop at this many items.
    static let trashBackupItemLimit = 10_000
    /// Redo backs up the state an undo replaces; on volumes without clones that is a real copy.
    static let redoSnapshotLimit: Int64 = 2 * 1024 * 1024 * 1024

    /// Where captured backups are written.
    let backupDirectory: URL
    /// Off in tests, to behave as on a volume without clones (exFAT, HFS+, SMB).
    let allowsCloning: Bool

    init(backupDirectory: URL = BackupArea.session, allowsCloning: Bool = true) {
        self.backupDirectory = backupDirectory
        self.allowsCloning = allowsCloning
    }

    /// Captures the current state of `urls`, or returns `nil` if the backups that would have to
    /// be copied (not cloned) exceed `limit`, or there are more than `maxItems` paths. Sizes are
    /// checked before anything is copied, and contents are never read into memory.
    @concurrent
    func capture(_ urls: [URL], limit: Int64 = undoSnapshotLimit, maxItems: Int = .max) async throws -> [FileSnapshot]? {
        guard urls.count <= maxItems else { return nil }
        let fileManager = FileManager()
        let backupDevice = allowsCloning ? Self.cloningDevice(for: backupDirectory) : nil

        // 1. Look, without reading: what each path is, and what its backup would cost.
        enum Planned {
            case file(size: Int64, permissions: Int?)
            case ready(FileSnapshot.State)
        }
        var planned: [(URL, Planned)] = []
        planned.reserveCapacity(urls.count)
        var copiedBytes: Int64 = 0
        for url in urls {
            try Task.checkCancellation()
            let path = url.path(percentEncoded: false)
            guard let attributes = try? fileManager.attributesOfItem(atPath: path) else {
                planned.append((url, .ready(.missing)))
                continue
            }
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                planned.append((url, .ready(.directory)))
            case .typeSymbolicLink:
                planned.append((url, .ready(.symlink(destination: try fileManager.destinationOfSymbolicLink(atPath: path)))))
            default:
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                let device = (attributes[.systemNumber] as? NSNumber)?.int64Value
                if backupDevice == nil || device != backupDevice {
                    copiedBytes += size
                    if copiedBytes > limit { return nil }
                }
                planned.append((url, .file(size: size, permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue)))
            }
        }

        // 2. Back up the files, each straight to disk.
        let folder = backupDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var snapshots: [FileSnapshot] = []
        snapshots.reserveCapacity(planned.count)
        do {
            var createdFolder = false
            for (index, (url, item)) in planned.enumerated() {
                try Task.checkCancellation()
                switch item {
                case .ready(let state):
                    snapshots.append(FileSnapshot(url: url, state: state))
                case .file(let size, let permissions):
                    if !createdFolder {
                        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                        createdFolder = true
                    }
                    let blob = folder.appending(path: "\(index)")
                    try Self.cloneOrCopy(from: url, to: blob, cloning: allowsCloning)
                    snapshots.append(FileSnapshot(url: url, state: .file(BackupBlob(url: blob, size: size), permissions: permissions)))
                }
            }
        } catch {
            try? fileManager.removeItem(at: folder)
            throw error
        }
        return snapshots
    }

    /// Whether backups of files under `url` are clones (free in time and space).
    func clonesBackups(of url: URL) -> Bool {
        guard allowsCloning, let backupDevice = Self.cloningDevice(for: backupDirectory) else { return false }
        let attributes = try? FileManager().attributesOfItem(atPath: url.path(percentEncoded: false))
        return (attributes?[.systemNumber] as? NSNumber)?.int64Value == backupDevice
    }

    /// The device of the volume holding `directory` (created if needed), when it supports clones.
    private static func cloningDevice(for directory: URL) -> Int64? {
        let fileManager = FileManager()
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? directory.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true,
              let attributes = try? fileManager.attributesOfItem(atPath: directory.path(percentEncoded: false))
        else { return nil }
        return (attributes[.systemNumber] as? NSNumber)?.int64Value
    }

    /// Clones `source` when the volume allows it, else copies it in chunks (never whole into
    /// memory). Permissions, dates, tags and other extended attributes come along.
    static func cloneOrCopy(from source: URL, to destination: URL, cloning: Bool = true) throws {
        let flags = cloning ? copyfile_flags_t(COPYFILE_CLONE) : copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                copyfile(from, to, nil, flags)
            }
        }
        guard result == 0 else {
            let code = errno
            try? FileManager().removeItem(at: destination)
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: source.path(percentEncoded: false),
                NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO),
            ])
        }
    }

    /// The state, right now, of the paths that were missing in `snapshots` (taken before a
    /// write), i.e. the items the write created.
    @concurrent
    static func createdStates(of snapshots: [FileSnapshot]) async -> [URL: HistoryAfterState] {
        var states: [URL: HistoryAfterState] = [:]
        for snapshot in snapshots {
            if case .missing = snapshot.state {
                states[snapshot.url] = HistoryAfterState.current(at: snapshot.url.path(percentEncoded: false))
            }
        }
        return states
    }

    /// Puts every path back into its captured state. Items an operation moved to the Trash
    /// are moved back first; only those that are no longer there are rebuilt from `snapshots`.
    /// Paths that didn't exist are removed; those whose state differs from `created` (edited
    /// since) go to the Trash instead.
    @concurrent
    func restore(_ snapshots: [FileSnapshot], created: [URL: HistoryAfterState] = [:], trashed: [TrashedItem] = []) async throws {
        let fileManager = FileManager()
        let putBack = Self.putBack(trashed)
        let notPutBack = trashed.filter { !putBack.contains($0.original) }
        let snapshots = putBack.isEmpty ? snapshots : snapshots.filter { snapshot in
            let path = Self.plainPath(snapshot.url)
            return !putBack.contains { DiffTree.isSameOrDescendant(path, of: $0) }
        }
        // An item neither in the Trash nor backed up can't come back: say so, after restoring
        // everything else.
        let backedUp = Set(snapshots.compactMap { snapshot -> String? in
            if case .missing = snapshot.state { return nil }
            return Self.plainPath(snapshot.url)
        })
        let lost = notPutBack.filter { !backedUp.contains($0.original) }
        // Matched by path, so folder URLs with and without a trailing slash agree.
        let createdByPath = Dictionary(created.map { (Self.plainPath($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        let byDepth = snapshots.sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }

        for snapshot in byDepth {
            if case .directory = snapshot.state {
                try fileManager.createDirectory(at: snapshot.url, withIntermediateDirectories: true)
            }
        }
        for snapshot in byDepth {
            switch snapshot.state {
            case .file(let blob, let permissions):
                try Self.copyFile(from: blob.url, to: snapshot.url)
                if let permissions {
                    try? fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: snapshot.url.path(percentEncoded: false))
                }
            case .symlink(let destination):
                try Self.replaceSymlink(at: snapshot.url, destination: destination)
            case .directory, .missing:
                break
            }
        }
        for snapshot in byDepth.reversed() {
            if case .missing = snapshot.state {
                try Self.removeItemCreatedByUs(at: snapshot.url, expected: createdByPath[Self.plainPath(snapshot.url)])
            }
        }
        if let first = lost.first {
            throw FileOperationError.notInTrash(first.originalURL.lastPathComponent)
        }
    }

    /// Moves trashed items back where they were, newest first (an item trashed after its
    /// folder was emptied goes back into that folder). Returns the original paths that are back.
    static func putBack(_ items: [TrashedItem]) -> Set<String> {
        let fileManager = FileManager()
        var restored = Set<String>()
        for item in items.reversed() {
            let original = item.originalURL
            guard (try? fileManager.attributesOfItem(atPath: item.trashed)) != nil,
                  (try? fileManager.attributesOfItem(atPath: item.original)) == nil
            else { continue }
            do {
                try fileManager.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fileManager.moveItem(at: item.trashedURL, to: original)
                restored.insert(plainPath(original))
            } catch {
                continue
            }
        }
        return restored
    }

    /// Whether the file still decodes to `expected` (it wasn't changed by someone else).
    @concurrent
    func isUnchanged(_ url: URL, expected: TextDocument) async -> Bool {
        guard let data = try? Data(contentsOf: url), let decoded = TextDocument.decode(data, encoding: expected.encoding) else { return false }
        return decoded == expected
    }

    /// Writes an edited document, refusing if the file changed since `expected` was read
    /// (pass `nil` to overwrite whatever is there).
    @concurrent
    func write(_ document: TextDocument, to url: URL, expecting expected: TextDocument?) async throws {
        if let expected {
            let current = try Data(contentsOf: url)
            guard let decoded = TextDocument.decode(current, encoding: expected.encoding), decoded == expected else {
                throw FileOperationError.fileChangedOnDisk(url.lastPathComponent)
            }
        }
        let data = try document.encodedData()
        try Self.writeAtomically(data, to: url, permissions: Self.permissions(of: url))
    }

    @concurrent
    func execute(_ plan: SyncPlan) async throws {
        let fileManager = FileManager()
        for step in plan.steps {
            try Task.checkCancellation()
            switch step {
            case .createDirectory(let url):
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            case .copyFile(let source, let destination, let replacing):
                if !replacing { try Self.refuseIfExists(destination) }
                try Self.copyFile(from: source, to: destination)
            case .copySymlink(let source, let destination, let replacing):
                if !replacing { try Self.refuseIfExists(destination) }
                let target = try fileManager.destinationOfSymbolicLink(atPath: source.path(percentEncoded: false))
                try Self.replaceSymlink(at: destination, destination: target)
            }
        }
    }

    /// Moves items to the Trash and returns where each went. When one fails, the items
    /// already in the Trash come with the error, so they can still be put back.
    @concurrent
    func moveToTrash(_ urls: [URL]) async -> (trashed: [TrashedItem], error: Error?) {
        var trashed: [TrashedItem] = []
        for url in urls {
            do {
                trashed.append(try Self.trashItem(at: url))
            } catch {
                return (trashed, error)
            }
        }
        return (trashed, nil)
    }

    /// Moves items to the Trash, keeping a backup first when it is cheap (clones, or within the
    /// undo limit): undo puts the items back from the Trash, and the backup covers a Trash that
    /// was emptied meanwhile.
    @concurrent
    func trashWithBackup(_ urls: [URL]) async throws -> FileOperationResult {
        let backups = try await capture(urls.flatMap(Self.treeURLs(at:)), maxItems: Self.trashBackupItemLimit)
        let (trashed, error) = await moveToTrash(urls)
        if let error {
            throw PartialWriteError(snapshots: backups ?? [], trashed: trashed, underlying: error)
        }
        return FileOperationResult(snapshots: backups, trashed: trashed)
    }

    static func trashItem(at url: URL) throws -> TrashedItem {
        var resulting: NSURL?
        try FileManager().trashItem(at: url, resultingItemURL: &resulting)
        return TrashedItem(
            original: plainPath(url),
            trashed: (resulting as URL?)?.path(percentEncoded: false) ?? ""
        )
    }

    @concurrent
    func writeText(_ text: String, to url: URL) async throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    /// Moves (renames) an item within one tree, creating missing parent folders.
    /// Returns the folders that had to be created, shallowest first.
    @concurrent
    func moveItem(from source: URL, to destination: URL) async throws -> [URL] {
        let fileManager = FileManager()
        if let existing = try? fileManager.attributesOfItem(atPath: destination.path(percentEncoded: false)) {
            // On a case-insensitive volume "foo" → "Foo" finds the item itself at the
            // destination. Rename it through a temporary name; anything else is a collision.
            let current = try? fileManager.attributesOfItem(atPath: source.path(percentEncoded: false))
            guard let current, Self.isSameItem(current, existing) else {
                throw FileOperationError.destinationExists(destination.lastPathComponent)
            }
            let temporary = source.deletingLastPathComponent().appending(path: ".\(source.lastPathComponent).pathdiff-\(UUID().uuidString)")
            try fileManager.moveItem(at: source, to: temporary)
            do {
                try fileManager.moveItem(at: temporary, to: destination)
            } catch {
                try? fileManager.moveItem(at: temporary, to: source)
                throw error
            }
            return []
        }
        var created: [URL] = []
        var parent = destination.deletingLastPathComponent()
        while !fileManager.fileExists(atPath: parent.path(percentEncoded: false)) {
            created.insert(parent, at: 0)
            parent = parent.deletingLastPathComponent()
        }
        if !created.isEmpty {
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try fileManager.moveItem(at: source, to: destination)
        return created
    }

    /// Removes folders (deepest first) that are empty apart from Finder metadata.
    @concurrent
    func removeEmptyDirectories(_ urls: [URL]) async {
        let fileManager = FileManager()
        for url in urls.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            let contents = (try? fileManager.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? ["?"]
            if contents.allSatisfy({ $0 == ".DS_Store" }) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    // MARK: Primitives

    /// The path without a trailing slash, so folder URLs compare equal however they were made.
    static func plainPath(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    static func permissions(of url: URL) -> Int? {
        let attributes = try? FileManager().attributesOfItem(atPath: url.path(percentEncoded: false))
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue
    }

    static func isSymlink(_ url: URL) -> Bool {
        let attributes = try? FileManager().attributesOfItem(atPath: url.path(percentEncoded: false))
        return attributes?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    /// Replaces a file's contents in one step, keeping what makes it the same file: its
    /// creation date, Finder tags and other extended attributes, ACL and permissions.
    ///
    /// The new contents are written to a temporary file on the same volume (the system's
    /// replacement folder, or next to the file where that isn't available), given the
    /// original's extended attributes and ACL, and swapped in with `replaceItemAt`, which keeps
    /// the original's creation date and permissions. Where the volume can't do that, the file
    /// is written with an atomic rename and its attributes are put back.
    static func writeAtomically(_ data: Data, to url: URL, permissions: Int?) throws {
        let fileManager = FileManager()
        try refuseToReplaceFolder(at: url)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isSymlink(url) {
            try fileManager.removeItem(at: url)
        }
        defer {
            if let permissions {
                try? fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path(percentEncoded: false))
            }
        }
        let original = try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false))
        guard original != nil else {
            try data.write(to: url, options: .atomic)
            return
        }

        let replacementFolder = try? fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { if let replacementFolder { try? fileManager.removeItem(at: replacementFolder) } }
        let temporary = replacementFolder?.appending(path: url.lastPathComponent)
            ?? url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).pathdiff-\(UUID().uuidString)")
        do {
            try data.write(to: temporary)
            copyMetadata(from: url, to: temporary)
            _ = try fileManager.replaceItemAt(url, withItemAt: temporary, backupItemName: nil, options: [])
        } catch {
            try? fileManager.removeItem(at: temporary)
            // Some network and FAT volumes can't swap files: rewrite it and restore what we can.
            let saved = metadataCopy(of: url)
            try data.write(to: url, options: .atomic)
            if let saved {
                copyMetadata(from: saved, to: url)
                if let created = original?[.creationDate] {
                    try? fileManager.setAttributes([.creationDate: created], ofItemAtPath: url.path(percentEncoded: false))
                }
                try? fileManager.removeItem(at: saved.deletingLastPathComponent())
            }
        }
    }

    /// Copies extended attributes (Finder tags, comments, quarantine…) and the ACL, not data.
    private static func copyMetadata(from source: URL, to destination: URL) {
        source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                _ = copyfile(from, to, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
            }
        }
    }

    /// An empty file holding a copy of `url`'s extended attributes and ACL, in a temporary
    /// folder of its own.
    private static func metadataCopy(of url: URL) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PathDiff-metadata-\(UUID().uuidString)")
        guard (try? FileManager().createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        let copy = folder.appending(path: "metadata")
        guard FileManager().createFile(atPath: copy.path(percentEncoded: false), contents: nil) else { return nil }
        copyMetadata(from: url, to: copy)
        return copy
    }

    /// Copies via a sibling temporary file so the destination is replaced in one step and
    /// never left half-written. The copy keeps the source's permissions and attributes, and is
    /// a clone when both are on the same APFS volume.
    ///
    /// `progress` gets the bytes of this file copied so far; returning `false` stops the copy
    /// (it then throws `CancellationError`, and the temporary file is removed).
    static func copyFile(from source: URL, to destination: URL, cloning: Bool = true, progress: ((Int64) -> Bool)? = nil) throws {
        let fileManager = FileManager()
        let directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try refuseToReplaceFolder(at: destination)
        let temporary = directory.appending(path: ".\(destination.lastPathComponent).pathdiff-\(UUID().uuidString)")
        do {
            try copyData(from: source, to: temporary, cloning: cloning, progress: progress)
            let destinationExists = (try? fileManager.attributesOfItem(atPath: destination.path(percentEncoded: false))) != nil
            if destinationExists && !isSymlink(destination) {
                do {
                    _ = try fileManager.replaceItemAt(destination, withItemAt: temporary, backupItemName: nil, options: [.usingNewMetadataOnly])
                } catch {
                    try fileManager.removeItem(at: destination)
                    try fileManager.moveItem(at: temporary, to: destination)
                }
            } else {
                if destinationExists { try fileManager.removeItem(at: destination) }
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    private final class CopyProgress {
        let report: (Int64) -> Bool
        var stopped = false
        init(_ report: @escaping (Int64) -> Bool) { self.report = report }
    }

    /// `copyfile(3)`: a clone when possible, otherwise a copy of data and metadata that
    /// reports progress and can be stopped inside a file.
    private static func copyData(from source: URL, to destination: URL, cloning: Bool, progress: ((Int64) -> Bool)?) throws {
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        // COPYFILE_CLONE clones when it can, and otherwise does ALL | EXCL | NOFOLLOW_SRC.
        let flags = cloning ? copyfile_flags_t(COPYFILE_CLONE) : copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
        let run = { (context: CopyProgress?) -> Int32 in
            if let context {
                let callback: copyfile_callback_t = { what, stage, state, _, _, info in
                    guard what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state, let info else { return COPYFILE_CONTINUE }
                    let context = Unmanaged<CopyProgress>.fromOpaque(info).takeUnretainedValue()
                    var copied: off_t = 0
                    copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                    guard context.report(Int64(copied)) else {
                        context.stopped = true
                        return COPYFILE_QUIT
                    }
                    return COPYFILE_CONTINUE
                }
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())
            }
            return source.withUnsafeFileSystemRepresentation { from in
                destination.withUnsafeFileSystemRepresentation { to in copyfile(from, to, state, flags) }
            }
        }
        let result: Int32
        var stopped = false
        if let progress {
            result = withoutActuallyEscaping(progress) { report in
                let context = CopyProgress(report)
                let result = withExtendedLifetime(context) { run(context) }
                stopped = context.stopped
                return result
            }
        } else {
            result = run(nil)
        }
        guard result == 0 else {
            let code = errno
            try? FileManager().removeItem(at: destination)
            if stopped || code == ECANCELED { throw CancellationError() }
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: source.path(percentEncoded: false),
                NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO),
            ])
        }
    }

    /// Whether two files have the same contents, read from the disk rather than from memory
    /// caches, so a copy that didn't reach the disk intact is noticed.
    static func contentsMatch(_ lhs: URL, _ rhs: URL) throws -> Bool {
        func open(_ url: URL) throws -> Int32 {
            let descriptor = url.withUnsafeFileSystemRepresentation { Darwin.open($0!, O_RDONLY) }
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            _ = fcntl(descriptor, F_NOCACHE, 1)
            return descriptor
        }
        let left = try open(lhs)
        defer { close(left) }
        let right = try open(rhs)
        defer { close(right) }
        let chunk = 1 << 20
        let leftBuffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        let rightBuffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer {
            leftBuffer.deallocate()
            rightBuffer.deallocate()
        }
        while true {
            try Task.checkCancellation()
            let leftCount = read(left, leftBuffer, chunk)
            let rightCount = read(right, rightBuffer, chunk)
            guard leftCount >= 0, rightCount >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard leftCount == rightCount else { return false }
            if leftCount == 0 { return true }
            if memcmp(leftBuffer, rightBuffer, leftCount) != 0 { return false }
        }
    }

    /// Whether items on the volume of `url` can be moved to the Trash. Local volumes have one;
    /// network shares usually don't (the Finder deletes there immediately).
    static func volumeHasTrash(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey])
        if values?.volumeIsLocal != false { return true }
        return (try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: false)) != nil
    }

    /// Free space on the volume of `url` for files the user asked for.
    static func availableCapacity(_ url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Whether copies between the two folders are clones (same APFS volume): they take no space.
    static func copiesAreClones(between lhs: URL, and rhs: URL) -> Bool {
        let fileManager = FileManager()
        guard (try? lhs.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true,
              let left = (try? fileManager.attributesOfItem(atPath: lhs.path(percentEncoded: false)))?[.systemNumber] as? NSNumber,
              let right = (try? fileManager.attributesOfItem(atPath: rhs.path(percentEncoded: false)))?[.systemNumber] as? NSNumber
        else { return false }
        return left == right
    }

    static func replaceSymlink(at url: URL, destination: String) throws {
        let fileManager = FileManager()
        try refuseToReplaceFolder(at: url)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false))) != nil {
            try fileManager.removeItem(at: url)
        }
        try fileManager.createSymbolicLink(atPath: url.path(percentEncoded: false), withDestinationPath: destination)
    }

    /// Whether two attribute sets describe the same file system object (volume and inode).
    static func isSameItem(_ lhs: [FileAttributeKey: Any], _ rhs: [FileAttributeKey: Any]) -> Bool {
        guard let lhsVolume = lhs[.systemNumber] as? NSNumber, let rhsVolume = rhs[.systemNumber] as? NSNumber,
              let lhsFile = lhs[.systemFileNumber] as? NSNumber, let rhsFile = rhs[.systemFileNumber] as? NSNumber
        else { return false }
        return lhsVolume == rhsVolume && lhsFile == rhsFile
    }

    static func refuseIfExists(_ url: URL) throws {
        if (try? FileManager().attributesOfItem(atPath: url.path(percentEncoded: false))) != nil {
            throw FileOperationError.destinationExists(url.lastPathComponent)
        }
    }

    /// A file or link write never replaces a folder: the folder (and everything in it) would
    /// be deleted, not moved to the Trash. This happens when a folder appeared at the path
    /// after the operation was planned.
    static func refuseToReplaceFolder(at url: URL) throws {
        let attributes = try? FileManager().attributesOfItem(atPath: url.path(percentEncoded: false))
        if attributes?[.type] as? FileAttributeType == .typeDirectory {
            throw FileOperationError.destinationExists(url.lastPathComponent)
        }
    }

    /// Removes an item that an undone operation created. Folders that gained other content in
    /// the meantime go to the Trash instead of being deleted, and so do files that changed
    /// since the operation (`expected` is their state right after it, when known).
    static func removeItemCreatedByUs(at url: URL, expected: HistoryAfterState? = nil) throws {
        let fileManager = FileManager()
        let path = url.path(percentEncoded: false)
        guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { return }
        if let expected, HistoryAfterState.current(at: path) != expected {
            try fileManager.trashItem(at: url, resultingItemURL: nil)
            return
        }
        if attributes[.type] as? FileAttributeType == .typeDirectory {
            let contents = (try? fileManager.contentsOfDirectory(atPath: path)) ?? []
            if contents.allSatisfy({ $0 == ".DS_Store" }) {
                try fileManager.removeItem(at: url)
            } else {
                try fileManager.trashItem(at: url, resultingItemURL: nil)
            }
        } else {
            try fileManager.removeItem(at: url)
        }
    }
}

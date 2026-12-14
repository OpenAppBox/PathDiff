//
//  BatchSync.swift
//  PathDiff
//

import Foundation

/// Whether a sync copies one way, or fills each side with what the other has.
nonisolated enum BatchSyncMode: String, Sendable, Hashable, CaseIterable, Identifiable {
    case oneWay
    /// Copies what each side is missing to it, and replaces older copies of modified files
    /// with the newer one. Nothing is deleted and moved items stay where they are.
    case merge

    var id: Self { self }
    var title: String { self == .oneWay ? String(localized: "One Way") : String(localized: "Merge Both Ways") }
}

/// What a batch sync should do.
nonisolated struct BatchSyncOptions: Sendable, Hashable {
    var mode = BatchSyncMode.oneWay
    /// One-way syncs only.
    var direction: SyncDirection = .leftToRight
    /// Overwrite files that differ.
    var copyModified = true
    /// Copy items that only exist on the source side.
    var copyMissing = true
    /// Rename detected moves on the destination instead of copying and deleting.
    var applyMoves = true
    /// Move items that only exist on the destination to the Trash (a full mirror).
    var deleteExtras = false
    /// One-way syncs: files whose destination copy is newer start unticked.
    var keepNewerFiles = true
    /// Re-read every copied file and compare it with the original.
    var verifyCopies = false
    /// Merges: for files changed on both sides at about the same time, the side whose copy
    /// should win. Files without a choice are left alone.
    var conflictResolutions: [String: Side] = [:]
}

/// One planned change, shown in the dry run and individually excludable.
nonisolated struct SyncOperation: Identifiable, Sendable, Hashable {
    enum Kind: String, Sendable, Hashable, CaseIterable {
        case rename
        case copy
        case trash
    }

    let id: Int
    let kind: Kind
    /// The side this operation writes to.
    let destination: Side
    /// Path on the destination side after the operation.
    let path: String
    /// For renames: the destination item's current path.
    let previousPath: String?
    let isFolder: Bool
    let fileCount: Int
    let bytes: Int64
    /// Whether this replaces an existing destination file (as opposed to adding one).
    let overwrites: Bool
    /// Concrete file-system steps for copies.
    let steps: [SyncPlan.Step]
    /// The destination item a rename moves or trash removes.
    let targetURL: URL?
    /// Where a rename moves the item to.
    let renameDestination: URL?
    /// Size of the destination file an overwrite replaces.
    var replacedBytes: Int64 = 0
    /// An overwrite whose destination copy is newer than the one replacing it.
    var destinationIsNewer = false
    /// A trash on a volume without a Trash: the item is deleted instead.
    var deletesPermanently = false
    /// A copy that settles a merge conflict.
    var resolvesConflict = false

    /// Identifies the same change across re-plans, which number operations afresh.
    var key: String { "\(kind.rawValue)|\(destination.rawValue)|\(path)" }

    /// Whether the dry run ticks it before the user changes anything.
    func isIncludedByDefault(_ options: BatchSyncOptions) -> Bool {
        !(destinationIsNewer && options.keepNewerFiles)
    }

    static func == (lhs: SyncOperation, rhs: SyncOperation) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A file changed on both sides at about the same time, in a merge.
nonisolated struct SyncConflict: Sendable, Hashable, Identifiable {
    let path: String
    let leftModified: Date?
    let rightModified: Date?
    let leftSize: Int64
    let rightSize: Int64
    /// The side whose copy wins, when the user chose one.
    let resolution: Side?

    var id: String { path }
}

/// The dry-run result: everything a sync would do.
nonisolated struct BatchSyncPlan: Sendable {
    var operations: [SyncOperation] = []
    /// Items that can't be synced automatically, with the reason.
    var skipped: [(path: String, reason: String)] = []
    /// Merges: files changed on both sides, for the user to settle.
    var conflicts: [SyncConflict] = []

    func operations(of kind: SyncOperation.Kind, excluding excluded: Set<Int> = []) -> [SyncOperation] {
        operations.filter { $0.kind == kind && !excluded.contains($0.id) }
    }

    func totals(excluding excluded: Set<Int>) -> (renames: Int, copiedFiles: Int, copiedBytes: Int64, trashed: Int, trashedFiles: Int) {
        var totals = (renames: 0, copiedFiles: 0, copiedBytes: Int64(0), trashed: 0, trashedFiles: 0)
        for operation in operations where !excluded.contains(operation.id) {
            switch operation.kind {
            case .rename: totals.renames += 1
            case .copy:
                totals.copiedFiles += operation.fileCount
                totals.copiedBytes += operation.bytes
            case .trash:
                totals.trashed += 1
                totals.trashedFiles += operation.fileCount
            }
        }
        return totals
    }

    /// Bytes the included operations add to each side: copies minus what they replace.
    /// Renames and trash add nothing.
    func addedBytes(excluding excluded: Set<Int>) -> [Side: Int64] {
        var added: [Side: Int64] = [:]
        for operation in operations where operation.kind == .copy && !excluded.contains(operation.id) {
            added[operation.destination, default: 0] += max(0, operation.bytes - operation.replacedBytes)
        }
        return added
    }

    /// Which operations start unticked: newer destination files, when protected.
    func defaultExclusions(_ options: BatchSyncOptions) -> Set<Int> {
        Set(operations.filter { !$0.isIncludedByDefault(options) }.map(\.id))
    }

    /// The user's own ticks and unticks: the operations whose state differs from the default.
    func overrides(excluded: Set<Int>, options: BatchSyncOptions) -> [String: Bool] {
        var overrides: [String: Bool] = [:]
        for operation in operations {
            let included = !excluded.contains(operation.id)
            if included != operation.isIncludedByDefault(options) { overrides[operation.key] = included }
        }
        return overrides
    }

    /// The exclusions for this plan that keep the user's choices from an earlier plan.
    func exclusions(keeping overrides: [String: Bool], options: BatchSyncOptions) -> Set<Int> {
        Set(operations.filter { !(overrides[$0.key] ?? $0.isIncludedByDefault(options)) }.map(\.id))
    }
}

nonisolated enum BatchSyncPlanner {
    /// Plans a sync of `scope` (or of everything when `scope` is nil).
    /// Items at or inside `unreadable` paths (folders or files that couldn't be read while
    /// scanning) are skipped: an unreadable folder looks empty, so its counterpart's contents
    /// would otherwise be planned as extras to trash, or as new files to add.
    /// On `sidesWithoutTrash`, trash operations delete permanently.
    ///
    /// Runs in time linear in the tree's size: every lookup is a hash or an ancestor walk.
    static func plan(
        scope: [DiffNode]?,
        tree: [DiffNode],
        moves: MoveMap,
        options: BatchSyncOptions,
        leftRoot: URL,
        rightRoot: URL,
        unreadable: Set<String> = [],
        sidesWithoutTrash: Set<Side> = []
    ) -> BatchSyncPlan {
        var plan = options.mode == .merge
            ? planMerge(scope: scope, tree: tree, moves: moves, options: options, leftRoot: leftRoot, rightRoot: rightRoot)
            : planOneWay(scope: scope, tree: tree, moves: moves, options: options, leftRoot: leftRoot, rightRoot: rightRoot)
        plan = excludingUnreadable(plan, unreadable)
        if !sidesWithoutTrash.isEmpty {
            for index in plan.operations.indices where plan.operations[index].kind == .trash && sidesWithoutTrash.contains(plan.operations[index].destination) {
                plan.operations[index].deletesPermanently = true
            }
        }
        return plan
    }

    /// Whether `path` is one of `paths` or inside one of them.
    private static func isAtOrInside(_ path: String, _ paths: Set<String>) -> Bool {
        guard !paths.isEmpty else { return false }
        if paths.contains(path) { return true }
        var current = path
        while let slash = current.lastIndex(of: "/") {
            current = String(current[..<slash])
            if paths.contains(current) { return true }
        }
        return false
    }

    /// Every strict ancestor of every path.
    private static func ancestors(of paths: some Sequence<String>) -> Set<String> {
        var result = Set<String>()
        for path in paths {
            var current = path
            while let slash = current.lastIndex(of: "/") {
                current = String(current[..<slash])
                guard result.insert(current).inserted else { break }
            }
        }
        return result
    }

    private static func excludingUnreadable(_ plan: BatchSyncPlan, _ unreadable: Set<String>) -> BatchSyncPlan {
        guard !unreadable.isEmpty else { return plan }
        let containsUnreadable = ancestors(of: unreadable)
        func touchesUnreadable(_ path: String) -> Bool {
            isAtOrInside(path, unreadable) || containsUnreadable.contains(path)
        }
        var filtered = plan
        filtered.operations = []
        for operation in plan.operations {
            if touchesUnreadable(operation.path) || operation.previousPath.map(touchesUnreadable) == true {
                filtered.skipped.append((operation.path, String(localized: "The file couldn’t be read on one or both sides.")))
            } else {
                filtered.operations.append(operation)
            }
        }
        return filtered
    }

    /// Every node, by path.
    private static func index(_ tree: [DiffNode]) -> [String: DiffNode] {
        var index: [String: DiffNode] = [:]
        DiffTree.forEachDepthFirst(tree) { index[$0.relativePath] = $0 }
        return index
    }

    private static func planOneWay(
        scope: [DiffNode]?,
        tree: [DiffNode],
        moves: MoveMap,
        options: BatchSyncOptions,
        leftRoot: URL,
        rightRoot: URL
    ) -> BatchSyncPlan {
        let direction = options.direction
        let destinationRoot = direction.destination == .left ? leftRoot : rightRoot
        let inScope = scopeTest(scope)

        var plan = BatchSyncPlan()
        func add(_ operation: SyncOperation.Kind, path: String, previousPath: String? = nil, isFolder: Bool, fileCount: Int, bytes: Int64,
                 overwrites: Bool = false, steps: [SyncPlan.Step] = [], target: URL? = nil, renameDestination: URL? = nil,
                 replacedBytes: Int64 = 0, destinationIsNewer: Bool = false) {
            var new = SyncOperation(
                id: plan.operations.count, kind: operation, destination: direction.destination, path: path, previousPath: previousPath, isFolder: isFolder,
                fileCount: fileCount, bytes: bytes, overwrites: overwrites, steps: steps, targetURL: target, renameDestination: renameDestination
            )
            new.replacedBytes = replacedBytes
            new.destinationIsNewer = destinationIsNewer
            plan.operations.append(new)
        }

        // 1. Moves become renames on the destination. Paths covered by them are excluded
        //    from copying and trashing below.
        var handledSourcePaths = Set<String>()
        var handledDestinationPaths = Set<String>()
        if options.applyMoves, !moves.isEmpty {
            let nodes = index(tree)
            let matches = moves.allMatches.sorted { $0.leftPath < $1.leftPath }
            // Exact folder moves in scope, by left path: their files move along with them.
            var exactFolderMoves = Set<String>()
            for folder in matches where folder.isDirectory && folder.isExact {
                let source = direction == .leftToRight ? folder.leftPath : folder.rightPath
                let current = direction == .leftToRight ? folder.rightPath : folder.leftPath
                if inScope(source) || inScope(current) { exactFolderMoves.insert(folder.leftPath) }
            }
            for match in matches {
                let sourcePath = direction == .leftToRight ? match.leftPath : match.rightPath
                let currentPath = direction == .leftToRight ? match.rightPath : match.leftPath
                guard inScope(sourcePath) || inScope(currentPath) else { continue }
                if match.isDirectory && !match.isExact { continue }   // its files move one by one
                if !match.isDirectory, ancestors(of: [match.leftPath]).contains(where: exactFolderMoves.contains) { continue }   // moves along with its folder

                let size = nodes[currentPath]?.metadata(on: direction.destination)?.size ?? 0
                if !match.isExact {
                    // Moved *and* changed (paired by name and similarity, a guess): renaming the
                    // old file and then overwriting it would destroy it. Copy the new file to its
                    // new place instead, and move the old one to the Trash, where it can be
                    // recovered if the pairing was wrong.
                    guard options.copyModified, let sourceNode = nodes[sourcePath] else { continue }
                    // Also creates (and records, for undo) the folders it goes into.
                    let steps = SyncPlanner.plan(for: sourceNode, direction: direction, leftRoot: leftRoot, rightRoot: rightRoot)
                    guard !steps.isEmpty else { continue }
                    add(.copy, path: sourcePath, isFolder: false, fileCount: steps.fileCount, bytes: steps.totalBytes, steps: steps.steps)
                    add(.trash, path: currentPath, isFolder: false, fileCount: 1, bytes: size, target: destinationRoot.appending(path: currentPath))
                } else {
                    add(.rename, path: sourcePath, previousPath: currentPath, isFolder: match.isDirectory,
                        fileCount: match.isDirectory ? match.totalFiles : 1, bytes: size,
                        target: destinationRoot.appending(path: currentPath), renameDestination: destinationRoot.appending(path: sourcePath))
                }
                handledSourcePaths.insert(sourcePath)
                handledDestinationPaths.insert(currentPath)
            }
        }
        let sourceHandledAncestors = ancestors(of: handledSourcePaths)
        let destinationHandledAncestors = ancestors(of: handledDestinationPaths)
        func isHandled(_ path: String, on side: Side) -> Bool {
            isAtOrInside(path, side == direction.source ? handledSourcePaths : handledDestinationPaths)
        }
        /// Something at or inside the node was handled as a move.
        func containsHandled(_ node: DiffNode, side: Side) -> Bool {
            isHandled(node.relativePath, on: side)
                || (side == direction.source ? sourceHandledAncestors : destinationHandledAncestors).contains(node.relativePath)
        }

        // 2. Copies and trash, walking the tree.
        func visit(_ node: DiffNode, scoped: Bool) {
            let isScoped = scoped || inScope(node.relativePath)
            let nodeIsSourceOnly = node.status == (direction.source == .left ? .leftOnly : .rightOnly)
            let nodeIsDestinationOnly = node.status == (direction.destination == .left ? .leftOnly : .rightOnly)

            switch node.status {
            case .identical, .ignored:
                return
            case .modified where node.hasKindMismatch:
                if isScoped { plan.skipped.append((node.relativePath, String(localized: "A file and a folder share this name"))) }
                return
            case .modified where node.isDirectory:
                for child in node.children ?? [] { visit(child, scoped: isScoped) }
                return
            case .modified:
                guard isScoped, options.copyModified,
                      let sourceURL = node.url(on: direction.source),
                      let metadata = node.metadata(on: direction.source)
                else { return }
                let destination = node.url(on: direction.destination) ?? destinationRoot.appending(path: node.relativePath)
                let destinationMetadata = node.metadata(on: direction.destination)
                var destinationIsNewer = false
                if let sourceDate = metadata.modificationDate, let destinationDate = destinationMetadata?.modificationDate {
                    destinationIsNewer = destinationDate.timeIntervalSince(sourceDate) > ComparisonMethod.modificationDateTolerance
                }
                add(.copy, path: node.relativePath, isFolder: false, fileCount: 1, bytes: metadata.size, overwrites: true,
                    steps: [metadata.kind == .symlink ? .copySymlink(from: sourceURL, to: destination) : .copyFile(from: sourceURL, to: destination)],
                    replacedBytes: destinationMetadata?.size ?? 0, destinationIsNewer: destinationIsNewer)
            case .leftOnly, .rightOnly:
                if nodeIsSourceOnly {
                    if isHandled(node.relativePath, on: direction.source) { return }
                    // Something inside moved: handle the children one by one.
                    if node.isDirectory, sourceHandledAncestors.contains(node.relativePath) {
                        for child in node.children ?? [] { visit(child, scoped: isScoped) }
                        return
                    }
                    guard isScoped, options.copyMissing else {
                        if node.isDirectory, !isScoped { for child in node.children ?? [] { visit(child, scoped: false) } }
                        return
                    }
                    let steps = SyncPlanner.plan(for: node, direction: direction, leftRoot: leftRoot, rightRoot: rightRoot)
                    guard !steps.isEmpty else { return }
                    add(.copy, path: node.relativePath, isFolder: node.isDirectory, fileCount: steps.fileCount,
                        bytes: steps.totalBytes, steps: steps.steps)
                } else if nodeIsDestinationOnly {
                    if isHandled(node.relativePath, on: direction.destination) { return }
                    if node.isDirectory, (node.children ?? []).contains(where: { containsHandled($0, side: direction.destination) }) {
                        // When mirroring, the folder is trashed after its moved items have been
                        // renamed out of it, so no empty folder is left behind.
                        if isScoped, options.deleteExtras, let url = node.url(on: direction.destination) {
                            var remaining = 0
                            var bytes: Int64 = 0
                            DiffTree.forEachDepthFirst(node.children ?? []) { child in
                                guard !child.isDirectory, child.status != .ignored, !isHandled(child.relativePath, on: direction.destination) else { return }
                                remaining += 1
                                bytes += child.metadata(on: direction.destination)?.size ?? 0
                            }
                            add(.trash, path: node.relativePath, isFolder: true, fileCount: remaining, bytes: bytes, target: url)
                            return
                        }
                        for child in node.children ?? [] { visit(child, scoped: isScoped) }
                        return
                    }
                    guard isScoped, options.deleteExtras, let url = node.url(on: direction.destination) else {
                        if node.isDirectory, !isScoped { for child in node.children ?? [] { visit(child, scoped: false) } }
                        return
                    }
                    let fileCount = DiffTree.fileCount(in: node)
                    var bytes: Int64 = 0
                    DiffTree.forEachDepthFirst([node]) { bytes += $0.metadata(on: direction.destination)?.size ?? 0 }
                    add(.trash, path: node.relativePath, isFolder: node.isDirectory, fileCount: fileCount, bytes: bytes, target: url)
                }
            }
        }
        for node in tree { visit(node, scoped: false) }
        return plan
    }

    /// Whether a path is inside the scope (everything when `scope` is nil). Nodes inside
    /// another scoped folder are covered by it.
    private static func scopeTest(_ scope: [DiffNode]?) -> (String) -> Bool {
        guard let scope else { return { _ in true } }
        let paths = Set(scope.map(\.relativePath))
        return { path in isAtOrInside(path, paths) }
    }

    /// Plans a two-way merge: items missing on either side are copied there, and for files
    /// that differ the copy with the newer modification date replaces the older one.
    /// Files changed on both sides at about the same time become conflicts, written only
    /// when the user picks a side. Nothing is trashed. Moved items are left where they are,
    /// since copying them would duplicate them under a second path.
    private static func planMerge(
        scope: [DiffNode]?,
        tree: [DiffNode],
        moves: MoveMap,
        options: BatchSyncOptions,
        leftRoot: URL,
        rightRoot: URL
    ) -> BatchSyncPlan {
        let inScope = scopeTest(scope)
        let leftMoveAncestors = moves.ancestorsOfMoves(on: .left)
        let rightMoveAncestors = moves.ancestorsOfMoves(on: .right)
        var plan = BatchSyncPlan()

        func addCopy(_ node: DiffNode, direction: SyncDirection, overwrites: Bool, resolvesConflict: Bool = false) {
            let steps: SyncPlan
            if overwrites {
                guard let sourceURL = node.url(on: direction.source), let metadata = node.metadata(on: direction.source),
                      let destination = node.url(on: direction.destination)
                else { return }
                var single = SyncPlan(refreshPaths: [node.relativePath])
                single.steps = [metadata.kind == .symlink ? .copySymlink(from: sourceURL, to: destination) : .copyFile(from: sourceURL, to: destination)]
                single.fileCount = 1
                single.totalBytes = metadata.size
                steps = single
            } else {
                steps = SyncPlanner.plan(for: node, direction: direction, leftRoot: leftRoot, rightRoot: rightRoot)
            }
            guard !steps.isEmpty else { return }
            var operation = SyncOperation(
                id: plan.operations.count, kind: .copy, destination: direction.destination, path: node.relativePath,
                previousPath: nil, isFolder: node.isDirectory, fileCount: steps.fileCount, bytes: steps.totalBytes,
                overwrites: overwrites, steps: steps.steps, targetURL: nil, renameDestination: nil
            )
            operation.replacedBytes = overwrites ? (node.metadata(on: direction.destination)?.size ?? 0) : 0
            operation.resolvesConflict = resolvesConflict
            plan.operations.append(operation)
        }

        func visit(_ node: DiffNode, scoped: Bool) {
            let isScoped = scoped || inScope(node.relativePath)
            switch node.status {
            case .identical, .ignored:
                return
            case .modified where node.hasKindMismatch:
                if isScoped { plan.skipped.append((node.relativePath, String(localized: "A file and a folder share this name"))) }
            case .modified where node.isDirectory:
                for child in node.children ?? [] { visit(child, scoped: isScoped) }
            case .modified:
                guard isScoped, options.copyModified else { return }
                let leftDate = node.leftMetadata?.modificationDate
                let rightDate = node.rightMetadata?.modificationDate
                guard let leftDate, let rightDate,
                      abs(leftDate.timeIntervalSince(rightDate)) > ComparisonMethod.modificationDateTolerance
                else {
                    // Changed on both sides at about the same time: a conflict for the user.
                    let resolution = options.conflictResolutions[node.relativePath]
                    plan.conflicts.append(SyncConflict(
                        path: node.relativePath, leftModified: leftDate, rightModified: rightDate,
                        leftSize: node.leftMetadata?.size ?? 0, rightSize: node.rightMetadata?.size ?? 0, resolution: resolution
                    ))
                    if let resolution {
                        addCopy(node, direction: resolution == .left ? .leftToRight : .rightToLeft, overwrites: true, resolvesConflict: true)
                    }
                    return
                }
                addCopy(node, direction: leftDate > rightDate ? .leftToRight : .rightToLeft, overwrites: true)
            case .leftOnly, .rightOnly:
                let side: Side = node.status == .leftOnly ? .left : .right
                let isMoved = side == .left ? moves.byLeftPath[node.relativePath] != nil : moves.byRightPath[node.relativePath] != nil
                let containsMoves = (side == .left ? leftMoveAncestors : rightMoveAncestors).contains(node.relativePath)
                // A moved item (or a moved folder with everything in it) stays where it is.
                if isMoved { return }
                if containsMoves {
                    // Copy what didn't move, item by item.
                    for child in node.children ?? [] { visit(child, scoped: isScoped) }
                    return
                }
                guard options.copyMissing else { return }
                guard isScoped else {
                    if node.isDirectory { for child in node.children ?? [] { visit(child, scoped: false) } }
                    return
                }
                addCopy(node, direction: side == .left ? .leftToRight : .rightToLeft, overwrites: false)
            }
        }
        for node in tree { visit(node, scoped: false) }
        return plan
    }

    /// A plain-text dry-run listing, for sharing or review.
    static func describe(_ plan: BatchSyncPlan, excluding excluded: Set<Int>, options: BatchSyncOptions, leftName: String, rightName: String) -> String {
        let header = switch options.mode {
        case .merge: "Merge \(leftName) ⇄ \(rightName) (dry run)"
        case .oneWay: options.direction == .leftToRight ? "Sync \(leftName) → \(rightName) (dry run)" : "Sync \(rightName) → \(leftName) (dry run)"
        }
        var lines = [header, ""]
        for operation in plan.operations where !excluded.contains(operation.id) {
            lines.append(line(for: operation, mode: options.mode, leftName: leftName, rightName: rightName))
        }
        for operation in plan.operations where excluded.contains(operation.id) && operation.destinationIsNewer {
            lines.append("KEEP    \(operation.path) — newer in \(operation.destination == .left ? leftName : rightName)")
        }
        for conflict in plan.conflicts where conflict.resolution == nil {
            lines.append("CONFLICT \(conflict.path) — changed on both sides; not synced")
        }
        for skipped in plan.skipped {
            lines.append("SKIP    \(skipped.path) — \(skipped.reason)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// One operation as a line of the dry run or the log.
    static func line(for operation: SyncOperation, mode: BatchSyncMode, leftName: String, rightName: String) -> String {
        var suffix = operation.isFolder ? "/ (\(operation.fileCount) files)" : ""
        if mode == .merge { suffix += "  → \(operation.destination == .left ? leftName : rightName)" }
        return switch operation.kind {
        case .rename: "RENAME  \(operation.previousPath ?? "")\(operation.isFolder ? "/" : "") → \(operation.path)\(suffix)"
        case .copy: "\(operation.overwrites ? "UPDATE" : "ADD   ")  \(operation.path)\(suffix)"
        case .trash: "\(operation.deletesPermanently ? "DELETE" : "TRASH ")  \(operation.path)\(suffix)"
        }
    }
}

/// A file or operation that didn't work during a sync, and why.
nonisolated struct SyncFailure: Sendable, Hashable {
    let path: String
    let message: String
}

/// What an executed sync did, for undo and the log.
nonisolated struct BatchSyncRecord: Sendable {
    var renames: [(from: URL, to: URL, createdFolders: [URL])] = []
    /// State before the change of every path a copy overwrote or created, plus (when cheap)
    /// of what was trashed; `nil` when the copies' backups would have exceeded the undo limit.
    var snapshots: [FileSnapshot]? = []
    /// Items moved to the Trash, and where they went: undo puts them back.
    var trashed: [TrashedItem] = []
    var completedOperations = 0
    /// Copying or trashing began, so files may have changed even when no operation finished
    /// (a large folder copy that was stopped or failed halfway).
    var startedWriting = false
    /// Files or operations that failed; the sync went on with the rest.
    var failures: [SyncFailure] = []
    /// Operations left out on purpose while running (permanent deletions after a failure).
    var held: [SyncFailure] = []
    /// An error that ended the sync early because it affects everything after it (a full
    /// disk, a disconnected drive).
    var stopReason: String?
    /// The user stopped the sync.
    var wasCancelled = false
    var copiedBytes: Int64 = 0
    var startDate = Date()
    var endDate = Date()

    var changedAnything: Bool { completedOperations > 0 || startedWriting }
    var endedEarly: Bool { wasCancelled || stopReason != nil }
}

nonisolated struct BatchSyncProgress: Sendable, Equatable {
    var completed = 0
    var total = 0
    var currentPath = ""
    var totalBytes: Int64 = 0
    var copiedBytes: Int64 = 0
    var bytesPerSecond: Double = 0
    var isVerifying = false

    /// Bytes when anything is copied, operations otherwise.
    var fraction: Double {
        if totalBytes > 0 { return min(1, Double(copiedBytes) / Double(totalBytes)) }
        return total > 0 ? Double(completed) / Double(total) : 0
    }

    var secondsRemaining: Double? {
        guard bytesPerSecond > 0, totalBytes > copiedBytes else { return nil }
        return Double(totalBytes - copiedBytes) / bytesPerSecond
    }
}

nonisolated extension FileManagerService {
    /// Runs a plan: renames first, then copies, then trash (deepest first).
    ///
    /// A file or operation that fails is logged and the sync goes on with the rest, except
    /// for errors that would make everything after them fail too (a full disk, a drive that
    /// was disconnected). After any failure, permanent deletions are held back. Stops when
    /// cancelled, also inside a large file. The returned record covers what was done.
    @concurrent
    func execute(
        _ plan: BatchSyncPlan,
        excluding excluded: Set<Int>,
        verify: Bool = false,
        snapshotLimit: Int64 = FileManagerService.undoSnapshotLimit,
        progress: @escaping @Sendable (BatchSyncProgress) -> Void
    ) async -> (record: BatchSyncRecord, error: Error?) {
        let operations = plan.operations.filter { !excluded.contains($0.id) }
        let renames = operations.filter { $0.kind == .rename }.sorted { $0.path < $1.path }
        let copies = operations.filter { $0.kind == .copy }
        let trash = operations.filter { $0.kind == .trash }.sorted { $0.path.count > $1.path.count }
        var record = BatchSyncRecord()
        var state = BatchSyncProgress(total: operations.count, totalBytes: copies.reduce(0) { $0 + $1.bytes })
        let fileManager = FileManager()
        let clock = ContinuousClock()
        let started = clock.now
        var lastReport = started

        func report(force: Bool = false) {
            let now = clock.now
            guard force || now - lastReport >= .milliseconds(100) else { return }
            lastReport = now
            let elapsed = Double((now - started).components.attoseconds) / 1e18 + Double((now - started).components.seconds)
            state.bytesPerSecond = elapsed > 0.5 ? Double(state.copiedBytes) / elapsed : 0
            progress(state)
        }
        /// Records a failure, and says whether to go on.
        func failed(_ path: String, _ error: Error) -> Bool {
            if error is CancellationError {
                record.wasCancelled = true
                return false
            }
            record.failures.append(SyncFailure(path: path, message: error.localizedDescription))
            if Self.isFatal(error) {
                record.stopReason = error.localizedDescription
                return false
            }
            return true
        }
        func finish() -> (record: BatchSyncRecord, error: Error?) {
            record.endDate = Date()
            record.copiedBytes = state.copiedBytes
            state.currentPath = ""
            report(force: true)
            return (record, nil)
        }

        for operation in renames {
            guard !Task.isCancelled else { record.wasCancelled = true; return finish() }
            guard let from = operation.targetURL, let to = operation.renameDestination else { continue }
            state.currentPath = operation.path
            report()
            do {
                let created = try await moveItem(from: from, to: to)
                record.renames.append((from, to, created))
                record.completedOperations += 1
            } catch {
                guard failed(operation.path, error) else { return finish() }
            }
            state.completed += 1
        }

        // Snapshots are taken after renames, so undo can restore contents first and then
        // rename back. What copies overwrite must be backed up for undo; what goes to the
        // Trash comes back from there, so its backup is only kept when cheap. What is deleted
        // permanently can only come back from its backup.
        do {
            let copyTargets: [URL] = copies.flatMap { $0.steps.map(\.destination) }
            var trashTargets: [URL] = []
            for operation in trash {
                guard let url = operation.targetURL else { continue }
                trashTargets.append(contentsOf: Self.treeURLs(at: url, fileManager: fileManager))
            }
            record.snapshots = try await capture(copyTargets, limit: snapshotLimit)
            if record.snapshots != nil, !trashTargets.isEmpty {
                if let trashBackups = try await capture(trashTargets, limit: snapshotLimit, maxItems: Self.trashBackupItemLimit) {
                    record.snapshots?.append(contentsOf: trashBackups)
                } else if trash.contains(where: \.deletesPermanently) {
                    record.snapshots = nil   // the deletions couldn't be undone
                }
            }
        } catch {
            if failed("", error) { record.stopReason = error.localizedDescription }
            return finish()
        }
        record.startedWriting = true

        for operation in copies {
            guard !Task.isCancelled else { record.wasCancelled = true; return finish() }
            state.currentPath = operation.path
            report()
            let copiedBefore = state.copiedBytes
            var operationFailed = false
            var failedFolders: [String] = []
            for step in operation.steps {
                let destination = step.destination.path(percentEncoded: false)
                // Steps inside a folder that couldn't be created would fail too.
                if failedFolders.contains(where: { destination.hasPrefix($0 + "/") }) { continue }
                do {
                    try Task.checkCancellation()
                    switch step {
                    case .createDirectory(let url):
                        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
                    case .copyFile(let source, let target, let replacing):
                        if !replacing { try Self.refuseIfExists(target) }
                        state.currentPath = Self.relativeDisplayPath(of: target, operation: operation)
                        let fileStart = state.copiedBytes
                        try Self.copyFile(from: source, to: target, cloning: allowsCloning) { copied in
                            state.copiedBytes = fileStart + copied
                            report()
                            return !Task.isCancelled
                        }
                        let size = (try? fileManager.attributesOfItem(atPath: target.path(percentEncoded: false))[.size] as? NSNumber)?.int64Value ?? 0
                        state.copiedBytes = fileStart + size
                        if verify {
                            state.isVerifying = true
                            report()
                            defer { state.isVerifying = false }
                            if try !Self.contentsMatch(source, target) {
                                throw FileOperationError.verificationFailed(target.lastPathComponent)
                            }
                        }
                    case .copySymlink(let source, let target, let replacing):
                        if !replacing { try Self.refuseIfExists(target) }
                        let link = try fileManager.destinationOfSymbolicLink(atPath: source.path(percentEncoded: false))
                        try Self.replaceSymlink(at: target, destination: link)
                    }
                } catch {
                    operationFailed = true
                    if case .createDirectory = step { failedFolders.append(destination) }
                    let path = Self.relativeDisplayPath(of: step.destination, operation: operation)
                    guard failed(path, error) else { return finish() }
                }
            }
            // A folder's bytes count as done even for files that failed, so the bar ends full.
            state.copiedBytes = max(state.copiedBytes, copiedBefore + operation.bytes)
            if !operationFailed { record.completedOperations += 1 }
            state.completed += 1
        }

        for operation in trash {
            guard !Task.isCancelled else { record.wasCancelled = true; return finish() }
            guard let url = operation.targetURL else { continue }
            state.currentPath = operation.path
            report()
            if operation.deletesPermanently && !record.failures.isEmpty {
                record.held.append(SyncFailure(path: operation.path, message: String(localized: "Not deleted, because something earlier in the sync failed.")))
                state.completed += 1
                continue
            }
            do {
                if operation.deletesPermanently {
                    try fileManager.removeItem(at: url)
                } else {
                    record.trashed.append(try Self.trashItem(at: url))
                }
                record.completedOperations += 1
            } catch {
                guard failed(operation.path, error) else { return finish() }
            }
            state.completed += 1
        }
        return finish()
    }

    /// A step's path relative to the compared folder, for progress and the log.
    private static func relativeDisplayPath(of url: URL, operation: SyncOperation) -> String {
        guard operation.isFolder else { return operation.path }
        let path = url.path(percentEncoded: false)
        guard let range = path.range(of: "/" + operation.path + "/", options: .backwards) else { return operation.path }
        return operation.path + "/" + path[range.upperBound...]
    }

    /// Errors after which every later write would fail too.
    static func isFatal(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let error = current {
            if error.domain == NSCocoaErrorDomain && (error.code == NSFileWriteOutOfSpaceError || error.code == NSFileWriteVolumeReadOnlyError) { return true }
            if error.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EROFS), Int(ENXIO), Int(ENODEV)].contains(error.code) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Reverses a sync: puts trashed items back, restores contents, then undoes renames in
    /// reverse order.
    @concurrent
    func revert(_ record: BatchSyncRecord) async throws {
        try await restore(record.snapshots ?? [], trashed: record.trashed)
        for rename in record.renames.reversed() {
            _ = try await moveItem(from: rename.to, to: rename.from)
            await removeEmptyDirectories(rename.createdFolders)
        }
    }

    /// A folder and everything inside it (or just the URL for a file).
    static func treeURLs(at url: URL) -> [URL] {
        treeURLs(at: url, fileManager: FileManager())
    }

    private static func treeURLs(at url: URL, fileManager: FileManager) -> [URL] {
        var urls = [url]
        if let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: nil) {
            while let child = enumerator.nextObject() as? URL { urls.append(child) }
        }
        return urls
    }
}

/// The text of a sync log: what was done, held back, skipped and failed, with reasons.
nonisolated enum BatchSyncLog {
    static func text(
        record: BatchSyncRecord,
        plan: BatchSyncPlan,
        excluded: Set<Int>,
        options: BatchSyncOptions,
        leftName: String,
        rightName: String,
        maximumLines: Int = .max
    ) -> String {
        let header = switch options.mode {
        case .merge: "Merge \(leftName) ⇄ \(rightName)"
        case .oneWay: options.direction == .leftToRight ? "Sync \(leftName) → \(rightName)" : "Sync \(rightName) → \(leftName)"
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        var lines = [
            header,
            "Started \(formatter.string(from: record.startDate)), finished \(formatter.string(from: record.endDate))",
            "\(record.completedOperations) done, \(record.failures.count) failed, \(record.held.count + excluded.count + plan.skipped.count + plan.conflicts.filter { $0.resolution == nil }.count) skipped",
        ]
        if let reason = record.stopReason { lines.append("Ended early: \(reason)") }
        if record.wasCancelled { lines.append("Stopped by the user.") }
        if options.verifyCopies { lines.append("Copies were verified against the originals.") }
        lines.append("")
        var body: [String] = []
        for failure in record.failures { body.append("FAILED  \(failure.path) — \(failure.message)") }
        for held in record.held { body.append("HELD    \(held.path) — \(held.message)") }
        let failedPaths = Set(record.failures.map(\.path))
        for operation in plan.operations where !excluded.contains(operation.id) && !failedPaths.contains(operation.path) {
            body.append(BatchSyncPlanner.line(for: operation, mode: options.mode, leftName: leftName, rightName: rightName))
        }
        for operation in plan.operations where excluded.contains(operation.id) {
            body.append("SKIP    \(operation.path) — \(operation.destinationIsNewer ? "newer in \(operation.destination == .left ? leftName : rightName)" : "unticked")")
        }
        for conflict in plan.conflicts where conflict.resolution == nil {
            body.append("SKIP    \(conflict.path) — changed on both sides")
        }
        for skipped in plan.skipped { body.append("SKIP    \(skipped.path) — \(skipped.reason)") }
        if body.count > maximumLines {
            let omitted = body.count - maximumLines
            body = Array(body.prefix(maximumLines)) + ["… and \(omitted) more lines"]
        }
        return (lines + body).joined(separator: "\n") + "\n"
    }
}

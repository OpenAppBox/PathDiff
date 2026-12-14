//
//  DiffViewModel+BatchSync.swift
//  PathDiff
//

import AppKit
import Foundation
import OSLog
import UniformTypeIdentifiers

/// Holds an undo step's result until the asynchronous work that produces it finishes.
private final class BatchRecordBox {
    var record: BatchSyncRecord?
}

/// The Sync sheet (batch sync with a dry run) and patch export.
extension DiffViewModel {
    // MARK: - Session

    /// Opens the Sync sheet for the selection (or everything when nothing is selected).
    func beginBatchSync(ids: Set<String>? = nil) {
        // Two files are copied with the change buttons; the sync planner works on folders.
        guard hasScanned, !isFileComparison, !isPerformingFileOperation, requireWriteAccess() else { return }
        let selection = ids ?? selectedIDs
        var session = BatchSyncSession(scopeIDs: selection.isEmpty ? nil : selection, selectionIDs: selection)
        if let overrides {
            session.options = overrides.applied(to: session.options)
        }
        batchSync = session
        scheduleBatchPlan()
    }

    /// Changes options or scope and re-plans. The user's ticks and unticks are kept.
    func updateBatchSync(_ change: (inout BatchSyncSession) -> Void) {
        guard var session = batchSync, !session.isRunning, session.result == nil else { return }
        let before = session.options
        let scope = session.scopeIDs
        change(&session)
        session.errorMessage = nil
        batchSync = session
        // Verifying changes how the sync runs, not what it does.
        var comparable = session.options
        comparable.verifyCopies = before.verifyCopies
        if comparable != before || session.scopeIDs != scope { scheduleBatchPlan() }
    }

    /// Makes a new dry run off the main thread. Requests in quick succession (file-system
    /// changes while the sheet is open) are merged with `delay`.
    func scheduleBatchPlan(after delay: Duration = .zero) {
        guard var session = batchSync, !session.isRunning, session.result == nil,
              let leftRoot = leftFolderURL, let rightRoot = rightFolderURL
        else { return }
        batchPlanTask?.cancel()
        session.isPlanning = true
        batchSync = session
        let tree = rootNodes
        let moves = effectiveDetectsMoves ? moves : MoveMap()
        let options = session.options
        let scopeIDs = session.scopeIDs
        let unreadable = Set(scanIssues.map(\.path))
        let service = fileService
        batchPlanTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let (plan, volumes) = await Self.makeBatchPlan(
                tree: tree, moves: moves, options: options, scopeIDs: scopeIDs,
                leftRoot: leftRoot, rightRoot: rightRoot, unreadable: unreadable, service: service
            )
            guard !Task.isCancelled, let self, var session = self.batchSync, !session.isRunning, session.result == nil else { return }
            // The user's choices on the plan shown so far carry over to the new one.
            let overrides = session.plan.overrides(excluded: session.excluded, options: session.plannedOptions)
            session.plan = plan
            session.plannedOptions = options
            session.excluded = plan.exclusions(keeping: overrides, options: options)
            session.volumes = volumes
            session.isPlanning = false
            self.batchSync = session
        }
    }

    /// Waits until the dry run on screen is up to date.
    func batchPlanIsReady() async {
        while batchSync?.isPlanning == true {
            await batchPlanTask?.value
            if batchSync?.isPlanning == true { await Task.yield() }
        }
    }

    @concurrent
    private static func makeBatchPlan(
        tree: [DiffNode],
        moves: MoveMap,
        options: BatchSyncOptions,
        scopeIDs: Set<String>?,
        leftRoot: URL,
        rightRoot: URL,
        unreadable: Set<String>,
        service: FileManagerService
    ) async -> (BatchSyncPlan, BatchSyncVolumes) {
        var volumes = BatchSyncVolumes()
        for side in Side.allCases {
            let root = side == .left ? leftRoot : rightRoot
            if !FileManagerService.volumeHasTrash(root) { volumes.sidesWithoutTrash.insert(side) }
            volumes.availableBytes[side] = FileManagerService.availableCapacity(root)
            volumes.backupsAreClones[side] = service.clonesBackups(of: root)
        }
        volumes.copiesAreClones = FileManagerService.copiesAreClones(between: leftRoot, and: rightRoot)
        let scope = scopeIDs.map { ids in ids.sorted().compactMap { DiffTree.node(at: $0, in: tree) } }
        let plan = BatchSyncPlanner.plan(
            scope: scope, tree: tree, moves: moves, options: options,
            leftRoot: leftRoot, rightRoot: rightRoot, unreadable: unreadable, sidesWithoutTrash: volumes.sidesWithoutTrash
        )
        return (plan, volumes)
    }

    func setBatchOperation(_ id: Int, included: Bool) {
        guard batchSync?.isRunning == false else { return }
        if included {
            batchSync?.excluded.remove(id)
        } else {
            batchSync?.excluded.insert(id)
        }
    }

    func setBatchOperations(of kind: SyncOperation.Kind, included: Bool) {
        guard let session = batchSync, !session.isRunning else { return }
        let ids = session.plan.operations.filter { $0.kind == kind }.map(\.id)
        if included {
            batchSync?.excluded.subtract(ids)
        } else {
            batchSync?.excluded.formUnion(ids)
        }
    }

    /// Settles a merge conflict: the chosen side's copy replaces the other, or (`nil`) the
    /// file is left alone.
    func resolveConflict(_ path: String, keeping side: Side?) {
        updateBatchSync { $0.options.conflictResolutions[path] = side }
    }

    /// Hides the sheet and shows a conflict's diff in the window; `returnToBatchSync` brings
    /// the sheet back.
    func reviewConflict(_ path: String) {
        guard batchSync != nil, DiffTree.node(at: path, in: rootNodes) != nil else { return }
        batchSync?.isReviewingConflict = true
        select(nodeID: path)
    }

    func returnToBatchSync() {
        batchSync?.isReviewingConflict = false
    }

    /// Closes the sheet, or stops a running sync (also inside a large file).
    func cancelBatchSync() {
        if batchSync?.isRunning == true {
            batchSyncTask?.cancel()
        } else {
            batchPlanTask?.cancel()
            batchSync = nil
        }
    }

    func copyBatchSyncPlan() {
        guard let session = batchSync else { return }
        let text = BatchSyncPlanner.describe(
            session.plan,
            excluding: session.excluded,
            options: session.plannedOptions,
            leftName: sideName(.left),
            rightName: sideName(.right)
        )
        FinderActions.copyToPasteboard(text)
    }

    /// Content that a sync would overwrite or delete permanently, compared with the undo
    /// limit. Trashed items come back from the Trash, and backups on APFS are clones, so
    /// neither counts.
    func batchSyncIsUndoable(_ session: BatchSyncSession) -> Bool {
        var bytes: Int64 = 0
        var deletedItems = 0
        for operation in session.plan.operations where !session.excluded.contains(operation.id) {
            switch operation.kind {
            case .copy where operation.overwrites:
                if session.volumes.backupsAreClones[operation.destination] == true { continue }
                bytes += operation.replacedBytes
            case .trash where operation.deletesPermanently:
                deletedItems += max(1, operation.fileCount)
                if session.volumes.backupsAreClones[operation.destination] == true { continue }
                bytes += operation.bytes
            default:
                continue
            }
        }
        return bytes <= FileManagerService.undoSnapshotLimit && deletedItems <= FileManagerService.trashBackupItemLimit
    }

    /// The side the included copies wouldn't fit on, with what they need and what is free.
    func batchSyncSpaceShortfall(_ session: BatchSyncSession) -> (side: Side, needed: Int64, available: Int64)? {
        guard !session.volumes.copiesAreClones else { return nil }
        for (side, needed) in session.plan.addedBytes(excluding: session.excluded).sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if let available = session.volumes.availableBytes[side], needed > available {
                return (side, needed, available)
            }
        }
        return nil
    }

    /// Whether the included operations delete anything permanently (a drive without a Trash).
    func batchSyncDeletesPermanently(_ session: BatchSyncSession) -> Bool {
        session.plan.operations.contains { $0.deletesPermanently && !session.excluded.contains($0.id) }
    }

    /// Why Sync can't run right now, if it can't.
    func batchSyncBlocker(_ session: BatchSyncSession) -> String? {
        if let shortfall = batchSyncSpaceShortfall(session) {
            return String(localized: "Not enough space on “\(sideName(shortfall.side))”: the sync needs \(DisplayFormat.byteCount(shortfall.needed)) and \(DisplayFormat.byteCount(shortfall.available)) is available. Free up space or untick some items.")
        }
        if batchSyncDeletesPermanently(session) && !session.confirmsPermanentDeletion {
            return String(localized: "Confirm that items can be deleted permanently, or untick them.")
        }
        return nil
    }

    func exportBatchSyncLog() async {
        guard let log = batchSync?.result?.log else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Log")
        panel.nameFieldStringValue = "\(sideName(.left)) – \(sideName(.right)) sync log.txt".replacingOccurrences(of: "/", with: "-")
        panel.allowedContentTypes = [.plainText]
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return }
        do {
            try await fileService.writeText(log, to: url)
        } catch {
            alert = AlertMessage(title: String(localized: "Couldn’t Export Log"), message: error.localizedDescription)
        }
    }

    // MARK: - Running

    func runBatchSync() {
        guard let session = batchSync, !session.isRunning, session.result == nil, !isPerformingFileOperation else { return }
        guard writeAccess() else {
            // The subscription ended while the sheet was open: the offer replaces the sheet.
            batchSync = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.isShowingSubscriptionOffer = true
            }
            return
        }
        if session.isPlanning {
            // The button waits for the dry run; this covers callers that don't. Access was
            // checked at the request.
            Task { [weak self] in
                await self?.batchPlanIsReady()
                self?.startPlannedBatchSync()
            }
            return
        }
        startPlannedBatchSync()
    }

    private func startPlannedBatchSync() {
        guard let session = batchSync, !session.isRunning, !session.isPlanning, session.result == nil, !isPerformingFileOperation else { return }
        guard batchSyncBlocker(session) == nil else {
            NSSound.beep()
            return
        }
        startBatchSync(session)
    }

    private func startBatchSync(_ initial: BatchSyncSession) {
        var session = initial
        let plan = session.plan
        let excluded = session.excluded
        let options = session.plannedOptions
        let included = plan.operations.filter { !excluded.contains($0.id) }
        guard !included.isEmpty else { return }
        session.isRunning = true
        session.errorMessage = nil
        session.progress = BatchSyncProgress(total: included.count, totalBytes: included.filter { $0.kind == .copy }.reduce(0) { $0 + $1.bytes })
        batchSync = session
        let activity = LongOperations.shared.begin(.sync, model: self)

        let paths = Self.affectedPaths(of: included)
        let service = fileService
        let verify = session.options.verifyCopies
        let report: @Sendable (BatchSyncProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.batchSync?.isRunning == true else { return }
                self.batchSync?.progress = progress
                LongOperations.shared.update(activity, fraction: progress.fraction)
            }
        }
        // Part of the file-operation queue, so an undo chosen meanwhile waits for the sync.
        let previous = fileOperationTail
        pendingFileOperations += 1
        isPerformingFileOperation = true
        // The task keeps the window's model alive until the sync ends, so it is always recorded
        // in the history and made undoable, even if the window closes meanwhile.
        batchSyncTask = Task { [self] in
            await previous?.value
            var (record, _) = await service.execute(plan, excluding: excluded, verify: verify, progress: report)
            record.endDate = max(record.endDate, record.startDate)
            self.pendingFileOperations -= 1
            self.isPerformingFileOperation = self.pendingFileOperations > 0
            let log = BatchSyncLog.text(
                record: record, plan: plan, excluded: excluded, options: options,
                leftName: self.sideName(.left), rightName: self.sideName(.right)
            )
            if record.changedAnything {
                let historyID = self.recordBatchHistory(record, operations: included, options: options, log: log)
                self.registerBatchUndo(record: record, plan: plan, excluded: excluded, verify: verify, paths: paths, historyID: historyID)
            }
            let unresolved = plan.conflicts.filter { $0.resolution == nil }.count
            let result = BatchSyncResult(
                completed: record.completedOperations,
                total: included.count,
                failures: record.failures,
                held: record.held,
                skipped: record.held.count + excluded.count + plan.skipped.count + unresolved,
                stopReason: record.stopReason,
                wasCancelled: record.wasCancelled,
                copiedBytes: record.copiedBytes,
                duration: record.endDate.timeIntervalSince(record.startDate),
                log: log,
                canUndo: record.changedAnything && record.snapshots != nil
            )
            if !record.failures.isEmpty {
                self.logger.error("Sync finished with \(record.failures.count) failures")
            }
            if self.batchSync != nil {
                self.batchSync?.isRunning = false
                self.batchSync?.progress = nil
                self.batchSync?.result = result
            }
            LongOperations.shared.end(activity, title: Self.notificationTitle(for: result, sync: options.mode == .merge ? String(localized: "Merge") : String(localized: "Sync")), body: self.windowName)
            self.refreshAfterBatch(paths)
        }
        fileOperationTail = batchSyncTask
    }

    /// Closes the sheet after a sync finished.
    func closeBatchSync() {
        guard batchSync?.isRunning != true else { return }
        batchPlanTask?.cancel()
        batchSync = nil
    }

    /// The notification's title for a finished sync.
    private static func notificationTitle(for result: BatchSyncResult, sync: String) -> String {
        if result.stopReason != nil || result.wasCancelled {
            return String(localized: "\(sync) stopped after \(result.completed) of \(result.total) items", comment: "Notification. The first argument is “Sync” or “Merge”.")
        }
        if !result.failures.isEmpty {
            return String(localized: "\(sync) finished with \(result.failures.count) problems", comment: "Notification. The first argument is “Sync” or “Merge”.")
        }
        return String(localized: "\(sync) finished", comment: "Notification. The argument is “Sync” or “Merge”.")
    }

    /// "Left ↔ Right", for notifications.
    var windowName: String {
        "\(sideName(.left)) ↔ \(sideName(.right))"
    }

    /// One history entry for the whole sync.
    private func recordBatchHistory(_ record: BatchSyncRecord, operations: [SyncOperation], options: BatchSyncOptions, log: String) -> UUID? {
        guard let left = leftFolderURL, let right = rightFolderURL else { return nil }
        let items = operations.map { operation -> HistoryItem in
            let action: HistoryItem.Action = switch operation.kind {
            case .rename: .renamed
            case .copy: operation.overwrites ? .updated : .added
            case .trash: .trashed
            }
            return HistoryItem(action: action, path: operation.path, previousPath: operation.previousPath, side: operation.destination)
        }
        var title = switch options.mode {
        case .oneWay: String(localized: "Sync \(sideName(options.direction.source)) → \(sideName(options.direction.destination))")
        case .merge: String(localized: "Merge \(sideName(.left)) ⇄ \(sideName(.right))")
        }
        if record.endedEarly {
            title = String(localized: "\(title) (stopped after \(record.completedOperations) of \(operations.count))")
        } else if !record.failures.isEmpty {
            title = String(localized: "\(title) (\(record.failures.count) problems)", comment: "History entry title for a sync in which some files failed. The first argument is the sync's title.")
        }
        return history.record(
            HistoryDraft(kind: .sync, title: title, direction: options.mode == .oneWay ? options.direction : nil, items: items, log: log),
            leftRoot: left,
            rightRoot: right,
            snapshots: record.snapshots,
            renames: record.renames.map {
                HistoryRename(from: $0.from.path(percentEncoded: false), to: $0.to.path(percentEncoded: false), createdFolders: $0.createdFolders.map { $0.path(percentEncoded: false) })
            },
            trashed: record.trashed
        )
    }

    private static func affectedPaths(of operations: [SyncOperation]) -> Set<String> {
        var paths = Set<String>()
        for operation in operations {
            paths.insert(operation.path)
            if let previous = operation.previousPath { paths.insert(previous) }
        }
        return paths
    }

    /// Small syncs refresh just their paths; large ones rescan (fast thanks to the cache).
    private func refreshAfterBatch(_ paths: Set<String>) {
        if paths.count > 200 {
            rescan()
        } else {
            scheduleRefresh(paths)
        }
    }

    private func registerBatchUndo(record: BatchSyncRecord, plan: BatchSyncPlan, excluded: Set<Int>, verify: Bool, paths: Set<String>, historyID: UUID?) {
        guard let undoManager, record.snapshots != nil else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.revertBatch(record, plan: plan, excluded: excluded, verify: verify, paths: paths, historyID: historyID)
            }
        }
        undoManager.setActionName(String(localized: "undo.sync", defaultValue: "Sync", comment: "Undo action name, shown after “Undo”: use a noun where the language prefers one"))
    }

    /// Undo. Registers the redo (running the same plan again) synchronously.
    private func revertBatch(_ record: BatchSyncRecord, plan: BatchSyncPlan, excluded: Set<Int>, verify: Bool, paths: Set<String>, historyID: UUID?) {
        guard let undoManager else { return }
        guard !history.wasReverted(historyID) else {
            NSSound.beep()
            return
        }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.redoBatch(plan: plan, excluded: excluded, verify: verify, paths: paths, historyID: historyID)
            }
        }
        undoManager.setActionName(String(localized: "undo.sync", defaultValue: "Sync", comment: "Undo action name, shown after “Undo”: use a noun where the language prefers one"))
        let service = fileService
        enqueueFileOperation { [self] in
            do {
                try await service.revert(record)
                if let historyID { history.setState(historyID, .undone) }
            } catch {
                alert = AlertMessage(title: String(localized: "Couldn’t Undo Sync"), message: error.localizedDescription)
            }
            refreshAfterBatch(paths)
        }
    }

    /// Redo. Registers the next undo synchronously; its record arrives when the run ends.
    private func redoBatch(plan: BatchSyncPlan, excluded: Set<Int>, verify: Bool, paths: Set<String>, historyID: UUID?) {
        guard let undoManager else { return }
        let box = BatchRecordBox()
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                // Without snapshots (over the size limit) the contents couldn't be put back.
                guard let record = box.record, record.snapshots != nil else {
                    NSSound.beep()
                    return
                }
                target.revertBatch(record, plan: plan, excluded: excluded, verify: verify, paths: paths, historyID: historyID)
            }
        }
        undoManager.setActionName(String(localized: "undo.sync", defaultValue: "Sync", comment: "Undo action name, shown after “Undo”: use a noun where the language prefers one"))
        let service = fileService
        enqueueFileOperation { [self] in
            let (record, _) = await service.execute(plan, excluding: excluded, verify: verify) { _ in }
            box.record = record
            if let historyID { history.setState(historyID, .applied) }
            if let failure = record.failures.first {
                let message = record.failures.count == 1
                    ? "\(failure.path): \(failure.message)"
                    : String(localized: "\(record.failures.count) items couldn’t be synced. The first: \(failure.path): \(failure.message)")
                alert = AlertMessage(title: String(localized: "Couldn’t Redo Sync"), message: message)
            }
            refreshAfterBatch(paths)
        }
    }

    // MARK: - Patches

    /// The selected text file's changes as a unified diff, or `nil` for non-text selections.
    func patchForCurrentFile() -> String? {
        guard let diff = textDiff, let selected = selectedNode, let node = activeDiffNode else { return nil }
        if let match = moves.match(for: selected), !match.isDirectory {
            return PatchBuilder.unifiedDiff(oldPath: match.leftPath, newPath: match.rightPath, diff: diff, rename: true)
        }
        return PatchBuilder.unifiedDiff(
            oldPath: node.existsOnLeft ? node.relativePath : nil,
            newPath: node.existsOnRight ? node.relativePath : nil,
            diff: diff
        )
    }

    func copyPatchForCurrentFile() {
        guard let patch = patchForCurrentFile() else {
            NSSound.beep()
            return
        }
        FinderActions.copyToPasteboard(patch)
    }

    /// Every difference as patch entries (left = old, right = new); moves become renames.
    func patchEntries() -> [PatchBuilder.Entry] {
        var entries: [PatchBuilder.Entry] = []
        for match in moves.allMatches where !match.isDirectory {
            guard let left = DiffTree.node(at: match.leftPath, in: rootNodes),
                  let right = DiffTree.node(at: match.rightPath, in: rootNodes)
            else { continue }
            entries.append(PatchBuilder.Entry(oldPath: match.leftPath, newPath: match.rightPath, leftURL: left.leftURL, rightURL: right.rightURL, isRename: true))
        }
        DiffTree.forEachDepthFirst(rootNodes) { node in
            guard !node.isDirectory, !node.isSymlink, moves.match(for: node) == nil else { return }
            switch node.status {
            case .modified where !node.hasKindMismatch:
                entries.append(PatchBuilder.Entry(oldPath: node.relativePath, newPath: node.relativePath, leftURL: node.leftURL, rightURL: node.rightURL, isRename: false))
            case .leftOnly:
                entries.append(PatchBuilder.Entry(oldPath: node.relativePath, newPath: nil, leftURL: node.leftURL, rightURL: nil, isRename: false))
            case .rightOnly:
                entries.append(PatchBuilder.Entry(oldPath: nil, newPath: node.relativePath, leftURL: nil, rightURL: node.rightURL, isRename: false))
            default:
                break
            }
        }
        return entries.sorted { ($0.oldPath ?? $0.newPath ?? "") < ($1.oldPath ?? $1.newPath ?? "") }
    }

    func exportPatch() async {
        guard hasScanned else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Patch")
        panel.message = String(localized: "A unified diff that turns “\(sideName(.left))” into “\(sideName(.right))”.")
        panel.nameFieldStringValue = "\(sideName(.left)) to \(sideName(.right)).patch".replacingOccurrences(of: "/", with: "-")
        if let type = UTType(filenameExtension: "patch") { panel.allowedContentTypes = [type] }
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return }
        isPerformingFileOperation = true
        defer { isPerformingFileOperation = false }
        do {
            // Strict options: a patch that skipped whitespace-only edits wouldn't turn the
            // left side into the right one.
            let patch = try await PatchBuilder.patch(for: patchEntries(), options: DiffOptions())
            try await fileService.writeText(patch, to: url)
        } catch {
            alert = AlertMessage(title: String(localized: "Couldn’t Export Patch"), message: error.localizedDescription)
        }
    }
}

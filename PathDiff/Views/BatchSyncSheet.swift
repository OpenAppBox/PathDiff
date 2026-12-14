//
//  BatchSyncSheet.swift
//  PathDiff
//

import AppKit
import SwiftUI

/// Sync with a dry run: choose what to sync, review (and untick) every planned operation,
/// then run it. The whole sync is one undo step.
struct BatchSyncSheet: View {
    let viewModel: DiffViewModel

    var body: some View {
        if let session = viewModel.batchSync {
            VStack(spacing: 0) {
                header(session)
                if let result = session.result {
                    Divider()
                    BatchSyncResultView(viewModel: viewModel, result: result)
                } else {
                    options(session)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                    Divider()
                    summary(session)
                    warnings(session)
                    OperationList(viewModel: viewModel, session: session)
                }
                Divider()
                footer(session)
            }
            .frame(width: 760, height: 680)
        }
    }

    // MARK: Header and options

    private func header(_ session: BatchSyncSession) -> some View {
        HStack(spacing: 14) {
            IconTile(systemName: "arrow.triangle.2.circlepath", color: .accentColor, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Sync Folders").font(.title3.weight(.semibold))
                Text(session.result == nil
                    ? String(localized: "This is a dry run: review every change below. Nothing is written until you click Sync.")
                    : String(localized: "The sync has ended. Here is what it did."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private func options(_ session: BatchSyncSession) -> some View {
        let left = viewModel.sideName(.left)
        let right = viewModel.sideName(.right)
        let direction = session.options.direction
        let destination = viewModel.sideName(direction.destination)
        let source = direction == .leftToRight ? left : right
        let reversed = direction == .leftToRight ? "\(right) → \(left)" : "\(left) → \(right)"
        let isMerge = session.options.mode == .merge
        return VStack(alignment: .leading, spacing: 14) {
            Picker("Mode", selection: binding(\.options.mode)) {
                ForEach(BatchSyncMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            if isMerge {
                mergeCard(left: left, right: right)
            } else {
                HStack(spacing: 12) {
                    endpoint(direction == .leftToRight ? .left : .right, role: String(localized: "From", comment: "Sync source folder"))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.accentColor.gradient))
                    endpoint(direction.destination, role: String(localized: "To", comment: "Sync destination folder"))
                    Spacer(minLength: 8)
                    Button {
                        withAnimation(.snappy) {
                            viewModel.updateBatchSync { $0.options.direction = $0.options.direction == .leftToRight ? .rightToLeft : .leftToRight }
                        }
                    } label: {
                        Label("Reverse", systemImage: "arrow.left.arrow.right")
                    }
                    .help("Sync \(reversed) instead")
                }
                .padding(12)
                .cardBackground()
                .comparisonLayout()
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Direction: \(source) to \(destination)")
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Text("Scope").foregroundStyle(.secondary)
                    Picker("Scope", selection: scopeBinding(session)) {
                        Text("Everything").tag(false)
                        Text("Selected Items (\(session.selectionIDs.count))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(session.selectionIDs.isEmpty)
                }
                GridRow(alignment: .top) {
                    Text("Include").foregroundStyle(.secondary)
                    if isMerge {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("Replace the older copy of each modified file with the newer one", isOn: binding(\.options.copyModified))
                            Toggle("Copy items missing from either side", isOn: binding(\.options.copyMissing))
                            Text("Nothing is deleted or overwritten with an older copy. Moved and renamed items stay where they are.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("Update modified files in “\(destination)”", isOn: binding(\.options.copyModified))
                            Toggle("Copy items missing from “\(destination)”", isOn: binding(\.options.copyMissing))
                            Toggle("Apply moves and renames instead of copying again", isOn: binding(\.options.applyMoves))
                                .disabled(viewModel.moves.isEmpty)
                            Toggle(isOn: binding(\.options.deleteExtras)) {
                                HStack(spacing: 4) {
                                    Text("Move extra items in “\(destination)” to the Trash")
                                    Text("(mirror)").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                GridRow(alignment: .top) {
                    Text("Safety").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        if !isMerge {
                            Toggle("Don’t replace files that are newer in “\(destination)”", isOn: binding(\.options.keepNewerFiles))
                                .help("Files whose copy in the destination was changed more recently start unticked")
                        }
                        Toggle("Verify each copy against the original", isOn: binding(\.options.verifyCopies))
                            .help("Reads every copied file back from the disk and compares it. Slower; useful for USB drives and memory cards.")
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .disabled(session.isRunning)
    }

    /// Both folders with a two-way arrow: each receives what only the other has.
    private func mergeCard(left: String, right: String) -> some View {
        HStack(spacing: 12) {
            endpoint(.left, role: String(localized: "Folder"))
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor.gradient))
            endpoint(.right, role: String(localized: "Folder"))
            Spacer(minLength: 8)
            Text("Each folder gets what only the other has; the newer copy of a changed file wins.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 220, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .cardBackground()
        .comparisonLayout()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Merge \(left) and \(right) in both directions")
    }

    private func endpoint(_ side: Side, role: String) -> some View {
        HStack(spacing: 8) {
            if let url = side == .left ? viewModel.leftFolderURL : viewModel.rightFolderURL {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
                    .resizable()
                    .frame(width: 28, height: 28)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(role.localizedUppercase)
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)
                Text(viewModel.sideName(side))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .frame(maxWidth: 220, alignment: .leading)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<BatchSyncSession, Value>) -> Binding<Value> {
        // The sheet only renders while a session exists, so it is always available here.
        Self.sessionBinding(viewModel, keyPath, fallback: viewModel.batchSync ?? BatchSyncSession(selectionIDs: []))
    }

    /// A binding to a session value that stays readable after the session ends.
    ///
    /// Cancelling clears the session immediately, but SwiftUI still reads the controls'
    /// bindings while the sheet animates away; they then return the last value shown.
    static func sessionBinding<Value>(
        _ viewModel: DiffViewModel,
        _ keyPath: WritableKeyPath<BatchSyncSession, Value>,
        fallback: BatchSyncSession
    ) -> Binding<Value> {
        Binding(
            get: { viewModel.batchSync?[keyPath: keyPath] ?? fallback[keyPath: keyPath] },
            set: { value in viewModel.updateBatchSync { $0[keyPath: keyPath] = value } }
        )
    }

    private func scopeBinding(_ session: BatchSyncSession) -> Binding<Bool> {
        Binding(
            get: { viewModel.batchSync?.scopeIDs != nil },
            set: { selected in
                viewModel.updateBatchSync { $0.scopeIDs = selected ? $0.selectionIDs : nil }
            }
        )
    }

    // MARK: Summary

    private func summary(_ session: BatchSyncSession) -> some View {
        let totals = session.plan.totals(excluding: session.excluded)
        // Whole sentences for VoiceOver, one per kind of operation.
        var parts: [String] = []
        if totals.renames > 0 { parts.append(String(localized: "\(totals.renames) items will be renamed.")) }
        if totals.copiedFiles > 0 { parts.append(String(localized: "\(totals.copiedFiles) files (\(DisplayFormat.byteCount(totals.copiedBytes))) will be copied.")) }
        if totals.trashed > 0 { parts.append(String(localized: "\(totals.trashed) items (\(totals.trashedFiles) files) will be moved to the Trash.")) }
        let undoable = viewModel.batchSyncIsUndoable(session)
        return HStack(spacing: 8) {
            if parts.isEmpty {
                Label {
                    Text(session.options.mode == .merge
                        ? String(localized: "Nothing to do — neither folder is missing anything.")
                        : String(localized: "Nothing to do — the destination already matches."))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.extra)
                }
                .font(.callout.weight(.medium))
            } else {
                if totals.renames > 0 {
                    SummaryChip(systemImage: "arrow.turn.down.right", text: String(localized: "\(totals.renames) renames"), color: ChangeKind.moved.color)
                }
                if totals.copiedFiles > 0 {
                    SummaryChip(systemImage: "doc.on.doc", text: String(localized: "\(totals.copiedFiles) files") + " · " + DisplayFormat.byteCount(totals.copiedBytes), color: .accentColor)
                }
                if totals.trashed > 0 {
                    SummaryChip(systemImage: "trash", text: String(localized: "\(totals.trashed) to Trash (\(totals.trashedFiles) files)"), color: Palette.missing)
                }
            }
            Spacer()
            if session.isPlanning {
                ProgressView().controlSize(.small)
                Text("Planning…").font(.caption).foregroundStyle(.secondary)
            } else if !parts.isEmpty {
                Label(undoable ? String(localized: "Undo with ⌘Z") : String(localized: "Too large to undo"), systemImage: undoable ? "arrow.uturn.backward" : "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(undoable ? Color.secondary : Color.orange)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Palette.barFill)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(parts.isEmpty ? String(localized: "Nothing to do") : parts.joined(separator: " "))
    }

    // MARK: Warnings

    /// Problems the sync would run into: not enough space, a drive without a Trash.
    @ViewBuilder
    private func warnings(_ session: BatchSyncSession) -> some View {
        let shortfall = viewModel.batchSyncSpaceShortfall(session)
        let deletes = viewModel.batchSyncDeletesPermanently(session)
        if shortfall != nil || deletes {
            VStack(alignment: .leading, spacing: 8) {
                if shortfall != nil {
                    Label {
                        Text(viewModel.batchSyncBlocker(session) ?? "")
                    } icon: {
                        Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(.red)
                    }
                }
                if deletes {
                    let side = session.volumes.sidesWithoutTrash.sorted { $0.rawValue < $1.rawValue }.first ?? .right
                    VStack(alignment: .leading, spacing: 6) {
                        Label {
                            Text("“\(viewModel.sideName(side))” is on a drive without a Trash, so the items to remove there will be deleted permanently.")
                        } icon: {
                            Image(systemName: "trash.slash").foregroundStyle(.red)
                        }
                        Toggle("Delete these items permanently", isOn: binding(\.confirmsPermanentDeletion))
                            .padding(.leading, 24)
                    }
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Color.red.opacity(0.07))
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    // MARK: Footer

    @ViewBuilder
    private func footer(_ session: BatchSyncSession) -> some View {
        HStack(spacing: 12) {
            if let result = session.result {
                Button {
                    Task { await viewModel.exportBatchSyncLog() }
                } label: {
                    Label("Export Log…", systemImage: "square.and.arrow.down")
                }
                .help("Save what the sync did, skipped and couldn’t do as a text file")
                if result.canUndo {
                    Text("Undo with ⌘Z").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { viewModel.closeBatchSync() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            } else {
                if let progress = session.progress, session.isRunning {
                    ProgressDetails(progress: progress)
                } else if let error = session.errorMessage {
                    Label(error, systemImage: "exclamationmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else {
                    Button {
                        viewModel.copyBatchSyncPlan()
                    } label: {
                        Label("Copy Dry Run", systemImage: "doc.on.clipboard")
                    }
                    .help("Copy the list of planned operations as text")
                }
                Spacer()
                Button(session.isRunning ? String(localized: "Stop") : String(localized: "Cancel")) { viewModel.cancelBatchSync() }
                    .keyboardShortcut(.cancelAction)
                let included = session.plan.operations.count - session.excluded.count
                let trashes = !session.plan.operations(of: .trash, excluding: session.excluded).isEmpty
                let deletes = viewModel.batchSyncDeletesPermanently(session)
                let blocker = viewModel.batchSyncBlocker(session)
                Button(deletes ? String(localized: "Sync and Delete") : trashes ? String(localized: "Sync and Move to Trash") : String(localized: "Sync")) { viewModel.runBatchSync() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(trashes ? .red : .accentColor)
                    .disabled(session.isRunning || session.isPlanning || included == 0 || blocker != nil)
                    .help(blocker ?? "")
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

/// A running sync's progress: bytes, speed, time left and the current file.
private struct ProgressDetails: View {
    let progress: BatchSyncProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: progress.fraction)
                .frame(width: 260)
            Text(status)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(progress.isVerifying ? String(localized: "Verifying \(progress.currentPath)") : progress.currentPath)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 360, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var status: String {
        guard progress.totalBytes > 0 else {
            return String(localized: "\(progress.completed) of \(progress.total) items")
        }
        var parts = [String(localized: "\(DisplayFormat.byteCount(progress.copiedBytes)) of \(DisplayFormat.byteCount(progress.totalBytes))", comment: "Sync progress: bytes copied of the total")]
        if progress.bytesPerSecond > 0 {
            parts.append(String(localized: "\(DisplayFormat.byteCount(Int64(progress.bytesPerSecond)))/s", comment: "Sync speed, for example “45 MB/s”"))
        }
        if let remaining = progress.secondsRemaining, remaining >= 1 {
            let duration = Duration.seconds(remaining.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
            parts.append(String(localized: "about \(duration) left", comment: "Sync progress: time remaining, for example “about 2 min, 10 sec left”"))
        }
        return parts.joined(separator: " · ")
    }
}

/// A finished sync: what was done, what failed and why.
private struct BatchSyncResultView: View {
    let viewModel: DiffViewModel
    let result: BatchSyncResult

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 30))
                    .foregroundStyle(color)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(details).font(.callout).foregroundStyle(.secondary)
                }
            }
            if !result.failures.isEmpty || !result.held.isEmpty {
                List {
                    if !result.failures.isEmpty {
                        Section("Couldn’t Sync") {
                            ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
                                row(failure, symbol: "xmark.octagon.fill", color: .red)
                            }
                        }
                    }
                    if !result.held.isEmpty {
                        Section("Not Deleted") {
                            ForEach(Array(result.held.enumerated()), id: \.offset) { _, held in
                                row(held, symbol: "pause.circle.fill", color: .orange)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            } else {
                Spacer()
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ failure: SyncFailure, symbol: String, color: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(failure.path.isEmpty ? String(localized: "The sync") : failure.path).font(.callout.monospaced()).lineLimit(1).truncationMode(.head)
                Text(failure.message).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }

    private var symbol: String {
        if result.stopReason != nil || result.wasCancelled { return "stop.circle.fill" }
        return result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var color: Color {
        if result.stopReason != nil || result.wasCancelled || !result.failures.isEmpty { return .orange }
        return Palette.extra
    }

    private var title: String {
        if let reason = result.stopReason {
            return String(localized: "Stopped after \(result.completed) of \(result.total) items: \(reason)", comment: "Sync summary after an error ended the sync early. The last argument is the error.")
        }
        if result.wasCancelled {
            return String(localized: "Stopped after \(result.completed) of \(result.total) items", comment: "Sync summary after the user clicked Stop")
        }
        if !result.failures.isEmpty {
            return String(localized: "\(result.completed) of \(result.total) items synced; \(result.failures.count) problems")
        }
        return String(localized: "\(result.completed) items synced")
    }

    private var details: String {
        let duration = Duration.seconds(max(1, result.duration.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        var parts = [String(localized: "\(DisplayFormat.byteCount(result.copiedBytes)) copied in \(duration)", comment: "Sync summary, for example “3.2 GB copied in 4 min, 12 sec”")]
        if result.skipped > 0 { parts.append(String(localized: "\(result.skipped) skipped")) }
        return parts.joined(separator: " · ")
    }
}

/// The dry run: every planned operation, grouped by kind, each individually excludable.
private struct OperationList: View {
    let viewModel: DiffViewModel
    let session: BatchSyncSession

    var body: some View {
        List {
            section(.rename, title: String(localized: "Rename"), systemImage: "arrow.turn.down.right", color: ChangeKind.moved.color)
            section(.copy, title: String(localized: "Copy"), systemImage: "doc.on.doc", color: .accentColor)
            section(.trash, title: String(localized: "Move to Trash"), systemImage: "trash", color: Palette.missing)
            if !session.plan.conflicts.isEmpty {
                Section {
                    ForEach(session.plan.conflicts) { conflict in
                        ConflictRow(viewModel: viewModel, conflict: conflict)
                    }
                } header: {
                    HStack(spacing: 8) {
                        IconTile(systemName: "exclamationmark.2", color: .orange, size: 18)
                        Text("Conflicts")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(DisplayFormat.count(session.plan.conflicts.count))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("Changed on both sides at about the same time. Pick the copy to keep, or skip it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !session.plan.skipped.isEmpty {
                Section("Skipped") {
                    ForEach(session.plan.skipped, id: \.path) { item in
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.path).font(.callout.monospaced())
                                Text(item.reason).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if session.plan.operations.isEmpty && session.plan.skipped.isEmpty && session.plan.conflicts.isEmpty && !session.isPlanning {
                ContentUnavailableView("Nothing to Sync", systemImage: "checkmark.circle", description: Text(session.options.mode == .merge ? String(localized: "With these options, neither folder is missing anything.") : String(localized: "With these options, the destination already matches.")))
            }
        }
        .disabled(session.isRunning)
    }

    @ViewBuilder
    private func section(_ kind: SyncOperation.Kind, title: String, systemImage: String, color: Color) -> some View {
        let operations = session.plan.operations.filter { $0.kind == kind }
        if !operations.isEmpty {
            Section {
                ForEach(operations) { operation in
                    OperationRow(
                        operation: operation,
                        destinationName: session.options.mode == .merge ? viewModel.sideName(operation.destination) : nil,
                        color: color,
                        isIncluded: !session.excluded.contains(operation.id),
                        newerSideName: operation.destinationIsNewer ? viewModel.sideName(operation.destination) : nil
                    ) { included in
                        viewModel.setBatchOperation(operation.id, included: included)
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    IconTile(systemName: systemImage, color: color, size: 18)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(DisplayFormat.count(operations.count))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("All") { viewModel.setBatchOperations(of: kind, included: true) }
                    Button("None") { viewModel.setBatchOperations(of: kind, included: false) }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
    }
}

private struct OperationRow: View {
    let operation: SyncOperation
    /// Shown in merges, where operations go both ways.
    let destinationName: String?
    let color: Color
    let isIncluded: Bool
    /// For overwrites whose destination copy is newer: the destination's name.
    var newerSideName: String? = nil
    let onToggle: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { isIncluded }, set: onToggle))
                .toggleStyle(.checkbox)
                .labelsHidden()
            FileIconView(name: (operation.path as NSString).lastPathComponent, isDirectory: operation.isFolder, size: 20)
                .saturation(isIncluded ? 1 : 0)
            VStack(alignment: .leading, spacing: 1) {
                Text(primaryText)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                    .strikethrough(!isIncluded)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            TagLabel(text: badge, color: isIncluded ? color : .secondary)
        }
        .opacity(isIncluded ? 1 : 0.55)
        .accessibilityElement(children: .combine)
    }

    private var primaryText: String {
        operation.path + (operation.isFolder ? "/" : "")
    }

    private var detail: String {
        var parts: [String] = []
        if let destinationName {
            parts.append(operation.destination == .left ? String(localized: "← to \(destinationName)") : String(localized: "→ to \(destinationName)"))
        }
        if let destinationName = newerSideName { parts.append(String(localized: "Newer in “\(destinationName)”", comment: "Sync dry run: the file being replaced was changed more recently")) }
        if let previous = operation.previousPath { parts.append(String(localized: "from \(previous)")) }
        if operation.isFolder { parts.append(String(localized: "\(operation.fileCount) files")) }
        if operation.bytes > 0 { parts.append(DisplayFormat.byteCount(operation.bytes)) }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }

    private var badge: String {
        switch operation.kind {
        case .rename: String(localized: "Rename")
        case .copy: operation.overwrites ? String(localized: "Update") : String(localized: "Add")
        case .trash: operation.deletesPermanently
            ? String(localized: "Delete", comment: "Badge: the item will be deleted permanently (the drive has no Trash)")
            : String(localized: "Trash", comment: "Badge: the item will be moved to the Trash")
        }
    }
}

/// A merge conflict: keep the left copy, the right copy, or neither, after looking at the diff.
private struct ConflictRow: View {
    let viewModel: DiffViewModel
    let conflict: SyncConflict

    var body: some View {
        HStack(spacing: 10) {
            FileIconView(name: (conflict.path as NSString).lastPathComponent, isDirectory: false, size: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(conflict.path)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(verbatim: "\(viewModel.sideName(.left)): \(DisplayFormat.date(conflict.leftModified)) · \(viewModel.sideName(.right)): \(DisplayFormat.date(conflict.rightModified))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Button("Open Diff") { viewModel.reviewConflict(conflict.path) }
                .buttonStyle(.link)
                .font(.caption)
            Picker("Keep", selection: Binding(
                get: { conflict.resolution },
                set: { viewModel.resolveConflict(conflict.path, keeping: $0) }
            )) {
                Text("Skip").tag(Side?.none)
                Text("Keep \(viewModel.sideName(.left))").tag(Side?.some(.left))
                Text("Keep \(viewModel.sideName(.right))").tag(Side?.some(.right))
            }
            .labelsHidden()
            .fixedSize()
        }
        .accessibilityElement(children: .contain)
    }
}

/// One total in the dry-run summary.
private struct SummaryChip: View {
    let systemImage: String
    let text: String
    let color: Color

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.callout.weight(.medium).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.12)))
            .lineLimit(1)
            .fixedSize()
    }
}

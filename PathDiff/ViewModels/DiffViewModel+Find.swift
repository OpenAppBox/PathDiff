//
//  DiffViewModel+Find.swift
//  PathDiff
//

import AppKit
import Foundation

/// Find in the diff, and selecting and copying lines.
extension DiffViewModel {
    /// A read-only text diff is showing (the editor has its own Find bar).
    var canFindInDiff: Bool {
        textDiff != nil && editSession == nil
    }

    func showFind() {
        guard canFindInDiff else { return }
        find.isVisible = true
        findFocusRequest += 1
        if !find.options.query.isEmpty { refreshFind(keepingPosition: true) }
    }

    func hideFind() {
        findTask?.cancel()
        find = DiffFindState(options: find.options)
    }

    /// Changes the search text or options; searching waits for a short pause in typing.
    func updateFind(_ change: (inout FindOptions) -> Void) {
        var options = find.options
        change(&options)
        guard options != find.options else { return }
        find.options = options
        refreshFind(keepingPosition: false, after: .milliseconds(120))
    }

    /// Searches the open diff again (new text, options, file or layout), in the background.
    func refreshFind(keepingPosition: Bool, after delay: Duration = .zero) {
        findTask?.cancel()
        guard find.isVisible, let diff = textDiff, !find.options.query.isEmpty else {
            find.matches = []
            find.current = nil
            find.isSearching = false
            return
        }
        let options = find.options
        let unified = settings.diffLayout == .unified
        let previous = find.currentMatch
        find.isSearching = true
        findTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let matches = await Self.search(diff, options: options, unified: unified)
            guard let self, !Task.isCancelled, self.find.options == options else { return }
            self.find.matches = matches
            self.find.isUnified = unified
            self.find.isSearching = false
            if matches.isEmpty {
                self.find.current = nil
                if !keepingPosition { AccessibilityAnnouncer.announce(self.findStatus) }
                return
            }
            // Stay on the same match when it's still there; otherwise the first one at or
            // after where the search was, so typing more text doesn't jump back to the top.
            if keepingPosition, let previous, let same = matches.firstIndex(of: previous) {
                self.find.current = same
            } else {
                let start = previous?.row ?? self.firstVisibleRowHint
                self.find.current = matches.firstIndex { $0.row >= start } ?? 0
                self.revealCurrentMatch()
                AccessibilityAnnouncer.announce(self.findStatus)
            }
        }
    }

    @concurrent
    private static func search(_ diff: TextDiff, options: FindOptions, unified: Bool) async -> [DiffFindMatch] {
        DiffFinder.matches(in: diff, options: options, unified: unified)
    }

    func findNext() { moveFind(by: 1) }
    func findPrevious() { moveFind(by: -1) }

    private func moveFind(by step: Int) {
        guard canFindInDiff else { return }
        guard find.isVisible else {
            showFind()
            return
        }
        guard !find.matches.isEmpty else { return }
        let count = find.matches.count
        let current = find.current ?? (step > 0 ? -1 : 0)
        find.current = ((current + step) % count + count) % count
        revealCurrentMatch()
        AccessibilityAnnouncer.announce(findStatus)
    }

    /// Scrolls to the current match, unfolding the unchanged lines around it if needed.
    func revealCurrentMatch() {
        guard let match = find.currentMatch, let diff = textDiff, diff.lines.indices.contains(match.row) else { return }
        if let fold = displayItems.first(where: { item in
            if case .fold(let range) = item { return range.contains(match.row) }
            return false
        }), case .fold(let range) = fold {
            expandedFolds.insert(range.lowerBound)
            rebuildDisplayItems()
        }
        let line = diff.lines[match.row]
        let id: Int
        if settings.diffLayout == .unified {
            let part: UnifiedPart = line.hunkIndex == nil ? .context : (match.side == .left ? .removed : .added)
            id = DiffDisplayItem.unified(row: match.row, part: part).id
        } else {
            id = DiffDisplayItem.line(match.row).id
        }
        diffScrollRequest = DiffScrollRequest(rowID: id)
    }

    /// Where a new search starts: the current change, or the top.
    private var firstVisibleRowHint: Int {
        currentHunk?.rowRange.lowerBound ?? 0
    }

    /// Highlights for one row: its matches, and the current one.
    func findHighlights(forRow row: Int) -> RowFindHighlights {
        guard find.isVisible, let rowMatches = findMatchesByRow[row] else { return .none }
        var highlights = RowFindHighlights()
        for match in rowMatches {
            if match.side == .left { highlights.left.append(match.range) } else { highlights.right.append(match.range) }
        }
        if let current = find.currentMatch, current.row == row {
            highlights.current = (current.side, current.range)
        }
        return highlights
    }

    /// The find bar's count, for example "3 of 41".
    var findStatus: String? {
        guard find.isVisible, !find.options.query.isEmpty, !find.isSearching else { return nil }
        guard !find.matches.isEmpty else { return String(localized: "No matches", comment: "Find bar: nothing found") }
        let count = find.matches.count
        guard let current = find.current else {
            return String(localized: "\(count) matches", comment: "Find bar: number of matches, before moving to one")
        }
        return String(localized: "\(current + 1) of \(count)", comment: "Find bar: the current match and the number of matches, for example “3 of 41”")
    }

    // MARK: - Selecting and copying lines

    /// A click on a line number: selects that line; Shift extends from the last click,
    /// ⌘ adds or removes the line. Lines are selected on one side at a time.
    func clickLineNumber(row: Int, side: Side, extending: Bool, toggling: Bool) {
        guard let diff = textDiff, diff.lines.indices.contains(row), content(of: row, side: side, in: diff) != nil else { return }
        if var selection = lineSelection, selection.side == side {
            if extending {
                let range = min(selection.anchor, row)...max(selection.anchor, row)
                selection.rows = Set(range.filter { content(of: $0, side: side, in: diff) != nil })
            } else if toggling {
                if selection.rows.contains(row) { selection.rows.remove(row) } else { selection.rows.insert(row) }
                selection.anchor = row
            } else {
                selection = DiffLineSelection(side: side, rows: [row], anchor: row)
            }
            lineSelection = selection.rows.isEmpty ? nil : selection
        } else {
            lineSelection = DiffLineSelection(side: side, rows: [row], anchor: row)
        }
    }

    private func content(of row: Int, side: Side, in diff: TextDiff) -> String? {
        side == .left ? diff.lines[row].leftContent : diff.lines[row].rightContent
    }

    /// The selected lines' text, for ⌘C.
    var selectedLinesText: String? {
        guard let selection = lineSelection, let diff = textDiff else { return nil }
        let text = DiffFinder.text(of: selection.rows, side: selection.side, in: diff)
        return text.isEmpty ? nil : text
    }

    /// Context menu "Copy Left Lines" / "Copy Right Lines": the selected rows when the
    /// clicked row is one of them, otherwise the clicked row.
    func copyLines(side: Side, clickedRow row: Int) {
        guard let diff = textDiff else { return }
        let rows = lineSelection.map { $0.rows.contains(row) ? $0.rows : [row] } ?? [row]
        let text = DiffFinder.text(of: rows, side: side, in: diff)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

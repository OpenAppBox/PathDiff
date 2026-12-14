//
//  DiffFind.swift
//  PathDiff
//

import Foundation

/// Which side of the diff Find searches.
nonisolated enum FindScope: String, CaseIterable, Sendable, Hashable {
    case both
    case left
    case right
}

nonisolated struct FindOptions: Hashable, Sendable {
    var query = ""
    var scope = FindScope.both
    var matchCase = false
    var wholeWord = false
}

/// One occurrence of the search text: a row of `TextDiff.lines`, the side it is on, and its
/// `Character` offsets in that side's line (the unit word highlights use).
nonisolated struct DiffFindMatch: Hashable, Sendable {
    let row: Int
    let side: Side
    let range: Range<Int>
}

/// The find bar's state for one window.
struct DiffFindState: Equatable {
    var isVisible = false
    var options = FindOptions()
    /// In the order the layout shows them.
    var matches: [DiffFindMatch] = []
    /// Index into `matches` of the match last moved to.
    var current: Int?
    /// The layout `matches` were ordered for.
    var isUnified = false
    var isSearching = false

    var currentMatch: DiffFindMatch? {
        guard let current, matches.indices.contains(current) else { return nil }
        return matches[current]
    }
}

/// Matches of one row, as handed to the row view.
struct RowFindHighlights: Equatable {
    var left: [Range<Int>] = []
    var right: [Range<Int>] = []
    var current: (side: Side, range: Range<Int>)?

    static let none = RowFindHighlights()

    static func == (lhs: RowFindHighlights, rhs: RowFindHighlights) -> Bool {
        lhs.left == rhs.left && lhs.right == rhs.right
            && lhs.current?.side == rhs.current?.side && lhs.current?.range == rhs.current?.range
    }

    func ranges(_ side: Side) -> [Range<Int>] { side == .left ? left : right }
    func currentRange(_ side: Side) -> Range<Int>? { current?.side == side ? current?.range : nil }
}

/// Lines selected by clicking line numbers, on one side, for copying.
struct DiffLineSelection: Equatable {
    var side: Side
    var rows: Set<Int>
    /// Where a Shift-click range starts.
    var anchor: Int
}

nonisolated enum DiffFinder {
    /// Every match in the diff, in the order the layout shows them: row by row, left before
    /// right side by side; in the unified layout each change lists its removed lines before
    /// its added lines, and an unchanged line (shown once) counts once.
    static func matches(in diff: TextDiff, options: FindOptions, unified: Bool) -> [DiffFindMatch] {
        guard !options.query.isEmpty else { return [] }
        let compare: String.CompareOptions = options.matchCase ? [] : [.caseInsensitive]
        var result: [DiffFindMatch] = []
        for line in diff.lines {
            var sides: [Side] = switch options.scope {
            case .both: [.left, .right]
            case .left: [.left]
            case .right: [.right]
            }
            if unified && line.hunkIndex == nil {
                sides = [line.leftContent != nil ? .left : .right]
            }
            for side in sides {
                guard let content = side == .left ? line.leftContent : line.rightContent else { continue }
                for range in characterRanges(of: options.query, in: content, options: compare, wholeWord: options.wholeWord) {
                    result.append(DiffFindMatch(row: line.id, side: side, range: range))
                }
            }
        }
        guard unified else { return result }
        func key(_ match: DiffFindMatch) -> (Int, Int, Int, Int) {
            let line = diff.lines[match.row]
            guard let hunk = line.hunkIndex else { return (match.row, 0, match.row, match.range.lowerBound) }
            return (diff.hunks[hunk].rowRange.lowerBound, match.side == .left ? 0 : 1, match.row, match.range.lowerBound)
        }
        return result.sorted { key($0) < key($1) }
    }

    /// `Character` offsets of every occurrence of `query` in `text`.
    static func characterRanges(of query: String, in text: String, options: String.CompareOptions, wholeWord: Bool) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var searchStart = text.startIndex
        var offset = 0
        while searchStart < text.endIndex,
              let found = text.range(of: query, options: options, range: searchStart..<text.endIndex) {
            let lower = offset + text.distance(from: searchStart, to: found.lowerBound)
            let length = text.distance(from: found.lowerBound, to: found.upperBound)
            if length > 0, !wholeWord || isWord(found, in: text) {
                result.append(lower..<(lower + length))
            }
            let next = found.upperBound > found.lowerBound ? found.upperBound : text.index(after: found.lowerBound)
            offset = lower + text.distance(from: found.lowerBound, to: next)
            searchStart = next
        }
        return result
    }

    /// Whether the match is a whole word: no letter, digit or underscore right before or after.
    private static func isWord(_ range: Range<String.Index>, in text: String) -> Bool {
        func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_"
        }
        if range.lowerBound > text.startIndex, isWordCharacter(text[text.index(before: range.lowerBound)]) { return false }
        if range.upperBound < text.endIndex, isWordCharacter(text[range.upperBound]) { return false }
        return true
    }

    /// The text of the selected lines of one side, each ending with a line break.
    static func text(of rows: Set<Int>, side: Side, in diff: TextDiff) -> String {
        rows.sorted().compactMap { row -> String? in
            guard diff.lines.indices.contains(row) else { return nil }
            return side == .left ? diff.lines[row].leftContent : diff.lines[row].rightContent
        }
        .map { $0 + "\n" }
        .joined()
    }
}

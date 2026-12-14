//
//  ChangeFilters.swift
//  PathDiff
//

import Foundation

/// Lists only files larger than a size.
nonisolated enum SizeFilter: String, CaseIterable, Identifiable, Sendable, Hashable {
    case any
    case over1MB
    case over100MB
    case over1GB

    var id: Self { self }

    /// Files must be larger than this many bytes.
    var minimumBytes: Int64? {
        switch self {
        case .any: nil
        case .over1MB: 1_000_000
        case .over100MB: 100_000_000
        case .over1GB: 1_000_000_000
        }
    }

    var title: String {
        switch self {
        case .any: String(localized: "Any Size")
        case .over1MB: String(localized: "Over 1 MB")
        case .over100MB: String(localized: "Over 100 MB")
        case .over1GB: String(localized: "Over 1 GB")
        }
    }
}

/// Lists only files modified in a period.
nonisolated enum DateFilter: Hashable, Sendable {
    case any
    case today
    case last7Days
    case last30Days
    /// Both days included.
    case custom(from: Date, to: Date)

    static let presets: [DateFilter] = [.any, .today, .last7Days, .last30Days]

    var title: String {
        switch self {
        case .any: String(localized: "Any Date")
        case .today: String(localized: "Modified Today")
        case .last7Days: String(localized: "Modified in the Last 7 Days")
        case .last30Days: String(localized: "Modified in the Last 30 Days")
        case .custom(let from, let to):
            String(localized: "Modified \(from.formatted(date: .abbreviated, time: .omitted)) – \(to.formatted(date: .abbreviated, time: .omitted))",
                   comment: "Date filter for a custom range; arguments are the first and last day")
        }
    }

    var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    /// The period as dates, measured from `now`; `nil` for any date.
    func interval(now: Date = .now, calendar: Calendar = .current) -> DateInterval? {
        let startOfToday = calendar.startOfDay(for: now)
        switch self {
        case .any:
            return nil
        case .today:
            return DateInterval(start: startOfToday, end: .distantFuture)
        case .last7Days:
            return DateInterval(start: calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday, end: .distantFuture)
        case .last30Days:
            return DateInterval(start: calendar.date(byAdding: .day, value: -29, to: startOfToday) ?? startOfToday, end: .distantFuture)
        case .custom(let from, let to):
            let start = calendar.startOfDay(for: min(from, to))
            let lastDay = calendar.startOfDay(for: max(from, to))
            let end = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay
            return DateInterval(start: start, end: end)
        }
    }
}

/// How rows are ordered inside each section of the Changes list.
nonisolated enum ChangeSort: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// Folder order, as in the tree.
    case name
    /// Largest first.
    case size
    /// Newest first.
    case date

    var id: Self { self }

    var title: String {
        switch self {
        case .name: String(localized: "Name")
        case .size: String(localized: "Size")
        case .date: String(localized: "Date Modified")
        }
    }
}

/// The size and date filters, applied to files (folders are opened up to show their files).
nonisolated struct AttributeFilter: Hashable, Sendable {
    var size = SizeFilter.any
    var date = DateFilter.any

    var isActive: Bool { size != .any || date != .any }

    /// A file matches when the larger of its versions is over the size, and the newer of
    /// its versions was modified in the period. Folders never match.
    func matches(_ node: DiffNode, interval: DateInterval?) -> Bool {
        guard !node.isDirectory else { return false }
        if let minimum = size.minimumBytes, Self.size(of: node) <= minimum { return false }
        if let interval {
            guard let date = Self.date(of: node), interval.contains(date) else { return false }
        }
        return true
    }

    /// The larger of the two versions of a file; a folder's total on the side(s) it has.
    static func size(of node: DiffNode) -> Int64 {
        if node.isDirectory {
            var total: Int64 = 0
            DiffTree.forEachDepthFirst(node.children ?? []) { child in
                guard !child.isDirectory, child.status != .ignored else { return }
                total += max(child.leftMetadata?.size ?? 0, child.rightMetadata?.size ?? 0)
            }
            return total
        }
        return max(node.leftMetadata?.size ?? 0, node.rightMetadata?.size ?? 0)
    }

    /// The newer modification date of the two versions.
    static func date(of node: DiffNode) -> Date? {
        [node.leftMetadata?.modificationDate, node.rightMetadata?.modificationDate].compactMap(\.self).max()
    }
}

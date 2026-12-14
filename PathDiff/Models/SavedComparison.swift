//
//  SavedComparison.swift
//  PathDiff
//

import Foundation

nonisolated extension ComparisonMethod: Codable {}
nonisolated extension BatchSyncMode: Codable {}

/// Settings a saved comparison uses instead of the app's. `nil` keeps the app's setting.
nonisolated struct ComparisonOverrides: Codable, Hashable, Sendable {
    /// Added to the app's ignore patterns.
    var extraIgnorePatterns: [String] = []
    var comparisonMethod: ComparisonMethod?
    var detectsMoves: Bool?
    /// What the Sync sheet starts with.
    var syncMode: BatchSyncMode?
    var syncDirection: SyncDirection?
    var deleteExtras: Bool?
    var keepNewerFiles: Bool?

    var isEmpty: Bool { self == ComparisonOverrides() }

    func applied(to configuration: ScanConfiguration) -> ScanConfiguration {
        var result = configuration
        let extra = extraIgnorePatterns.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !result.ignorePatterns.contains($0) }
        result.ignorePatterns += extra
        if let comparisonMethod { result.options.comparisonMethod = comparisonMethod }
        return result
    }

    func applied(to options: BatchSyncOptions) -> BatchSyncOptions {
        var result = options
        if let syncMode { result.mode = syncMode }
        if let syncDirection { result.direction = syncDirection }
        if let deleteExtras { result.deleteExtras = deleteExtras }
        if let keepNewerFiles { result.keepNewerFiles = keepNewerFiles }
        return result
    }

    /// Ignore patterns as typed in the editor: one per line.
    var ignorePatternsText: String {
        get { extraIgnorePatterns.joined(separator: "\n") }
        set {
            extraIgnorePatterns = newValue
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
    }
}

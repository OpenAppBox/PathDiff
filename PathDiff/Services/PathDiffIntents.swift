//
//  PathDiffIntents.swift
//  PathDiff
//

import AppIntents
import Foundation
import UniformTypeIdentifiers

nonisolated enum PathDiffIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notSubscribed
    case noAccess

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notSubscribed: "PathDiff needs an active subscription for this action. Open PathDiff to subscribe or restore your purchase."
        case .noAccess: "PathDiff can’t open these folders. Pass folders from Finder or the Files actions."
        }
    }
}

/// Waits briefly for the subscription status after launch, then requires a subscription.
private func requireSubscription() async throws {
    let store = SubscriptionStore.shared
    for _ in 0..<50 where store.access == .checking {
        try await Task.sleep(for: .milliseconds(100))
    }
    guard store.access == .subscribed else { throw PathDiffIntentError.notSubscribed }
}

/// Opens two folders side by side.
struct CompareFoldersIntent: AppIntent {
    static let title: LocalizedStringResource = "Compare Folders"
    static let description = IntentDescription("Opens two folders side by side in PathDiff.")
    static let openAppWhenRun = true

    @Parameter(title: "Left Folder", supportedContentTypes: [.folder])
    var left: IntentFile

    @Parameter(title: "Right Folder", supportedContentTypes: [.folder])
    var right: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Compare \(\.$left) with \(\.$right)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await requireSubscription()
        guard let leftURL = left.fileURL, let rightURL = right.fileURL else { throw PathDiffIntentError.noAccess }
        ExternalOpenRouter.shared.open([leftURL, rightURL])
        return .result()
    }
}

/// The result of Count Differences.
struct FolderDifferences: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Folder Differences"

    @Property(title: "Modified")
    var modified: Int
    @Property(title: "Moved")
    var moved: Int
    @Property(title: "Missing")
    var missing: Int
    @Property(title: "Extra")
    var extra: Int
    @Property(title: "Total")
    var total: Int

    init() {
        modified = 0
        moved = 0
        missing = 0
        extra = 0
        total = 0
    }

    init(_ summary: DiffSummary) {
        self.init()
        modified = summary.modified
        moved = summary.moved
        missing = summary.leftOnly
        extra = summary.rightOnly
        total = summary.differences
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(total) differences",
            subtitle: "\(modified) modified, \(moved) moved, \(missing) missing, \(extra) extra"
        )
    }
}

/// Compares two folders without opening a window, for automations such as "tell me when
/// my backup is out of date". Uses the comparison settings and remembered results.
struct CountDifferencesIntent: AppIntent {
    static let title: LocalizedStringResource = "Count Differences"
    static let description = IntentDescription("Compares two folders and returns how many files are modified, moved, missing from the right folder and extra in it.")

    @Parameter(title: "Left Folder", description: "The reference folder.", supportedContentTypes: [.folder])
    var left: IntentFile

    @Parameter(title: "Right Folder", description: "The folder checked against the left one.", supportedContentTypes: [.folder])
    var right: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Count differences between \(\.$left) and \(\.$right)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<FolderDifferences> & ProvidesDialog {
        try await requireSubscription()
        guard let leftURL = left.fileURL, let rightURL = right.fileURL else { throw PathDiffIntentError.noAccess }
        let summary = try await Self.count(left: leftURL, right: rightURL, settings: AppSettings.shared)
        let result = FolderDifferences(summary)
        return .result(value: result, dialog: "\(result.total) differences: \(result.modified) modified, \(result.moved) moved, \(result.missing) missing, \(result.extra) extra.")
    }

    @MainActor
    static func count(left: URL, right: URL, settings: AppSettings) async throws -> DiffSummary {
        let accesses = [SecurityScopedAccess(url: left), SecurityScopedAccess(url: right)]
        let configuration = settings.scanConfiguration
        let scanner = FolderScanner()
        let outcome = try await scanner.scan(leftRoot: left, rightRoot: right, rules: configuration.rules, options: configuration.options)
        var summary = DiffSummary(nodes: outcome.nodes)
        if settings.detectsMoves {
            let moves = try await scanner.detectMoves(in: outcome.nodes, method: configuration.options.comparisonMethod)
            summary.apply(moves, in: outcome.nodes)
        }
        withExtendedLifetime(accesses) {}
        return summary
    }
}

struct PathDiffShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CountDifferencesIntent(),
            phrases: ["Count differences with \(.applicationName)"],
            shortTitle: "Count Differences",
            systemImageName: "number.circle"
        )
        AppShortcut(
            intent: CompareFoldersIntent(),
            phrases: ["Compare folders with \(.applicationName)"],
            shortTitle: "Compare Folders",
            systemImageName: "rectangle.split.2x1"
        )
    }
}

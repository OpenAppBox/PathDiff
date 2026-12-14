//
//  FileComparison.swift
//  PathDiff
//

import Foundation

/// What a window compares.
nonisolated enum ComparisonKind: String, Codable, Sendable, Hashable {
    case folders
    case files
}

nonisolated enum FilePairError: LocalizedError {
    case unreadable(String)
    case isFolder(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let name): String(localized: "“\(name)” can’t be read. It may have been moved or deleted.")
        case .isFolder(let name): String(localized: "“\(name)” is a folder. Choose two files, or compare two folders instead.")
        }
    }
}

/// The tree of a two-file comparison: one node holding both files, so the diff, editing,
/// block copy, history and undo of folder comparisons work unchanged.
nonisolated enum FilePairScanner {
    /// The node's path is the left file's name; each side's URL is its own file, so the
    /// right file may have another name.
    @concurrent
    static func node(left: URL, right: URL, options: DiffOptions) async throws -> DiffNode {
        guard let leftMetadata = ScanEngine.readMetadata(at: left) else { throw FilePairError.unreadable(left.lastPathComponent) }
        guard let rightMetadata = ScanEngine.readMetadata(at: right) else { throw FilePairError.unreadable(right.lastPathComponent) }
        if leftMetadata.kind == .directory { throw FilePairError.isFolder(left.lastPathComponent) }
        if rightMetadata.kind == .directory { throw FilePairError.isFolder(right.lastPathComponent) }
        // Always by contents: a quick comparison by size and date says little about one pair.
        let isEqual = FileComparator.areEqual(
            left: left, right: right,
            leftMetadata: leftMetadata, rightMetadata: rightMetadata,
            options: options, buffers: FileComparator.Buffers()
        )
        return DiffNode(
            name: left.lastPathComponent,
            relativePath: left.lastPathComponent,
            leftURL: left,
            rightURL: right,
            leftMetadata: leftMetadata,
            rightMetadata: rightMetadata,
            status: isEqual == true ? .identical : .modified,
            children: nil
        )
    }

    /// Whether a URL is a file (not a folder), without following a link.
    static func isFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]) else { return false }
        return values.isDirectory != true
    }
}

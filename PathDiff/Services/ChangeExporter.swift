//
//  ChangeExporter.swift
//  PathDiff
//

import Foundation

/// What to put in an export of changed files.
nonisolated struct ExportOptions: Hashable, Sendable {
    /// The side files are taken from.
    var side = Side.left
    /// Files present on both sides with different contents.
    var includeModified = true
    /// Moved files, at their path on `side`.
    var includeMoved = true
    /// Items only on `side`.
    var includeOneSided = true
    var asZip = false

    var includesAnything: Bool { includeModified || includeMoved || includeOneSided }

    func includes(_ kind: ChangeKind) -> Bool {
        switch kind {
        case .modified: includeModified
        case .moved: includeMoved
        case .leftOnly: includeOneSided && side == .left
        case .rightOnly: includeOneSided && side == .right
        }
    }
}

/// The items an export copies, by path relative to the export folder.
nonisolated struct ExportPlan: Sendable, Equatable {
    enum Item: Sendable, Equatable {
        case directory(path: String)
        case file(source: URL, path: String, size: Int64)
        case symlink(source: URL, path: String)

        var path: String {
            switch self {
            case .directory(let path), .file(_, let path, _), .symlink(_, let path): path
            }
        }
    }

    var items: [Item] = []
    var fileCount = 0
    var totalBytes: Int64 = 0
    /// The top-level changed paths exported, for `CHANGES.md`.
    var exportedPaths: [String] = []

    var isEmpty: Bool { fileCount == 0 && items.isEmpty }
}

/// Copies the changed items of one side into a new folder (or zip), keeping their paths.
/// Nothing in the compared folders changes.
nonisolated enum ChangeExporter {
    static let notesFileName = "CHANGES.md"

    /// Plans an export of `nodes` (every top-level node for a full export). `kind` says how a
    /// node differs, as the Changes list shows it (moves need the window's move matches).
    static func plan(
        for nodes: [DiffNode],
        options: ExportOptions,
        kind: (DiffNode) -> ChangeKind?
    ) -> ExportPlan {
        var plan = ExportPlan()
        var createdFolders: Set<String> = []
        let paths = Set(nodes.map(\.relativePath))
        let topLevel = nodes
            .filter { node in !DiffTree.ancestorPaths(of: node.relativePath).contains(where: paths.contains) }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        for node in topLevel {
            visit(node, options: options, kind: kind, plan: &plan, createdFolders: &createdFolders)
        }
        return plan
    }

    private static func visit(
        _ node: DiffNode,
        options: ExportOptions,
        kind: (DiffNode) -> ChangeKind?,
        plan: inout ExportPlan,
        createdFolders: inout Set<String>
    ) {
        guard node.status != .identical, node.status != .ignored else { return }
        guard let metadata = node.metadata(on: options.side) else { return }
        if let kind = kind(node) {
            guard options.includes(kind) else { return }
            plan.exportedPaths.append(node.relativePath)
            addParents(of: node.relativePath, plan: &plan, createdFolders: &createdFolders)
            addSubtree(node, side: options.side, metadata: metadata, plan: &plan, createdFolders: &createdFolders)
        } else if metadata.kind == .directory {
            // A folder on both sides: only what differs inside it.
            for child in node.children ?? [] {
                visit(child, options: options, kind: kind, plan: &plan, createdFolders: &createdFolders)
            }
        }
    }

    private static func addParents(of path: String, plan: inout ExportPlan, createdFolders: inout Set<String>) {
        for ancestor in DiffTree.ancestorPaths(of: path) where !createdFolders.contains(ancestor) {
            createdFolders.insert(ancestor)
            plan.items.append(.directory(path: ancestor))
        }
    }

    /// The item and, for a folder, everything inside it that exists on `side`.
    private static func addSubtree(
        _ node: DiffNode,
        side: Side,
        metadata: ItemMetadata,
        plan: inout ExportPlan,
        createdFolders: inout Set<String>
    ) {
        guard let source = node.url(on: side) else { return }
        switch metadata.kind {
        case .directory:
            if createdFolders.insert(node.relativePath).inserted {
                plan.items.append(.directory(path: node.relativePath))
            }
            for child in node.children ?? [] where child.status != .ignored {
                guard let childMetadata = child.metadata(on: side) else { continue }
                addSubtree(child, side: side, metadata: childMetadata, plan: &plan, createdFolders: &createdFolders)
            }
        case .file:
            plan.items.append(.file(source: source, path: node.relativePath, size: metadata.size))
            plan.fileCount += 1
            plan.totalBytes += metadata.size
        case .symlink:
            plan.items.append(.symlink(source: source, path: node.relativePath))
            plan.fileCount += 1
        }
    }

    /// Copies the plan into `folder`, which must not exist yet, and writes `notes` as
    /// `CHANGES.md` (renamed if the export itself has a file of that name at the top).
    @concurrent
    static func export(_ plan: ExportPlan, to folder: URL, notes: String) async throws {
        let fileManager = FileManager()
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            for item in plan.items {
                try Task.checkCancellation()
                let destination = folder.appending(path: item.path)
                switch item {
                case .directory:
                    try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
                case .file(let source, _, _), .symlink(let source, _):
                    // `copyItem` clones on APFS and copies a link as a link.
                    try fileManager.copyItem(at: source, to: destination)
                }
            }
            let topLevelNames = Set(plan.items.map { $0.path.split(separator: "/").first.map(String.init) ?? $0.path })
            var notesName = notesFileName
            var number = 2
            while topLevelNames.contains(notesName) {
                notesName = "CHANGES \(number).md"
                number += 1
            }
            try Data(notes.utf8).write(to: folder.appending(path: notesName))
        } catch {
            try? fileManager.removeItem(at: folder)
            throw error
        }
    }

    /// Exports into a temporary folder named `name`, zips it to `zipURL`, and removes the
    /// temporary folder. The archive opens in Archive Utility with that folder inside.
    @concurrent
    static func exportZip(_ plan: ExportPlan, named name: String, to zipURL: URL, notes: String) async throws {
        let fileManager = FileManager()
        let staging = fileManager.temporaryDirectory.appending(path: "PathDiff-Export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }
        let folder = staging.appending(path: name, directoryHint: .isDirectory)
        try await export(plan, to: folder, notes: notes)
        try zip(folder, to: zipURL)
    }

    /// Zips a folder with the system's own archiver (`NSFileCoordinator`'s for-uploading read).
    static func zip(_ folder: URL, to zipURL: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { archive in
            do {
                let fileManager = FileManager()
                // The save panel already asked before replacing an existing file.
                if fileManager.fileExists(atPath: zipURL.path(percentEncoded: false)) {
                    try fileManager.removeItem(at: zipURL)
                }
                try fileManager.copyItem(at: archive, to: zipURL)
            } catch {
                copyError = error
            }
        }
        if let error = coordinationError ?? copyError { throw error }
    }

    /// The report's items that the export contains.
    static func notesItems(_ items: [ReportItem], options: ExportOptions, exportedPaths: [String]) -> [ReportItem] {
        let exported = Set(exportedPaths)
        return items.filter { item in
            guard options.includes(item.kind) else { return false }
            let path = item.kind == .moved && options.side == .right ? (item.counterpartPath ?? item.path) : item.path
            return exported.contains(path) || DiffTree.ancestorPaths(of: path).contains(where: exported.contains)
        }
    }
}

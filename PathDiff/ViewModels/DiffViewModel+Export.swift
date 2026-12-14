//
//  DiffViewModel+Export.swift
//  PathDiff
//

import AppKit
import Foundation
import UniformTypeIdentifiers

/// The Export Changed Files sheet.
struct ExportSession: Equatable {
    var options = ExportOptions()
    /// `nil` exports every change; otherwise the selected items.
    var scopeIDs: Set<String>?
    var isExporting = false
}

/// Export Changed Files: copies the changed items of one side to a new folder or zip.
extension DiffViewModel {
    var canExportChanges: Bool {
        hasScanned && !isScanning && summary.differences > 0 && !isFileComparison
    }

    func beginExport(ids: Set<String>? = nil) {
        guard canExportChanges else { return }
        var session = ExportSession(scopeIDs: ids.flatMap { $0.isEmpty ? nil : $0 })
        session.options = lastExportOptions
        exportSession = session
    }

    func cancelExport() {
        guard exportSession?.isExporting != true else { return }
        exportSession = nil
    }

    /// The plan for the sheet's current choices.
    func exportPlan(_ options: ExportOptions, scopeIDs: Set<String>?) -> ExportPlan {
        let nodes: [DiffNode] = if let scopeIDs {
            scopeIDs.compactMap { DiffTree.node(at: $0, in: rootNodes) }
        } else {
            rootNodes
        }
        return ChangeExporter.plan(for: nodes, options: options) { [self] node in changeKind(of: node) }
    }

    /// Asks where to save, then exports.
    func runExport() async {
        guard var session = exportSession, session.options.includesAnything else { return }
        let options = session.options
        let plan = exportPlan(options, scopeIDs: session.scopeIDs)
        guard !plan.isEmpty else { return }
        lastExportOptions = options

        let baseName = String(localized: "Changes in \(sideName(options.side))", comment: "Default name of an exported folder or zip of changed files; the argument is a folder name")
            .replacingOccurrences(of: "/", with: "-")
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Changed Files")
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = options.asZip ? baseName + ".zip" : baseName
        if options.asZip { panel.allowedContentTypes = [.zip] }
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return }

        session.isExporting = true
        exportSession = session
        let notes = exportNotes(for: plan, options: options)
        do {
            if options.asZip {
                try await ChangeExporter.exportZip(plan, named: url.deletingPathExtension().lastPathComponent, to: url, notes: notes)
            } else {
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                    // The save panel already asked before replacing it.
                    if let error = await fileService.moveToTrash([url]).error { throw error }
                }
                try await ChangeExporter.export(plan, to: url, notes: notes)
            }
            exportSession = nil
            FinderActions.reveal(url)
        } catch {
            exportSession?.isExporting = false
            alert = AlertMessage(title: String(localized: "Couldn’t Export Changed Files"), message: error.localizedDescription)
        }
    }

    private func exportNotes(for plan: ExportPlan, options: ExportOptions) -> String {
        var data = reportData()
        let items = ChangeExporter.notesItems(data.items, options: options, exportedPaths: plan.exportedPaths)
        let root = (options.side == .left ? leftFolderURL : rightFolderURL)?.path(percentEncoded: false) ?? ""
        data = ReportData(
            leftRoot: data.leftRoot,
            rightRoot: data.rightRoot,
            generated: data.generated,
            summary: data.summary,
            options: data.options,
            respectsGitIgnore: data.respectsGitIgnore,
            items: items,
            heading: "Exported changes",
            note: "\(plan.fileCount) file\(plan.fileCount == 1 ? "" : "s") from `\(root)`, at their paths in that folder. The summary below counts every difference; the lists show what this export contains."
        )
        return ReportBuilder.render(data, format: .markdown)
    }
}

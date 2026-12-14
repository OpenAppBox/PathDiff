//
//  ExportChangesSheet.swift
//  PathDiff
//

import SwiftUI

/// Export Changed Files: choose the side and what to include, see what that adds up to,
/// then pick a folder or zip name.
struct ExportChangesSheet: View {
    let viewModel: DiffViewModel

    var body: some View {
        if let session = viewModel.exportSession {
            let plan = viewModel.exportPlan(session.options, scopeIDs: session.scopeIDs)
            VStack(alignment: .leading, spacing: 0) {
                header(session)
                Form {
                    choices(session)
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                Text(summary(plan, session: session))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                Divider()
                footer(session, plan: plan)
            }
            .frame(width: 520)
        }
    }

    private func header(_ session: ExportSession) -> some View {
        HStack(spacing: 14) {
            IconTile(systemName: "square.and.arrow.up.on.square", color: .accentColor, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Export Changed Files").font(.title3.weight(.semibold))
                Text(session.scopeIDs == nil
                    ? String(localized: "Copies what differs from one side into a new folder or zip, at the same paths. The compared folders aren’t changed.")
                    : String(localized: "Copies what differs in the selected items into a new folder or zip, at the same paths. The compared folders aren’t changed."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
    }

    @ViewBuilder
    private func choices(_ session: ExportSession) -> some View {
        let side = session.options.side
        Picker("Take Files From", selection: option(\.side)) {
            Text(verbatim: viewModel.sideName(.left)).tag(Side.left)
            Text(verbatim: viewModel.sideName(.right)).tag(Side.right)
        }
        Section("Include") {
            Toggle("Modified files", isOn: option(\.includeModified))
            Toggle("Moved files", isOn: option(\.includeMoved))
            Toggle("Items only in “\(viewModel.sideName(side))”", isOn: option(\.includeOneSided))
        }
        Picker("Save As", selection: option(\.asZip)) {
            Text("Folder").tag(false)
            Text("Zip Archive").tag(true)
        }
        .pickerStyle(.segmented)
    }

    private func option<Value>(_ keyPath: WritableKeyPath<ExportOptions, Value>) -> Binding<Value> {
        Binding(
            get: { viewModel.exportSession?.options[keyPath: keyPath] ?? ExportOptions()[keyPath: keyPath] },
            set: { viewModel.exportSession?.options[keyPath: keyPath] = $0 }
        )
    }

    private func summary(_ plan: ExportPlan, session: ExportSession) -> String {
        guard session.options.includesAnything else {
            return String(localized: "Choose at least one kind of change to export.")
        }
        guard plan.fileCount > 0 else {
            return String(localized: "Nothing to export: no files of the chosen kinds differ on this side.")
        }
        let size = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
        return String(localized: "\(plan.fileCount) files (\(size)), plus CHANGES.md listing what’s included.", comment: "Export sheet summary; arguments are a file count and a size")
    }

    private func footer(_ session: ExportSession, plan: ExportPlan) -> some View {
        HStack {
            if session.isExporting {
                ProgressView().controlSize(.small)
                Text("Exporting…").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel", role: .cancel) { viewModel.cancelExport() }
                .keyboardShortcut(.cancelAction)
                .disabled(session.isExporting)
            Button("Export…") { Task { await viewModel.runExport() } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.isExporting || plan.fileCount == 0 || !session.options.includesAnything)
        }
        .padding(16)
    }
}

//
//  SavedComparisonSheet.swift
//  PathDiff
//

import SwiftUI

/// Names a saved comparison and sets what it does differently from the app's settings.
struct SavedComparisonSheet: View {
    let viewModel: DiffViewModel
    @State private var draft: RecentComparison
    @Environment(AppSettings.self) private var settings

    init(viewModel: DiffViewModel, draft: RecentComparison) {
        self.viewModel = viewModel
        _draft = State(initialValue: draft)
    }

    private var isExisting: Bool {
        settings.savedComparison(withID: draft.id) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                IconTile(systemName: "bookmark", color: .accentColor, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isExisting ? "Edit Saved Comparison" : "Save Comparison").font(.title3.weight(.semibold))
                    Text(verbatim: "\(DisplayFormat.abbreviatedPath(draft.leftPath))  ↔  \(DisplayFormat.abbreviatedPath(draft.rightPath))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)

            Form {
                TextField("Name", text: Binding(get: { draft.name ?? "" }, set: { draft.name = $0 }))
                Section {
                    Picker("Compare files by", selection: overrideBinding(\.comparisonMethod)) {
                        Text("App Setting").tag(ComparisonMethod?.none)
                        ForEach(ComparisonMethod.allCases) { method in
                            Text(method.title).tag(Optional(method))
                        }
                    }
                    Picker("Detect moved files", selection: overrideBinding(\.detectsMoves)) {
                        Text("App Setting").tag(Bool?.none)
                        Text("On").tag(Optional(true))
                        Text("Off").tag(Optional(false))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Also ignore")
                        TextEditor(text: Binding(
                            get: { draft.overrides?.ignorePatternsText ?? "" },
                            set: { text in
                                var overrides = draft.overrides ?? ComparisonOverrides()
                                overrides.ignorePatternsText = text
                                draft.overrides = overrides
                            }
                        ))
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 64)
                        Text("One pattern per line, added to the patterns in Settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Comparison")
                }
                if draft.isFiles != true {
                    Section {
                        Picker("Mode", selection: overrideBinding(\.syncMode)) {
                            Text("App Default").tag(BatchSyncMode?.none)
                            ForEach(BatchSyncMode.allCases) { mode in
                                Text(mode.title).tag(Optional(mode))
                            }
                        }
                        Picker("Direction", selection: overrideBinding(\.syncDirection)) {
                            Text("App Default").tag(SyncDirection?.none)
                            Text(verbatim: "\(draft.leftName) → \(draft.rightName)").tag(Optional(SyncDirection.leftToRight))
                            Text(verbatim: "\(draft.rightName) → \(draft.leftName)").tag(Optional(SyncDirection.rightToLeft))
                        }
                        Picker("Extra items", selection: overrideBinding(\.deleteExtras)) {
                            Text("App Default").tag(Bool?.none)
                            Text("Leave Them").tag(Optional(false))
                            Text("Move to Trash").tag(Optional(true))
                        }
                        Picker("Newer files on the destination", selection: overrideBinding(\.keepNewerFiles)) {
                            Text("App Default").tag(Bool?.none)
                            Text("Don’t Replace").tag(Optional(true))
                            Text("Replace").tag(Optional(false))
                        }
                    } header: {
                        Text("Sync Starts With")
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if isExisting {
                    Button("Remove", role: .destructive) {
                        settings.removeSavedComparison(draft)
                        viewModel.savedComparisonDraft = nil
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { viewModel.savedComparisonDraft = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { viewModel.commitSavedComparison(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled((draft.name ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 540, height: draft.isFiles == true ? 470 : 660)
    }

    private func overrideBinding<Value>(_ keyPath: WritableKeyPath<ComparisonOverrides, Value>) -> Binding<Value> {
        Binding(
            get: { (draft.overrides ?? ComparisonOverrides())[keyPath: keyPath] },
            set: { value in
                var overrides = draft.overrides ?? ComparisonOverrides()
                overrides[keyPath: keyPath] = value
                draft.overrides = overrides
            }
        )
    }
}

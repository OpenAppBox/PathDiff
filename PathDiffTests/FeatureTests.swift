//
//  FeatureTests.swift
//  PathDiffTests
//
//  Find and copying lines, exporting changed files, size and date filters and sorting,
//  comparing two files, opening from the Finder and Shortcuts, and saved comparisons.
//

import Foundation
import Testing

@Suite("New features", .serialized)
@MainActor
struct FeatureTests {
    // MARK: Helpers

    private func testSettings() -> AppSettings {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "PathDiffTests-\(UUID().uuidString)")!)
        settings.watchForChanges = false
        return settings
    }

    private func makeModel(settings: AppSettings? = nil, history: SyncHistory? = nil) -> DiffViewModel {
        let viewModel = DiffViewModel(settings: settings ?? testSettings(), scanner: FolderScanner(cacheDirectory: nil), history: history ?? SyncHistory(store: nil))
        viewModel.writeAccess = { true }
        return viewModel
    }

    private func makeWindow(_ fixture: FolderFixture, settings: AppSettings? = nil, history: SyncHistory? = nil) async throws -> DiffViewModel {
        let viewModel = makeModel(settings: settings, history: history)
        viewModel.setFolder(fixture.left, for: .left)
        viewModel.setFolder(fixture.right, for: .right)
        try await waitForScan(viewModel)
        return viewModel
    }

    private func waitForScan(_ viewModel: DiffViewModel) async throws {
        try await waitUntil("scan") { viewModel.hasScanned && !viewModel.isScanning && !viewModel.isDetectingMoves }
    }

    private func diff(_ left: String, _ right: String) throws -> TextDiff {
        DiffEngine.makeTextDiff(
            left: try #require(TextDocument.decode(Data(left.utf8))),
            right: try #require(TextDocument.decode(Data(right.utf8))),
            options: DiffOptions()
        )
    }

    private func paths(_ viewModel: DiffViewModel) -> [String] {
        viewModel.changeSections.flatMap(\.rows).map(\.node.relativePath)
    }

    private func setModified(_ url: URL, daysAgo: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -daysAgo * 86_400)], ofItemAtPath: url.path(percentEncoded: false))
    }

    // MARK: Find

    @Test func findCountsMatchesInBothLayouts() throws {
        let diff = try diff("same foo\nfoo one\nfoo two\n", "same foo\nfoo ONE\nfoo TWO\n")
        var options = FindOptions(query: "foo")

        let sideBySide = DiffFinder.matches(in: diff, options: options, unified: false)
        // The unchanged line counts on both sides side by side, once in the unified layout.
        #expect(sideBySide.count == 6)
        #expect(sideBySide.map(\.side) == [.left, .right, .left, .right, .left, .right])
        let unified = DiffFinder.matches(in: diff, options: options, unified: true)
        #expect(unified.count == 5)
        // Unified lists a change's removed lines before its added lines.
        #expect(unified.dropFirst().map(\.side) == [.left, .left, .right, .right])
        #expect(unified.dropFirst().map(\.row) == [1, 2, 1, 2])

        options.scope = .right
        #expect(DiffFinder.matches(in: diff, options: options, unified: false).allSatisfy { $0.side == .right })
        options.query = "one"
        options.scope = .both
        #expect(DiffFinder.matches(in: diff, options: options, unified: false).count == 2)
        options.matchCase = true
        #expect(DiffFinder.matches(in: diff, options: options, unified: false).count == 1)
    }

    @Test func findWholeWordsAndCharacterOffsets() {
        #expect(DiffFinder.characterRanges(of: "foo", in: "foo foobar _foo foo.", options: [], wholeWord: true) == [0..<3, 16..<19])
        #expect(DiffFinder.characterRanges(of: "foo", in: "foo foobar _foo foo.", options: [], wholeWord: false).count == 4)
        // Offsets count Characters, like word highlights: an emoji with a skin tone is one.
        #expect(DiffFinder.characterRanges(of: "foo", in: "👍🏽 foo", options: [], wholeWord: false) == [2..<5])
        #expect(DiffFinder.characterRanges(of: "É", in: "école É", options: [.caseInsensitive], wholeWord: false) == [0..<1, 6..<7])
        #expect(DiffFinder.characterRanges(of: "É", in: "école É", options: [], wholeWord: false) == [6..<7])
        #expect(DiffFinder.characterRanges(of: "aa", in: "aaaa", options: [], wholeWord: false) == [0..<2, 2..<4])
    }

    @Test func findUnfoldsMatchesAndWraps() async throws {
        let fixture = try FolderFixture()
        var lines = (1...60).map { "line \($0)" }
        lines[30] = "the needle"
        try fixture.write(.left, "a.txt", lines.joined(separator: "\n") + "\n")
        lines[0] = "changed first"
        lines[59] = "changed last"
        try fixture.write(.right, "a.txt", lines.joined(separator: "\n") + "\n")
        let settings = testSettings()
        settings.collapseUnchanged = true
        settings.contextLines = 2
        let viewModel = try await makeWindow(fixture, settings: settings)
        viewModel.select(nodeID: "a.txt")
        try await waitUntil("diff") { viewModel.textDiff != nil }
        let row = try #require(viewModel.textDiff?.lines.firstIndex { $0.leftContent == "the needle" })
        func isFolded() -> Bool {
            viewModel.displayItems.contains { item in
                if case .fold(let range) = item { return range.contains(row) }
                return false
            }
        }
        #expect(isFolded())

        viewModel.showFind()
        viewModel.updateFind { $0.query = "NEEDLE" }
        try await waitUntil("matches") { viewModel.find.matches.count == 2 && !viewModel.find.isSearching }
        #expect(viewModel.findStatus == "1 of 2")
        #expect(!isFolded(), "moving to a match opens its fold")
        #expect(viewModel.findHighlights(forRow: row).left == [4..<10])
        #expect(viewModel.findHighlights(forRow: row).current?.side == .left)

        viewModel.findNext()
        #expect(viewModel.find.current == 1)
        viewModel.findNext()
        #expect(viewModel.find.current == 0, "wraps around")
        viewModel.findPrevious()
        #expect(viewModel.find.current == 1)

        viewModel.hideFind()
        #expect(viewModel.findHighlights(forRow: row) == .none)
        #expect(viewModel.find.options.query == "NEEDLE", "the search text is kept for next time")
    }

    // MARK: Copying lines

    @Test func copiesSelectedLinesFromOneSide() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "a.txt", "a\r\nb\r\nc\r\n")
        try fixture.write(.right, "a.txt", "a\r\nB\r\nc\r\n")
        let viewModel = try await makeWindow(fixture)
        viewModel.select(nodeID: "a.txt")
        try await waitUntil("diff") { viewModel.textDiff != nil }

        viewModel.clickLineNumber(row: 0, side: .left, extending: false, toggling: false)
        viewModel.clickLineNumber(row: 2, side: .left, extending: true, toggling: false)
        #expect(viewModel.selectedLinesText == "a\nb\nc\n", "lines end with a plain line break")
        viewModel.clickLineNumber(row: 1, side: .left, extending: false, toggling: true)
        #expect(viewModel.selectedLinesText == "a\nc\n")
        viewModel.clickLineNumber(row: 1, side: .right, extending: false, toggling: false)
        #expect(viewModel.lineSelection?.side == .right)
        #expect(viewModel.selectedLinesText == "B\n")

        viewModel.clearSelection()
        #expect(viewModel.lineSelection == nil)
    }

    // MARK: Export changed files

    private func exportFixture() throws -> FolderFixture {
        let fixture = try FolderFixture()
        try fixture.writeBoth("same.txt", "same\n")
        try fixture.write(.left, "mod.txt", "left version\n")
        try fixture.write(.right, "mod.txt", "right version\n")
        try fixture.write(.left, "gone/deep/file.txt", "only left\n")
        try fixture.write(.right, "new.txt", "only right\n")
        try fixture.write(.left, "debug.log", "ignored\n")
        try fixture.write(.left, "old/photo.bin", String(repeating: "moved contents ", count: 50))
        try fixture.write(.right, "renamed/photo.bin", String(repeating: "moved contents ", count: 50))
        return fixture
    }

    private func exportSettings() -> AppSettings {
        let settings = testSettings()
        settings.ignorePatterns += ["*.log"]
        settings.detectsMoves = true
        return settings
    }

    private func filePaths(_ plan: ExportPlan) -> Set<String> {
        Set(plan.items.compactMap { item in
            if case .file(_, let path, _) = item { return path }
            return nil
        })
    }

    @Test func exportPlansOnlyWhatDiffers() async throws {
        let fixture = try exportFixture()
        let viewModel = try await makeWindow(fixture, settings: exportSettings())
        try #require(viewModel.moves.fileMoveCount == 1)

        let left = viewModel.exportPlan(ExportOptions(side: .left), scopeIDs: nil)
        #expect(filePaths(left) == ["mod.txt", "gone/deep/file.txt", "old/photo.bin"])
        #expect(left.items.first { $0.path == "gone" } != nil, "parent folders are created")
        let right = viewModel.exportPlan(ExportOptions(side: .right), scopeIDs: nil)
        #expect(filePaths(right) == ["mod.txt", "new.txt", "renamed/photo.bin"])

        var options = ExportOptions(side: .left)
        options.includeMoved = false
        options.includeOneSided = false
        #expect(filePaths(viewModel.exportPlan(options, scopeIDs: nil)) == ["mod.txt"])
        #expect(filePaths(viewModel.exportPlan(ExportOptions(side: .left), scopeIDs: ["gone"])) == ["gone/deep/file.txt"])
        #expect(viewModel.exportPlan(ExportOptions(side: .left), scopeIDs: ["same.txt"]).isEmpty)
    }

    @Test func exportWritesFilesAtTheirPathsWithNotes() async throws {
        let fixture = try exportFixture()
        let viewModel = try await makeWindow(fixture, settings: exportSettings())
        let options = ExportOptions(side: .left)
        let plan = viewModel.exportPlan(options, scopeIDs: nil)
        let notesItems = ChangeExporter.notesItems(viewModel.reportData().items, options: options, exportedPaths: plan.exportedPaths)
        // The only file in "old" moved, so the folder counts as moved.
        #expect(Set(notesItems.map(\.path)) == ["mod.txt", "gone", "old"])

        let folder = fixture.root.appending(path: "export", directoryHint: .isDirectory)
        try await ChangeExporter.export(plan, to: folder, notes: "# Notes\n")
        #expect(try String(contentsOf: folder.appending(path: "mod.txt"), encoding: .utf8) == "left version\n")
        #expect(try String(contentsOf: folder.appending(path: "gone/deep/file.txt"), encoding: .utf8) == "only left\n")
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "old/photo.bin").path(percentEncoded: false)))
        #expect(try String(contentsOf: folder.appending(path: ChangeExporter.notesFileName), encoding: .utf8) == "# Notes\n")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "same.txt").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "debug.log").path(percentEncoded: false)))
        // The compared folders are unchanged.
        #expect(try fixture.read(.right, "mod.txt") == "right version\n")

        await #expect(throws: (any Error).self, "an existing folder is never written into") {
            try await ChangeExporter.export(plan, to: folder, notes: "")
        }
    }

    @Test func exportZipOpensWithTheFolderInside() async throws {
        let fixture = try exportFixture()
        let viewModel = try await makeWindow(fixture, settings: exportSettings())
        let plan = viewModel.exportPlan(ExportOptions(side: .right), scopeIDs: nil)
        let zip = fixture.root.appending(path: "Changes.zip")
        try await ChangeExporter.exportZip(plan, named: "Changes", to: zip, notes: "notes\n")

        let unpacked = fixture.root.appending(path: "unpacked", directoryHint: .isDirectory)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path(percentEncoded: false), unpacked.path(percentEncoded: false)]
        try ditto.run()
        ditto.waitUntilExit()
        #expect(ditto.terminationStatus == 0)
        #expect(try String(contentsOf: unpacked.appending(path: "Changes/mod.txt"), encoding: .utf8) == "right version\n")
        #expect(try String(contentsOf: unpacked.appending(path: "Changes/new.txt"), encoding: .utf8) == "only right\n")
        #expect(FileManager.default.fileExists(atPath: unpacked.appending(path: "Changes/CHANGES.md").path(percentEncoded: false)))
    }

    @Test func markdownReportTakesAHeadingAndNote() {
        let data = ReportData(
            leftRoot: "/a", rightRoot: "/b", generated: .now, summary: DiffSummary(), options: DiffOptions(),
            respectsGitIgnore: false, items: [], heading: "Exported changes", note: "3 files from `/a`."
        )
        let text = ReportBuilder.render(data, format: .markdown)
        #expect(text.hasPrefix("# Exported changes\n\n3 files from `/a`.\n"))
    }

    // MARK: Size and date filters, sorting

    @Test func sizeAndDateFiltersCombineWithSearchAndOpenFolders() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "big.bin", String(repeating: "a", count: 2_000_000))
        try fixture.write(.right, "big.bin", String(repeating: "b", count: 2_000_000))
        try fixture.write(.left, "small.txt", "1\n")
        try fixture.write(.right, "small.txt", "2\n")
        try fixture.write(.left, "onlyLeft/huge.bin", String(repeating: "c", count: 1_500_000))
        try fixture.write(.left, "onlyLeft/tiny.txt", "t\n")
        let viewModel = try await makeWindow(fixture)
        #expect(Set(paths(viewModel)) == ["big.bin", "small.txt", "onlyLeft"])

        viewModel.attributeFilter.size = .over1MB
        #expect(Set(paths(viewModel)) == ["big.bin", "onlyLeft/huge.bin"], "one-sided folders open up to show matching files")
        #expect(viewModel.sidebarRows.contains { $0.node.relativePath == "onlyLeft/huge.bin" })
        #expect(!viewModel.sidebarRows.contains { $0.node.relativePath == "small.txt" })

        viewModel.searchText = "huge"
        try await waitUntil("search") { paths(viewModel) == ["onlyLeft/huge.bin"] }
        viewModel.searchText = ""
        try await waitUntil("search cleared") { paths(viewModel).count == 2 }

        try setModified(fixture.url(.left, "big.bin"), daysAgo: 40)
        try setModified(fixture.url(.right, "big.bin"), daysAgo: 40)
        viewModel.rescan()
        try await waitForScan(viewModel)
        viewModel.attributeFilter.date = .last30Days
        #expect(paths(viewModel) == ["onlyLeft/huge.bin"])
        viewModel.attributeFilter.size = .over1GB
        #expect(paths(viewModel).isEmpty)
        #expect(viewModel.isFileFilterActive)

        viewModel.resetFilters()
        #expect(!viewModel.isFileFilterActive)
        #expect(paths(viewModel).count == 3)
        // Reports ignore the filters.
        viewModel.attributeFilter.size = .over1GB
        #expect(viewModel.reportData().items.count == 3)
    }

    @Test func dateFilterPeriods() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Istanbul"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 15)))
        let today = try #require(DateFilter.today.interval(now: now, calendar: calendar))
        #expect(today.start == calendar.startOfDay(for: now))
        let week = try #require(DateFilter.last7Days.interval(now: now, calendar: calendar))
        #expect(week.start == calendar.date(from: DateComponents(year: 2026, month: 12, day: 7)))
        let from = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 18)))
        let to = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 9)))
        let custom = try #require(DateFilter.custom(from: from, to: to).interval(now: now, calendar: calendar))
        #expect(custom.start == calendar.date(from: DateComponents(year: 2026, month: 3, day: 1)), "either order works")
        #expect(custom.end == calendar.date(from: DateComponents(year: 2026, month: 3, day: 10)), "the last day is included")
        #expect(DateFilter.any.interval(now: now, calendar: calendar) == nil)
    }

    @Test func changesSortBySizeAndDateInsideEachSection() async throws {
        let fixture = try FolderFixture()
        for (name, size, days) in [("a.txt", 10, 3.0), ("b.txt", 3000, 9.0), ("c.txt", 500, 1.0)] {
            try setModified(try fixture.write(.left, name, String(repeating: "l", count: size)), daysAgo: days)
            try setModified(try fixture.write(.right, name, String(repeating: "r", count: size)), daysAgo: days)
        }
        try fixture.write(.right, "z-extra.txt", "x\n")
        let settings = testSettings()
        let viewModel = try await makeWindow(fixture, settings: settings)
        let modified = { viewModel.changeSections.first { $0.kind == .modified }?.rows.map(\.node.name) ?? [] }
        #expect(modified() == ["a.txt", "b.txt", "c.txt"])
        viewModel.changeSort = .size
        #expect(modified() == ["b.txt", "c.txt", "a.txt"])
        viewModel.changeSort = .date
        #expect(modified() == ["c.txt", "a.txt", "b.txt"])
        #expect(viewModel.changeSections.map(\.kind) == [.modified, .rightOnly], "sections stay in their order")
        #expect(settings.changeSort == .date, "the order is remembered")
        #expect(viewModel.reportData().items.prefix(3).map(\.path) == ["a.txt", "b.txt", "c.txt"], "reports keep folder order")
    }

    // MARK: Two files

    @Test func comparesTwoFilesAndCopiesAChangeWithUndo() async throws {
        let fixture = try FolderFixture()
        let left = try fixture.write(.left, "a.txt", "one\ntwo\n")
        let right = try fixture.write(.right, "b.txt", "one\nTWO\n")
        try fixture.write(.right, "neighbour.txt", "not part of it\n")
        let history = SyncHistory(store: nil)
        let viewModel = makeModel(history: history)
        viewModel.openFiles(left: left, right: right)
        try await waitForScan(viewModel)
        try await waitUntil("diff") { viewModel.textDiff != nil }

        #expect(viewModel.isFileComparison)
        #expect(viewModel.rootNodes.count == 1)
        #expect(viewModel.summary.modified == 1)
        #expect(viewModel.selectedNode?.id == "a.txt")
        #expect(viewModel.sideName(.left) == "a.txt")
        #expect(viewModel.sideName(.right) == "b.txt")
        #expect(viewModel.leftFolderURL?.path(percentEncoded: false) == fixture.left.path(percentEncoded: false))

        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        viewModel.undoManager = undoManager
        undoManager.beginUndoGrouping()
        viewModel.applyHunk(at: 0, direction: .leftToRight)
        try await waitUntil("copy") { !viewModel.isPerformingFileOperation && (try? fixture.read(.right, "b.txt")) == "one\ntwo\n" }
        undoManager.endUndoGrouping()
        let entry = try #require(history.entries.first)
        #expect(entry.items.map(\.path) == ["b.txt"], "the history names the right file, not the left one")
        let bookmark = try #require(entry.rightBookmark)
        #expect(BookmarkStore.resolve(bookmark)?.lastPathComponent == "b.txt", "history keeps access to the file itself")
        try await waitUntil("rescan") { viewModel.summary.differences == 0 }

        undoManager.undo()
        try await waitUntil("undo") { (try? fixture.read(.right, "b.txt")) == "one\nTWO\n" }
        #expect(try fixture.read(.right, "neighbour.txt") == "not part of it\n")
    }

    @Test func editsTwoFilesAndSwapsSides() async throws {
        let fixture = try FolderFixture()
        let left = try fixture.write(.left, "a.txt", "1\n2\n")
        let right = try fixture.write(.right, "b.txt", "1\n3\n")
        let viewModel = makeModel()
        viewModel.openFiles(left: left, right: right)
        try await waitForScan(viewModel)
        try await waitUntil("diff") { viewModel.textDiff != nil }

        viewModel.beginEditing()
        viewModel.updateEditedText("1\n2\n", side: .right)
        viewModel.saveEdits()
        try await waitUntil("save") { viewModel.editSession?.isDirty == false && !viewModel.isPerformingFileOperation }
        #expect(try fixture.read(.right, "b.txt") == "1\n2\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.right.path(percentEncoded: false)) == ["b.txt"], "no temporary file is left")
        viewModel.toggleEditing()
        try await waitUntil("identical") { viewModel.summary.differences == 0 && !viewModel.isScanning }

        viewModel.swapFolders()
        try await waitForScan(viewModel)
        try await waitUntil("swapped") { viewModel.selectedNode?.id == "b.txt" }
        #expect(viewModel.leftFileURL?.lastPathComponent == "b.txt")
        #expect(viewModel.rootNodes.first?.status == .identical)

        // Choosing a folder goes back to comparing folders.
        viewModel.setFolder(fixture.left, for: .left)
        #expect(!viewModel.isFileComparison)
        #expect(viewModel.rightFolderURL == nil)
        #expect(viewModel.leftFileURL == nil)
    }

    @Test func refusesTheSameFileOrAFolder() async throws {
        let fixture = try FolderFixture()
        let file = try fixture.write(.left, "a.txt", "x\n")
        let viewModel = makeModel()
        viewModel.openFiles(left: file, right: file)
        #expect(viewModel.alert != nil)
        #expect(!viewModel.isFileComparison)

        viewModel.alert = nil
        viewModel.openFiles(left: file, right: fixture.right)
        try await waitUntil("error") { viewModel.alert != nil && !viewModel.isScanning }
    }

    @Test func twoFileWindowsFollowChangesOnDisk() async throws {
        let fixture = try FolderFixture()
        let left = try fixture.write(.left, "a.txt", "same\n")
        let right = try fixture.write(.right, "b.txt", "same\n")
        let settings = testSettings()
        settings.watchForChanges = true
        let viewModel = makeModel(settings: settings)
        viewModel.openFiles(left: left, right: right)
        try await waitForScan(viewModel)
        #expect(viewModel.summary.differences == 0)
        try await Task.sleep(for: .milliseconds(300))
        try fixture.write(.right, "b.txt", "changed\n")
        try await waitUntil("event", timeout: .seconds(15)) { viewModel.summary.modified == 1 }
    }

    @Test func requestsKeepTheirKindAndOldOnesOpenFolders() throws {
        let old = try JSONSerialization.data(withJSONObject: ["leftBookmark": Data([1]).base64EncodedString(), "rightBookmark": Data([2]).base64EncodedString()])
        let decoded = try JSONDecoder().decode(ComparisonRequest.self, from: old)
        #expect(decoded.kind == nil, "window restoration of 1.0 windows still opens folders")
        let files = ComparisonRequest(leftBookmark: Data([1]), rightBookmark: Data([2]), kind: .files)
        #expect(try JSONDecoder().decode(ComparisonRequest.self, from: JSONEncoder().encode(files)) == files)

        let oldRecent = try JSONSerialization.data(withJSONObject: [[
            "id": UUID().uuidString, "leftPath": "/a/x", "rightPath": "/b/y",
            "leftBookmark": Data([1]).base64EncodedString(), "rightBookmark": Data([2]).base64EncodedString(),
            "lastOpened": 0,
        ]])
        let recents = try JSONDecoder().decode([RecentComparison].self, from: oldRecent)
        #expect(recents.first?.isFiles == nil)
        #expect(recents.first?.overrides == nil)
        #expect(recents.first?.title == "x ↔ y")
    }

    // MARK: Open from anywhere

    @Test func externalRequestsForFoldersFilesAndOneItem() async throws {
        let fixture = try FolderFixture()
        let a = try fixture.write(.left, "a.txt", "1\n")
        let b = try fixture.write(.right, "b.txt", "2\n")
        #expect(ExternalOpenRouter.request(for: [fixture.left, fixture.right])?.kind == .folders)
        #expect(ExternalOpenRouter.request(for: [a, b])?.kind == .files)
        #expect(ExternalOpenRouter.request(for: [a, fixture.right]) == nil, "a file and a folder can't be compared")
        let single = try #require(ExternalOpenRouter.request(for: [fixture.left]))
        #expect(single.rightBookmark.isEmpty)

        let viewModel = makeModel()
        viewModel.open(single)
        #expect(viewModel.leftFolderURL?.lastPathComponent == fixture.left.lastPathComponent)
        #expect(viewModel.rightFolderURL == nil)

        viewModel.open(try #require(ExternalOpenRouter.request(for: [a, b])))
        try await waitForScan(viewModel)
        #expect(viewModel.isFileComparison)
        #expect(viewModel.summary.modified == 1)
    }

    @Test func droppingTwoFoldersFillsBothSides() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "x.txt", "1\n")
        let viewModel = makeModel()
        #expect(viewModel.openDropped([fixture.left, fixture.right], on: .right))
        try await waitForScan(viewModel)
        #expect(viewModel.leftFolderURL == fixture.left)
        #expect(viewModel.rightFolderURL == fixture.right)
        #expect(viewModel.summary.leftOnly == 1)
    }

    @Test func countDifferencesShortcutCountsMoves() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "mod.txt", "1\n")
        try fixture.write(.right, "mod.txt", "2\n")
        try fixture.write(.left, "old/file.bin", String(repeating: "same bytes ", count: 40))
        try fixture.write(.right, "new/file.bin", String(repeating: "same bytes ", count: 40))
        try fixture.write(.right, "extra.txt", "e\n")
        let settings = testSettings()
        settings.detectsMoves = true
        let summary = try await CountDifferencesIntent.count(left: fixture.left, right: fixture.right, settings: settings)
        let counts = FolderDifferences(summary)
        #expect(counts.modified == 1)
        #expect(counts.moved == 1)
        #expect(counts.missing == 0)
        #expect(counts.extra == 1)
        #expect(counts.total == 3)
    }

    // MARK: Saved comparisons

    @Test func overridesChangeScanAndSyncSettings() {
        var configuration = testSettings().scanConfiguration
        configuration.options.comparisonMethod = .contents
        let overrides = ComparisonOverrides(extraIgnorePatterns: ["*.tmp", " "], comparisonMethod: .quick, syncDirection: .rightToLeft, deleteExtras: true)
        let applied = overrides.applied(to: configuration)
        #expect(applied.ignorePatterns.suffix(1) == ["*.tmp"])
        #expect(applied.options.comparisonMethod == .quick)
        let sync = overrides.applied(to: BatchSyncOptions())
        #expect(sync.direction == .rightToLeft)
        #expect(sync.deleteExtras)
        #expect(sync.mode == .oneWay, "unset values keep the default")
        #expect(ComparisonOverrides().isEmpty)

        var edited = ComparisonOverrides()
        edited.ignorePatternsText = "build/\n\n  *.o \n"
        #expect(edited.extraIgnorePatterns == ["build/", "*.o"])
    }

    @Test func savedComparisonUsesItsOwnSettings() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "keep.txt", "1\n")
        try fixture.write(.right, "keep.txt", "2\n")
        try fixture.write(.left, "cache.tmp", "t\n")
        let defaults = UserDefaults(suiteName: "PathDiffTests-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        settings.watchForChanges = false
        let viewModel = try await makeWindow(fixture, settings: settings)
        #expect(viewModel.summary.leftOnly == 1)

        viewModel.beginSavingComparison()
        var draft = try #require(viewModel.savedComparisonDraft)
        #expect(draft.name == "main ↔ other")
        draft.name = "Backup check"
        draft.overrides = ComparisonOverrides(extraIgnorePatterns: ["*.tmp"], syncDirection: .rightToLeft)
        viewModel.commitSavedComparison(draft)
        #expect(settings.savedComparisons.map(\.title) == ["Backup check"])
        #expect(viewModel.activeSavedID == draft.id)
        try await waitUntil("rescan with the saved settings") { viewModel.summary.leftOnly == 0 && !viewModel.isScanning }

        viewModel.beginBatchSync()
        #expect(viewModel.batchSync?.options.direction == .rightToLeft)
        viewModel.cancelBatchSync()

        // Another window opening it from the saved list.
        let other = makeModel(settings: settings)
        other.openSaved(try #require(settings.savedComparisons.first))
        try await waitForScan(other)
        #expect(other.summary.leftOnly == 0)
        #expect(other.summary.ignored >= 1)

        // Choosing a folder leaves the saved comparison and its settings.
        other.setFolder(fixture.right, for: .right)
        try await waitForScan(other)
        #expect(other.activeSavedID == nil)
        #expect(other.summary.leftOnly == 1)

        // Saved comparisons persist and are never dropped with old recent ones.
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.savedComparisons.first?.overrides?.extraIgnorePatterns == ["*.tmp"])
        settings.removeSavedComparison(draft)
        #expect(settings.savedComparisons.isEmpty)
    }
}

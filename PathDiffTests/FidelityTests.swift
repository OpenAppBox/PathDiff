//
//  FidelityTests.swift
//  PathDiffTests
//
//  Fidelity: saving keeps a file's encoding and attributes, other text encodings, ignore
//  options, History reverts, renamed folders, CSV export, temporary files, network volumes
//  and cloud placeholders.
//

import CryptoKit
import Foundation
import Testing

@Suite("Fidelity and small fixes", .serialized)
@MainActor
struct FidelityTests {
    private let tagName = "com.apple.metadata:_kMDItemUserTags"

    // MARK: Helpers

    private func testSettings() -> AppSettings {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "PathDiffTests-\(UUID().uuidString)")!)
        settings.watchForChanges = false
        return settings
    }

    private func makeWindow(_ fixture: FolderFixture, settings: AppSettings? = nil, history: SyncHistory? = nil) async throws -> DiffViewModel {
        let viewModel = DiffViewModel(settings: settings ?? testSettings(), scanner: FolderScanner(cacheDirectory: nil), history: history ?? SyncHistory(store: nil))
        viewModel.setFolder(fixture.left, for: .left)
        viewModel.setFolder(fixture.right, for: .right)
        try await waitUntil("scan") { viewModel.hasScanned && !viewModel.isScanning && !viewModel.isDetectingMoves }
        return viewModel
    }

    private func tag(of url: URL) -> Data? {
        let size = getxattr(url.path(percentEncoded: false), tagName, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path(percentEncoded: false), tagName, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        return read == size ? data : nil
    }

    private func setRedTag(_ url: URL) throws -> Data {
        let data = try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0)
        let result = data.withUnsafeBytes { setxattr(url.path(percentEncoded: false), tagName, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        #expect(result == 0)
        return data
    }

    private func attributes(_ url: URL) throws -> [FileAttributeKey: Any] {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
    }

    // MARK: Saving keeps what makes it the same file

    @Test func savingKeepsTagsCreationDatePermissionsAndUndoBringsThemBack() async throws {
        let fixture = try FolderFixture()
        let url = try fixture.write(.right, "notes.txt", "one\ntwo\n")
        let red = try setRedTag(url)
        let created = Date(timeIntervalSinceNow: -400 * 86_400)
        try FileManager.default.setAttributes([.creationDate: created, .posixPermissions: 0o750], ofItemAtPath: url.path(percentEncoded: false))
        let service = FileManagerService(backupDirectory: fixture.root.appending(path: "backups"))

        let original = try #require(TextDocument.decode(Data(contentsOf: url)))
        let snapshots = try await service.capture([url])
        try await service.write(original.replacingText("one\nTWO\n"), to: url, expecting: original)

        #expect(try fixture.read(.right, "notes.txt") == "one\nTWO\n")
        #expect(tag(of: url) == red, "1.0 lost Finder tags on save")
        let saved = try attributes(url)
        #expect(abs(((saved[.creationDate] as? Date) ?? .now).timeIntervalSince(created)) < 2, "1.0 gave the file a new creation date")
        #expect((saved[.posixPermissions] as? NSNumber)?.intValue == 0o750)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.right.path(percentEncoded: false)).filter { $0 != "notes.txt" }
        #expect(leftovers.isEmpty, "no temporary file is left next to it")

        // Undo writes the backup back.
        try await service.restore(try #require(snapshots))
        #expect(try fixture.read(.right, "notes.txt") == "one\ntwo\n")
        #expect(tag(of: url) == red)
        #expect((try attributes(url)[.posixPermissions] as? NSNumber)?.intValue == 0o750)
    }

    /// Saving on other file systems: run with TEST_RUNNER_PATHDIFF_VOLUMES=1 (it creates and
    /// mounts small disk images with hdiutil, which takes a few seconds).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PATHDIFF_VOLUMES"] == "1"),
          arguments: [("ExFAT", "exfat"), ("MS-DOS FAT32", "fat32"), ("HFS+", "hfs"), ("APFS", "apfs")])
    func savingWorksOnEveryVolumeType(fileSystem: String, label: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PathDiff-volume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appending(path: "\(label).dmg")
        let mountPoint = folder.appending(path: "mount")
        func hdiutil(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "hdiutil \(arguments.first ?? "")")
        }
        try hdiutil(["create", "-size", "40m", "-fs", fileSystem, "-volname", "PDTEST", image.path(percentEncoded: false)])
        try hdiutil(["attach", "-nobrowse", "-mountpoint", mountPoint.path(percentEncoded: false), image.path(percentEncoded: false)])
        defer { try? hdiutil(["detach", "-force", mountPoint.path(percentEncoded: false)]) }

        let url = mountPoint.appending(path: "notes.txt")
        try Data("one\ntwo\n".utf8).write(to: url)
        let red = try setRedTag(url)
        let service = FileManagerService(backupDirectory: folder.appending(path: "backups"))
        let original = try #require(TextDocument.decode(Data(contentsOf: url)))
        let snapshots = try await service.capture([url])
        try await service.write(original.replacingText("one\nTWO\n"), to: url, expecting: original)
        #expect(try String(contentsOf: url, encoding: .utf8) == "one\nTWO\n")
        #expect(tag(of: url) == red, "tags survive on \(fileSystem)")
        let names = try FileManager.default.contentsOfDirectory(atPath: mountPoint.path(percentEncoded: false))
        #expect(!names.contains { ScanEngine.isLeftoverTemporaryFile($0) || $0.hasPrefix(".notes.txt") }, "no temporary file left: \(names)")

        try await service.restore(try #require(snapshots))
        #expect(try String(contentsOf: url, encoding: .utf8) == "one\ntwo\n")
    }

    @Test func savingANewFileStillWorks() throws {
        let fixture = try FolderFixture()
        let url = fixture.url(.left, "folder/new.txt")
        try FileManagerService.writeAtomically(Data("hello\n".utf8), to: url, permissions: nil)
        #expect(try fixture.read(.left, "folder/new.txt") == "hello\n")
    }

    // MARK: Text in other encodings

    @Test(arguments: [
        ("日本語のテキストです。今日は良い天気ですね。\n設定を保存しました。\n", String.Encoding.shiftJIS),
        ("日本語のテキストです。今日は良い天気ですね。\n", String.Encoding.japaneseEUC),
        ("这是一个简体中文的文本文件。今天天气很好。\n", String.Encoding.gb18030),
        ("這是一個繁體中文的文字檔案。今天天氣很好。\n", String.Encoding.big5),
        ("이것은 한국어 텍스트 파일입니다. 오늘 날씨가 좋네요.\n", String.Encoding.eucKR),
        ("Это текстовый файл на русском языке. Сегодня хорошая погода.\n", String.Encoding.windowsCP1251),
        ("Grüße aus München. Le café est très bon.\n", String.Encoding.windowsCP1252),
    ])
    func legacyEncodingsAreDetectedAndRoundTripByteForByte(text: String, encoding: String.Encoding) throws {
        let data = try #require(text.data(using: encoding))
        let document = try #require(TextDocument.decode(data))
        #expect(document.encoding == encoding, "detected \(document.encoding.shortName)")
        #expect(document.text == text, "1.0 showed this as Windows Latin 1")
        #expect(try document.encodedData() == data)

        // An edit keeps the encoding, and the untouched lines keep their bytes.
        let edited = document.replacingText(document.editorText + "\n")
        #expect(edited.encoding == encoding)
        #expect(try edited.encodedData().starts(with: data))
    }

    @Test func aChosenEncodingIsUsedAndFallsBackWhenItCantDecode() throws {
        let russian = "Привет, мир. Это KOI8-R.\n"
        let koi8 = try #require(russian.data(using: .koi8R))
        #expect(TextDocument.decode(koi8)?.encoding != .koi8R, "KOI8-R isn't detected automatically")
        let chosen = try #require(TextDocument.decode(koi8, encoding: .koi8R))
        #expect(chosen.encoding == .koi8R && chosen.text == russian)
        #expect(try chosen.encodedData() == koi8)

        // UTF-8 with a byte-order mark keeps it when UTF-8 is chosen.
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("a\n".utf8)
        let utf8 = try #require(TextDocument.decode(bom, encoding: .utf8))
        #expect(utf8.hasByteOrderMark && utf8.text == "a\n")

        // Bytes that aren't valid in the chosen encoding: detected instead.
        let invalid = Data([0x82, 0xA0, 0xFF, 0xFF, 0x0A])
        #expect(TextDocument.decode(invalid, encoding: .shiftJIS) != nil)
    }

    @Test func charactersTheEncodingCantHoldAreDetected() throws {
        let bytes = try #require("設定\n".data(using: .shiftJIS))
        let document = try #require(TextDocument.decode(bytes))
        #expect(document.canBeEncoded)
        let withEmoji = document.replacingText("設定 🎉\n")
        #expect(!withEmoji.canBeEncoded)
        #expect(throws: TextDocumentError.self) { try withEmoji.encodedData() }
        #expect(try withEmoji.convertedToUTF8().encodedData() == Data("設定 🎉\n".utf8))
    }

    @Test func choosingAnEncodingReloadsTheFileAndIsRememberedPerFile() async throws {
        let fixture = try FolderFixture()
        try ("Привет\n".data(using: .koi8R)!).write(to: fixture.url(.left, "ru.txt"))
        try ("Пока\n".data(using: .koi8R)!).write(to: fixture.url(.right, "ru.txt"))
        let viewModel = try await makeWindow(fixture)
        viewModel.select(nodeID: "ru.txt")
        try await waitUntil("diff") { viewModel.textDiff != nil }
        #expect(viewModel.chosenTextEncoding == nil)
        #expect(viewModel.canChooseTextEncoding)

        viewModel.chooseTextEncoding(.koi8R)
        try await waitUntil("reload") { viewModel.textDiff?.left?.encoding == .koi8R }
        #expect(viewModel.textDiff?.left?.text == "Привет\n")
        #expect(viewModel.textDiff?.right?.text == "Пока\n")
        #expect(viewModel.chosenTextEncoding == .koi8R)

        viewModel.chooseTextEncoding(nil)
        try await waitUntil("automatic") { viewModel.textDiff?.left?.encoding != .koi8R }
    }

    @Test func copyingAChangeIntoAFileThatCantHoldItAsksFirst() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "a.txt", "設定 🎉\n")
        try ("設定\n".data(using: .shiftJIS)!).write(to: fixture.url(.right, "a.txt"))
        let viewModel = try await makeWindow(fixture)
        viewModel.select(nodeID: "a.txt")
        try await waitUntil("diff") { viewModel.textDiff?.hunks.isEmpty == false }
        #expect(viewModel.textDiff?.right?.encoding == .shiftJIS)

        viewModel.applyHunk(at: 0, direction: .leftToRight)
        let confirmation = try #require(viewModel.pendingConfirmation, "asks before converting to UTF-8")
        #expect(confirmation.confirmTitle == "Save as UTF-8")
        #expect(try Data(contentsOf: fixture.url(.right, "a.txt")) == "設定\n".data(using: .shiftJIS), "nothing written yet")
        confirmation.action()
        try await waitUntil("write") { !viewModel.isPerformingFileOperation && (try? fixture.read(.right, "a.txt")) == "設定 🎉\n" }
    }

    // MARK: Ignore letter case and blank lines

    @Test func letterCaseAndBlankLinesCanBeIgnored() throws {
        let left = TextDocument(text: "Hello\nworld\n\nend\n")
        let right = TextDocument(text: "hello\n\n\nWORLD\nend\n\n")
        #expect(DiffEngine.makeTextDiff(left: left, right: right, options: DiffOptions()).hunks.count > 0)
        #expect(DiffEngine.makeTextDiff(left: left, right: right, options: DiffOptions(ignoreCase: true)).hunks.count > 0)

        let both = DiffOptions(ignoreCase: true, ignoreBlankLines: true)
        let diff = DiffEngine.makeTextDiff(left: left, right: right, options: both)
        #expect(diff.hunks.isEmpty)
        // Every line of both files is still shown, with its own line number.
        #expect(diff.lines.compactMap(\.leftLineNumber) == Array(1...4))
        #expect(diff.lines.compactMap(\.rightLineNumber) == Array(1...6))
        #expect(DiffEngine.comparisonKeys(for: left.lines, options: both) == DiffEngine.comparisonKeys(for: right.lines, options: both))
    }

    @Test func aRealChangeAmongIgnoredBlankLinesCanStillBeCopied() throws {
        let left = TextDocument(text: "a\n\nb\nnew\n\nc\n")
        let right = TextDocument(text: "a\nb\n\n\nold\nc\n")
        let options = DiffOptions(ignoreBlankLines: true)
        let diff = DiffEngine.makeTextDiff(left: left, right: right, options: options)
        let hunk = try #require(diff.hunks.first)
        #expect(diff.hunks.count == 1)
        #expect(hunk.leftRange == 3..<4 && hunk.rightRange == 4..<5, "the change is only the changed line")
        let copied = right.replacingLines(hunk.rightRange, withLinesFrom: left, sourceRange: hunk.leftRange)
        #expect(copied.text == "a\nb\n\n\nnew\nc\n")
        #expect(DiffEngine.makeTextDiff(left: left, right: copied, options: options).hunks.isEmpty)
    }

    @Test func theScannerAgreesWithTheDiffAndCachesAreKeptApart() async throws {
        let fixture = try FolderFixture()
        try fixture.write(.left, "case.txt", "Hello\n")
        try fixture.write(.right, "case.txt", "hello\n")
        try fixture.write(.left, "blank.txt", "a\nb\n")
        try fixture.write(.right, "blank.txt", "a\n\n\nb\n\n")
        let rules = ScanRules(matcher: IgnoreMatcher(patterns: []), respectsGitIgnore: false)
        let scanner = FolderScanner(cacheDirectory: nil)
        func statuses(_ options: DiffOptions) async throws -> [String: FileStatus] {
            let nodes = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: options).nodes
            return Dictionary(uniqueKeysWithValues: nodes.map { ($0.relativePath, $0.status) })
        }
        #expect(try await statuses(DiffOptions()) == ["case.txt": .modified, "blank.txt": .modified])
        #expect(try await statuses(DiffOptions(ignoreCase: true)) == ["case.txt": .identical, "blank.txt": .modified])
        #expect(try await statuses(DiffOptions(ignoreBlankLines: true)) == ["case.txt": .modified, "blank.txt": .identical])

        // Remembered results: the new options are part of the identity only when on, so
        // caches made by 1.0 stay valid.
        let store = ComparisonCacheStore(directory: fixture.root.appending(path: "cache"))
        let plain = store.fileURL(leftRoot: fixture.left, rightRoot: fixture.right, options: DiffOptions())
        #expect(store.fileURL(leftRoot: fixture.left, rightRoot: fixture.right, options: DiffOptions(ignoreCase: true)) != plain)
        #expect(store.fileURL(leftRoot: fixture.left, rightRoot: fixture.right, options: DiffOptions(ignoreBlankLines: true)) != plain)
        let identity = [fixture.left.standardizedFileURL.path(percentEncoded: false), fixture.right.standardizedFileURL.path(percentEncoded: false), "ws=false", "le=false"]
        let name = SHA256.hash(data: Data(identity.joined(separator: "\n").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        #expect(plain.lastPathComponent == name + ".pdcache")
    }

    @Test func patchesNeverHideCaseOrBlankLineChanges() async throws {
        let fixture = try FolderFixture()
        let left = try fixture.write(.left, "a.txt", "Hello\n")
        let right = try fixture.write(.right, "a.txt", "hello\n")
        let patch = try await PatchBuilder.patch(
            for: [PatchBuilder.Entry(oldPath: "a.txt", newPath: "a.txt", leftURL: left, rightURL: right, isRename: false)],
            options: DiffOptions(ignoreCase: true, ignoreBlankLines: true)
        )
        #expect(patch.contains("-Hello") && patch.contains("+hello"))
    }

    // MARK: Reverting from the History

    @Test func revertingMovesFilesEditedSinceToTheTrashInsteadOfDeletingThem() async throws {
        let fixture = try FolderFixture()
        // A unique name, so it can be found in the Trash (which tests can't list).
        let name = "report-\(UUID().uuidString).txt"
        try fixture.write(.left, name, "draft\n")
        let history = SyncHistory(store: HistoryStore(directory: fixture.root.appending(path: "history")))
        let viewModel = try await makeWindow(fixture, history: history)
        viewModel.copy(try #require(DiffTree.node(at: name, in: viewModel.rootNodes)), direction: .leftToRight)
        viewModel.pendingConfirmation?.action()
        try await waitUntil("copy") { !viewModel.isPerformingFileOperation && fixture.exists(.right, name) }
        await history.flush()
        let entry = try #require(history.entries.first)

        // Someone keeps working on the copy.
        try fixture.write(.right, name, "draft\nwith a day of work\n")
        let preview = try await history.previewRevert(entry)
        #expect(!preview.changedSince.isEmpty, "the preview warns about it")
        try await history.revert(entry)

        #expect(!fixture.exists(.right, name))
        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: fixture.right, create: false)
        let trashed = trash.appending(path: name)
        #expect(FileManager.default.fileExists(atPath: trashed.path(percentEncoded: false)), "1.0 deleted the edited file permanently")
        try? FileManager.default.removeItem(at: trashed)
    }

    // MARK: Recent comparisons follow renamed folders

    @Test func recentComparisonsFollowRenamedFolders() throws {
        let fixture = try FolderFixture()
        let settings = testSettings()
        settings.recordRecentComparison(left: fixture.left, right: fixture.right)
        let renamed = fixture.root.appending(path: "Renamed Left", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: fixture.left, to: renamed)
        defer { try? FileManager.default.moveItem(at: renamed, to: fixture.left) }

        settings.refreshRecentComparisons()
        let recent = try #require(settings.recentComparisons.first)
        #expect(settings.recentComparisons.count == 1)
        #expect(recent.leftName == "Renamed Left", "the menu shows the folder's current name")
        #expect(BookmarkStore.resolveRefreshing(recent.leftBookmark)?.fresh == nil, "the stored bookmark is no longer stale")
        #expect(BookmarkStore.resolve(recent.leftBookmark)?.lastPathComponent == "Renamed Left")
    }

    // MARK: The move spinner

    @Test func theMoveSpinnerStopsWhenItsScanIsAbandoned() async throws {
        let fixture = try FolderFixture()
        for index in 0..<300 {
            try Data(repeating: UInt8(index % 251), count: 256 << 10).write(to: fixture.url(.left, "l\(index).bin"))
            try Data(repeating: UInt8((index + 3) % 251), count: 256 << 10).write(to: fixture.url(.right, "r\(index).bin"))
        }
        let viewModel = DiffViewModel(settings: testSettings(), scanner: FolderScanner(cacheDirectory: nil))
        viewModel.setFolder(fixture.left, for: .left)
        viewModel.setFolder(fixture.right, for: .right)
        try await waitUntil("detection") { viewModel.isDetectingMoves }
        // A refresh starts and is stopped before it finishes: no new detection follows.
        viewModel.rescan()
        viewModel.cancelScan()
        try await waitUntil("spinner gone", timeout: .seconds(10)) { !viewModel.isDetectingMoves }
        #expect(viewModel.moveDetectionProgress == nil)
    }

    // MARK: CSV export

    @Test func csvFieldsThatLookLikeFormulasStayText() {
        #expect(ReportBuilder.escape("=HYPERLINK(\"http://x\")") == "\"'=HYPERLINK(\"\"http://x\"\")\"")
        #expect(ReportBuilder.escape("+1 photo.jpg") == "'+1 photo.jpg")
        #expect(ReportBuilder.escape("-notes.txt") == "'-notes.txt")
        #expect(ReportBuilder.escape("@home/a.txt") == "'@home/a.txt")
        #expect(ReportBuilder.escape("line\rbreak.txt") == "\"line\rbreak.txt\"")
        #expect(ReportBuilder.escape("plain/path.txt") == "plain/path.txt")
        #expect(ReportBuilder.escape("a,b.txt") == "\"a,b.txt\"")
    }

    // MARK: Leftover temporary files

    @Test func leftoverTemporaryFilesAreIgnoredAndOldOnesRemoved() async throws {
        let fixture = try FolderFixture()
        try fixture.writeBoth("photo.jpg", "x")
        let fresh = ".photo.jpg.pathdiff-\(UUID().uuidString)"
        let old = ".video.mov.pathdiff-\(UUID().uuidString)"
        try fixture.write(.right, fresh, "partial")
        try fixture.write(.right, old, "partial")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3 * 86_400)], ofItemAtPath: fixture.url(.right, old).path(percentEncoded: false))
        #expect(!ScanEngine.isLeftoverTemporaryFile(".pathdiff-notes"))
        #expect(!ScanEngine.isLeftoverTemporaryFile("photo.pathdiff-\(UUID().uuidString)"))

        // Even with an empty ignore list.
        let rules = ScanRules(matcher: IgnoreMatcher(patterns: []), respectsGitIgnore: false)
        let nodes = try await FolderScanner(cacheDirectory: nil).scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions()).nodes
        #expect(DiffTree.node(at: fresh, in: nodes)?.status == .ignored, "1.0 showed it as an extra that a mirror would trash")
        #expect(DiffTree.node(at: old, in: nodes) == nil)
        #expect(fixture.exists(.right, fresh), "a recent one may belong to a copy still running")
        #expect(!fixture.exists(.right, old), "an old one is removed")
    }

    // MARK: Network volumes

    @Test func localFoldersAreNotFlaggedAsNetworkFolders() async throws {
        let fixture = try FolderFixture()
        try fixture.writeBoth("a.txt", "a\n")
        let settings = testSettings()
        settings.watchForChanges = true
        let viewModel = try await makeWindow(fixture, settings: settings)
        #expect(!viewModel.hasNetworkFolder)
    }

    // MARK: Cloud placeholders

    @Test func cloudPlaceholdersAreComparedBySizeAndDateWithoutReadingThem() throws {
        let missing = URL(fileURLWithPath: "/nonexistent-pathdiff/a.bin")
        let date = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let local = ItemMetadata(kind: .file, size: 1_000, modificationDate: date)
        var placeholder = local
        placeholder.isCloudPlaceholder = true
        let buffers = FileComparator.Buffers()
        // The files don't exist: reading them would give `nil`.
        #expect(FileComparator.areEqual(left: missing, right: missing, leftMetadata: local, rightMetadata: placeholder, options: DiffOptions(), buffers: buffers) == true)
        var newer = placeholder
        newer.modificationDate = date.addingTimeInterval(60)
        #expect(FileComparator.areEqual(left: missing, right: missing, leftMetadata: local, rightMetadata: newer, options: DiffOptions(), buffers: buffers) == false)
        #expect(FileComparator.areEqual(left: missing, right: missing, leftMetadata: local, rightMetadata: local, options: DiffOptions(), buffers: buffers) == nil)

        let fixture = try FolderFixture()
        #expect(!ScanEngine.isDataless(try fixture.write(.left, "local.txt", "here\n")))
    }

    @Test func moveDetectionNeverReadsCloudPlaceholders() async throws {
        let root = URL(fileURLWithPath: "/nonexistent-pathdiff")
        var metadata = ItemMetadata(kind: .file, size: 5_000, modificationDate: Date(timeIntervalSinceReferenceDate: 700_000_000))
        metadata.isCloudPlaceholder = true
        let left = DiffNode(name: "a.mov", relativePath: "new/a.mov", leftURL: root.appending(path: "L/new/a.mov"), rightURL: nil,
                            leftMetadata: metadata, rightMetadata: nil, status: .leftOnly, children: nil)
        let right = DiffNode(name: "a.mov", relativePath: "old/a.mov", leftURL: nil, rightURL: root.appending(path: "R/old/a.mov"),
                             leftMetadata: nil, rightMetadata: metadata, status: .rightOnly, children: nil)
        let moves = try await FolderScanner(cacheDirectory: nil).detectMoves(in: [left, right])
        #expect(moves.isEmpty)
    }
}

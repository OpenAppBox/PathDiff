//
//  DiffViewModel.swift
//  PathDiff
//

import AppKit
import Foundation
import Observation
import OSLog

/// A visible row in the sidebar's flattened tree.
struct SidebarRow: Identifiable, Equatable {
    let node: DiffNode
    let depth: Int
    let isExpanded: Bool
    let move: MoveMatch?

    var id: String { node.id }
}

/// A row in the Changes list. One-sided folders are collapsed into a single row.
struct ChangeRow: Identifiable, Equatable {
    let node: DiffNode
    let kind: ChangeKind
    let move: MoveMatch?
    /// Files inside a collapsed folder row.
    let fileCount: Int

    var id: String { node.id }
}

struct ChangeSection: Identifiable, Equatable {
    let kind: ChangeKind
    let rows: [ChangeRow]

    var id: ChangeKind { kind }
}

/// Which part of a row a unified-layout item shows.
enum UnifiedPart: Int, Hashable {
    case context = 1
    case removed = 2
    case added = 3
}

/// An item in the diff list: a side-by-side row, one side of a row in the unified layout,
/// or a collapsed run of unchanged rows.
enum DiffDisplayItem: Identifiable, Hashable {
    case line(Int)
    case unified(row: Int, part: UnifiedPart)
    case fold(Range<Int>)

    private static let unifiedBase = 1 << 40

    var id: Int {
        switch self {
        case .line(let index): index
        case .unified(let row, let part): Self.unifiedBase + (row << 2 | part.rawValue)
        case .fold(let range): -(range.lowerBound + 1)
        }
    }

    var row: Int? {
        switch self {
        case .line(let row), .unified(let row, _): row
        case .fold: nil
        }
    }
}

/// An open Sync sheet: options, the dry-run plan and, while running, progress.
struct BatchSyncSession {
    var options = BatchSyncOptions()
    /// `nil` syncs everything.
    var scopeIDs: Set<String>?
    /// The sidebar selection when the sheet was opened.
    let selectionIDs: Set<String>
    var plan = BatchSyncPlan()
    /// The options `plan` was made with (`options` may already be newer while planning).
    var plannedOptions = BatchSyncOptions()
    /// Operations left unticked: the user's choices, plus newer destination files.
    var excluded: Set<Int> = []
    /// A new dry run is being made; the one shown may be out of date.
    var isPlanning = false
    /// Facts about the folders' volumes, read while planning.
    var volumes = BatchSyncVolumes()
    /// The user confirmed deleting items on a drive without a Trash.
    var confirmsPermanentDeletion = false
    var progress: BatchSyncProgress?
    var isRunning = false
    var errorMessage: String?
    /// What the finished sync did; the sheet shows it until closed.
    var result: BatchSyncResult?
    /// The sheet is hidden while the user looks at a conflict's diff.
    var isReviewingConflict = false
}

/// What the Sync sheet needs to know about the two folders' volumes.
nonisolated struct BatchSyncVolumes: Sendable, Equatable {
    var sidesWithoutTrash: Set<Side> = []
    var availableBytes: [Side: Int64] = [:]
    /// Undo backups of files on this side are clones, which cost nothing.
    var backupsAreClones: [Side: Bool] = [:]
    /// Copies between the folders are clones (same APFS volume): they take no space.
    var copiesAreClones = false
}

/// A finished sync, as the sheet's summary shows it.
struct BatchSyncResult {
    var completed: Int
    var total: Int
    var failures: [SyncFailure]
    var held: [SyncFailure]
    var skipped: Int
    var stopReason: String?
    /// The user clicked Stop.
    var wasCancelled: Bool
    var copiedBytes: Int64
    var duration: TimeInterval
    var log: String
    var canUndo: Bool
}

struct DiffScrollRequest: Equatable {
    let rowID: Int
    let token = UUID()
}

struct SidebarScrollRequest: Equatable {
    let nodeID: String
    let token = UUID()
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct PendingConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    let isDestructive: Bool
    let action: () -> Void
}

/// Search and change-kind filter results for the tree: nodes that match, and folders that
/// contain matches (which are shown expanded).
struct TreeFilterResults {
    var matches: Set<String> = []
    var ancestorsOfMatches: Set<String> = []
}

/// State and behavior for one comparison window.
///
/// The type is split across files: this file holds the state, folder selection, scanning,
/// incremental refresh, file watching and move detection; see `+Sidebar`, `+Diff` and
/// `+Sync` for the rest. Properties without `private(set)` are written by those extensions
/// and should only be changed through view-model methods.
@Observable
final class DiffViewModel {
    // MARK: Folders

    private(set) var leftFolderURL: URL?
    private(set) var rightFolderURL: URL?
    /// Folders or two files. For two files, the folder URLs are their parent folders (for
    /// names and history; the sandbox gives access to the files only).
    private(set) var comparisonKind = ComparisonKind.folders
    private(set) var leftFileURL: URL?
    private(set) var rightFileURL: URL?
    var isFileComparison: Bool { comparisonKind == .files }
    /// The saved comparison this window opened, whose settings it uses.
    private(set) var activeSavedID: UUID?
    /// The Save Comparison sheet.
    var savedComparisonDraft: RecentComparison?

    // MARK: Tree and changes

    var rootNodes: [DiffNode] = []
    var moves = MoveMap()
    var summary = DiffSummary()
    var sidebarRows: [SidebarRow] = []
    var changeSections: [ChangeSection] = []
    var expandedPaths: Set<String> = []
    var searchText = "" {
        didSet { if searchText != oldValue { scheduleSidebarRebuild() } }
    }
    var showOnlyDifferences: Bool {
        didSet {
            settings.showOnlyDifferences = showOnlyDifferences
            rebuildSidebar()
        }
    }
    var showIgnored = false {
        didSet { rebuildSidebar() }
    }
    /// Which kinds of change are listed. All kinds means no filtering.
    var kindFilter: Set<ChangeKind> = Set(ChangeKind.allCases) {
        didSet { rebuildSidebar() }
    }
    /// Lists only files of this type (folders are opened up to show them).
    var typeFilter: FileCategory? {
        didSet { if typeFilter != oldValue { rebuildSidebar() } }
    }
    /// Lists only files over a size or modified in a period.
    var attributeFilter = AttributeFilter() {
        didSet { if attributeFilter != oldValue { rebuildSidebar() } }
    }
    /// How rows are ordered inside each section of the Changes list.
    var changeSort: ChangeSort = AppSettings.shared.changeSort {
        didSet {
            guard changeSort != oldValue else { return }
            settings.changeSort = changeSort
            changeSections = makeChangeSections(applyingFilters: true)
        }
    }
    var sidebarMode: SidebarMode {
        didSet { settings.sidebarMode = sidebarMode }
    }

    // MARK: Selection and diff

    var selectedIDs: Set<String> = []
    /// The single selected node; `nil` when nothing or several items are selected.
    var selectedNode: DiffNode?
    /// The node actually compared in the detail view. For a moved file this pairs it with
    /// its counterpart at the other path.
    var activeDiffNode: DiffNode?
    /// Tree paths whose changes affect the active diff.
    var activeDiffPaths: Set<String> = []
    var activeDiff: FileDiffContent = .none
    var activeDiffLines: [LineDiff] = []
    var displayItems: [DiffDisplayItem] = []
    var currentHunkIndex: Int?
    var diffScrollRequest: DiffScrollRequest?
    /// Find in the diff (⌘F).
    var find = DiffFindState() {
        didSet {
            guard find.matches != oldValue.matches else { return }
            findMatchesByRow = Dictionary(grouping: find.matches, by: \.row)
        }
    }
    @ObservationIgnored var findMatchesByRow: [Int: [DiffFindMatch]] = [:]
    @ObservationIgnored var findTask: Task<Void, Never>?
    /// Bumped to move the keyboard focus to the find field.
    var findFocusRequest = 0
    /// Lines selected by clicking line numbers, for copying.
    var lineSelection: DiffLineSelection?
    var sidebarScrollRequest: SidebarScrollRequest?

    // MARK: Activity

    private(set) var isScanning = false
    private(set) var hasScanned = false
    private(set) var scanProgress = ScanProgress()
    private(set) var lastScanDuration: Duration?
    private(set) var isDetectingMoves = false
    /// A compared folder is on a network volume, where live updates miss changes made by
    /// other computers (FSEvents only sees this Mac's own changes there).
    private(set) var hasNetworkFolder = false
    /// Counts move detections, so only the latest one clears `isDetectingMoves`.
    @ObservationIgnored private var moveDetectionRun = 0
    /// Files move detection still has to read, while it reads them.
    private(set) var moveDetectionProgress: MoveDetectionProgress?
    /// Folders and files that couldn't be read during the last scan and later refreshes.
    private(set) var scanIssues: [ScanIssue] = []
    var isPerformingFileOperation = false
    var alert: AlertMessage?
    var pendingConfirmation: PendingConfirmation?
    /// The subscription offer, shown when a write is refused because the subscription ended.
    var isShowingSubscriptionOffer = false
    /// The Sync sheet, when open.
    var batchSync: BatchSyncSession?
    /// The Export Changed Files sheet.
    var exportSession: ExportSession?
    /// The choices of the last export, offered again next time.
    @ObservationIgnored var lastExportOptions = ExportOptions()
    /// For image files that are also text (SVG): show the visual comparison.
    var showsImageComparison = true
    /// The file being edited in place, when editing.
    var editSession: EditSession?
    /// Text encodings chosen in View → Text Encoding, by path, for this window's session.
    var encodingOverrides: [String: String.Encoding] = [:]
    /// Asks what to do with unsaved edits before leaving them.
    var editGuard: EditGuard?

    /// The exclusion patterns in effect (shared by all windows).
    var ignorePatterns: [String] {
        get { settings.ignorePatterns }
        set { settings.ignorePatterns = newValue }
    }

    // MARK: Non-observed state

    @ObservationIgnored weak var undoManager: UndoManager?
    /// Whether this window may change files. When the subscription ends, an open window keeps
    /// its comparison and any unsaved edits, but copying, syncing, saving, moving and trashing
    /// show the subscription offer instead. Undo stays available: it only puts back what
    /// PathDiff changed.
    @ObservationIgnored var writeAccess: () -> Bool = { SubscriptionStore.shared.access != .notSubscribed }
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored let scanner: FolderScanner
    @ObservationIgnored let history: SyncHistory
    @ObservationIgnored let fileService = FileManagerService()
    @ObservationIgnored private var leftAccess: SecurityScopedAccess?
    @ObservationIgnored private var rightAccess: SecurityScopedAccess?
    /// Access to parent folders kept alive after switching to folders inside them.
    @ObservationIgnored private var inheritedAccesses: [SecurityScopedAccess] = []
    @ObservationIgnored let logger = Logger(subsystem: "com.openappbox.pathdiff", category: "Comparison")
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var moveTask: Task<Void, Never>?
    @ObservationIgnored var diffTask: Task<Void, Never>?
    @ObservationIgnored var sidebarTask: Task<Void, Never>?
    @ObservationIgnored var batchSyncTask: Task<Void, Never>?
    /// Makes the Sync sheet's dry run off the main thread; a newer request cancels it.
    @ObservationIgnored var batchPlanTask: Task<Void, Never>?
    /// The running scan, for the Dock and the finished notification.
    @ObservationIgnored private var scanActivity: LongOperations.Activity?
    /// Identifies this window's model in notifications.
    @ObservationIgnored let instanceID = UUID()
    /// The window showing this comparison, to bring it to the front from a notification.
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var editAnalysisTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRefreshPaths: Set<String> = []
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var scanConfiguration: ScanConfiguration?
    @ObservationIgnored private var rules = ScanRules(matcher: IgnoreMatcher(patterns: []), respectsGitIgnore: false)
    @ObservationIgnored private var watchers: [FolderWatcher] = []
    /// When the running full scan started, so changes made during it aren't missed.
    @ObservationIgnored private var scanStartEventID: UInt64?
    @ObservationIgnored private var filesChangedObserver: (any NSObjectProtocol)?
    /// The last file write started; the next one waits for it (see `enqueueFileOperation`).
    @ObservationIgnored var fileOperationTail: Task<Void, Never>?
    @ObservationIgnored var pendingFileOperations = 0
    @ObservationIgnored var expandedFolds: Set<Int> = []
    @ObservationIgnored var cachedTreeFilter: TreeFilterResults?
    @ObservationIgnored var nodeCount = 0
    /// Differing files in tree order, for next/previous changed file.
    @ObservationIgnored var changedFileOrder: [String] = []
    @ObservationIgnored var changedFileIndex: [String: Int] = [:]
    @ObservationIgnored private static var didRestoreLastSession = false

    /// When there are at most this many differences, folders containing them start expanded.
    private static let autoExpandLimit = 400

    /// Every open window's model, for work that must finish before the app quits.
    private static let allViewModels = NSHashTable<DiffViewModel>.weakObjects()

    /// A window with nothing compared yet, preferring the key window, to open a request in.
    static func emptyWindowModel() -> DiffViewModel? {
        let empty = allViewModels.allObjects.filter { !$0.hasBothFolders && !$0.isScanning && $0.canChangeFolders && $0.window != nil }
        return empty.first { $0.window?.isKeyWindow == true } ?? empty.first
    }

    static func model(withInstanceID id: UUID) -> DiffViewModel? {
        allViewModels.allObjects.first { $0.instanceID == id }
    }

    /// Lets running file writes finish (a running sync is stopped between operations), so
    /// their undo and history backups are complete before the app quits.
    static func finishFileOperations() async {
        for viewModel in allViewModels.allObjects {
            viewModel.batchSyncTask?.cancel()
            await viewModel.batchSyncTask?.value
            await viewModel.fileOperationTail?.value
        }
    }

    init(settings: AppSettings = .shared, scanner: FolderScanner = FolderScanner(), history: SyncHistory = .shared) {
        self.settings = settings
        self.scanner = scanner
        self.history = history
        self.showOnlyDifferences = settings.showOnlyDifferences
        self.sidebarMode = settings.sidebarMode
        Self.allViewModels.add(self)
        // Reverts from the History window change files behind this window's back.
        filesChangedObserver = NotificationCenter.default.addObserver(forName: .pathDiffFilesChanged, object: nil, queue: .main) { [weak self] notification in
            let roots = notification.userInfo?["roots"] as? [String] ?? []
            MainActor.assumeIsolated { self?.filesChangedElsewhere(roots: roots) }
        }
    }

    /// A closed window stops its background work instead of letting a scan, refresh or
    /// sync run on (and read folders whose sandbox access ends with the window).
    isolated deinit {
        if let filesChangedObserver { NotificationCenter.default.removeObserver(filesChangedObserver) }
        for task in [scanTask, refreshTask, moveTask, diffTask, sidebarTask, editAnalysisTask] {
            task?.cancel()
        }
    }

    private func filesChangedElsewhere(roots: [String]) {
        let mine = [leftFolderURL, rightFolderURL].compactMap { $0?.path(percentEncoded: false) }
        guard hasScanned, !mine.isEmpty, roots.contains(where: mine.contains) else { return }
        rescan()
    }

    /// A destination path relative to the compared folder on `side`.
    func relativePath(of url: URL, side: Side) -> String {
        guard let root = folderURL(for: side)?.path(percentEncoded: false) else { return url.lastPathComponent }
        let path = url.path(percentEncoded: false)
        return PathUtilities.relativePath(path, to: root) ?? path
    }

    // MARK: - Derived state

    var hasBothFolders: Bool { leftFolderURL != nil && rightFolderURL != nil }

    /// Whether a write may start; shows the subscription offer when it may not.
    func requireWriteAccess() -> Bool {
        guard writeAccess() else {
            isShowingSubscriptionOffer = true
            return false
        }
        return true
    }

    /// Folders can't change while files are being written (the write would lose its sandbox
    /// access and be recorded against the wrong folders) or while the Sync sheet holds a
    /// plan for the current ones.
    var canChangeFolders: Bool { !isPerformingFileOperation && batchSync == nil }

    func folderURL(for side: Side) -> URL? {
        side == .left ? leftFolderURL : rightFolderURL
    }

    func fileURL(for side: Side) -> URL? {
        side == .left ? leftFileURL : rightFileURL
    }

    /// A short name for a side: the folder name, with its parent when both are named alike.
    func sideName(_ side: Side) -> String {
        if isFileComparison, let url = fileURL(for: side) {
            let name = url.lastPathComponent
            if let other = fileURL(for: side.opposite), other.lastPathComponent == name {
                return url.deletingLastPathComponent().lastPathComponent + "/" + name
            }
            return name
        }
        guard let url = folderURL(for: side) else { return side.title }
        let name = url.lastPathComponent
        if let other = folderURL(for: side.opposite), other.lastPathComponent == name {
            return url.deletingLastPathComponent().lastPathComponent + "/" + name
        }
        return name
    }

    // MARK: - Folder selection

    func chooseFolder(for side: Side) async {
        guard canChangeFolders else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.title = side == .left ? String(localized: "Choose Left Folder") : String(localized: "Choose Right Folder")
        panel.prompt = String(localized: "Choose", comment: "Button of the panel that chooses a folder")
        panel.directoryURL = folderURL(for: side) ?? folderURL(for: side.opposite)?.deletingLastPathComponent()

        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return }
        setFolder(url, for: side)
    }

    func setFolder(_ url: URL, for side: Side) {
        guard canChangeFolders else { return }
        guard editSession == nil else {
            requestLeavingEdits { [weak self] in self?.setFolder(url, for: side) }
            return
        }
        if isFileComparison {
            // Back to comparing folders: the other side held a file's parent folder, which
            // the sandbox gives no access to.
            leaveFileComparison()
            switch side.opposite {
            case .left:
                leftFolderURL = nil
                leftAccess = nil
            case .right:
                rightFolderURL = nil
                rightAccess = nil
            }
        }
        if let other = folderURL(for: side.opposite),
           other.standardizedFileURL.path(percentEncoded: false) == url.standardizedFileURL.path(percentEncoded: false) {
            let name = url.lastPathComponent
            alert = AlertMessage(
                title: String(localized: "Same Folder"),
                message: side.opposite == .left
                    ? String(localized: "“\(name)” is already the left folder. Choose a different folder to compare with.")
                    : String(localized: "“\(name)” is already the right folder. Choose a different folder to compare with.")
            )
            return
        }
        activeSavedID = nil
        let access = SecurityScopedAccess(url: url)
        switch side {
        case .left:
            leftAccess = access
            leftFolderURL = url
        case .right:
            rightAccess = access
            rightFolderURL = url
        }
        folderPairDidChange()
    }

    func openRecent(_ recent: RecentComparison) {
        guard canChangeFolders else { return }
        guard editSession == nil else {
            requestLeavingEdits { [weak self] in self?.openRecent(recent) }
            return
        }
        // Chosen explicitly, so a server or drive may be mounted to reach it.
        guard let left = BookmarkStore.resolve(recent.leftBookmark, allowsMounting: true),
              let right = BookmarkStore.resolve(recent.rightBookmark, allowsMounting: true)
        else {
            settings.removeRecentComparison(recent)
            alert = AlertMessage(
                title: String(localized: "Folders Unavailable"),
                message: String(localized: "“\(recent.title)” can no longer be opened. The folders may have been moved, renamed or deleted.")
            )
            return
        }
        // Renamed or moved since: the entry is recorded again under the folders' new paths.
        if left.path(percentEncoded: false) != recent.leftPath || right.path(percentEncoded: false) != recent.rightPath {
            settings.removeRecentComparison(recent)
        }
        inheritedAccesses = []
        if recent.isFiles == true {
            adoptFiles(left: left, right: right)
        } else {
            adoptFolders(left: left, right: right)
        }
    }

    /// Opens the folders or files of a request (Compare in New Window, a drop, Open With, a
    /// Services menu or a shortcut).
    func open(_ request: ComparisonRequest) {
        Self.didRestoreLastSession = true
        if request.rightBookmark.isEmpty {
            // One item: it fills the left side (a file asks for the file to compare it with).
            guard let left = BookmarkStore.resolve(request.leftBookmark) else { return }
            openDropped([left], on: .left)
            return
        }
        guard let left = BookmarkStore.resolve(request.leftBookmark),
              let right = BookmarkStore.resolve(request.rightBookmark)
        else {
            alert = AlertMessage(
                title: request.kind == .files ? String(localized: "Files Unavailable") : String(localized: "Folders Unavailable"),
                message: request.kind == .files
                    ? String(localized: "The files for this comparison can no longer be opened.")
                    : String(localized: "The folders for this comparison can no longer be opened.")
            )
            return
        }
        if request.kind == .files {
            adoptFiles(left: left, right: right)
        } else {
            adoptFolders(left: left, right: right)
        }
    }

    /// Reopens the most recent comparison in the first window after launch.
    func restoreLastSessionIfNeeded() {
        guard !Self.didRestoreLastSession else { return }
        Self.didRestoreLastSession = true
        settings.refreshRecentComparisons()
        guard !hasBothFolders, let recent = settings.recentComparisons.first,
              let left = BookmarkStore.resolve(recent.leftBookmark),
              let right = BookmarkStore.resolve(recent.rightBookmark)
        else { return }
        // In the sandbox the folders can only be checked once access has started.
        let accesses = [SecurityScopedAccess(url: left), SecurityScopedAccess(url: right)]
        withExtendedLifetime(accesses) {
            guard FileManager.default.fileExists(atPath: left.path(percentEncoded: false)),
                  FileManager.default.fileExists(atPath: right.path(percentEncoded: false))
            else { return }
            if recent.isFiles == true {
                adoptFiles(left: left, right: right)
            } else {
                adoptFolders(left: left, right: right)
            }
        }
    }

    /// When each folder contains nothing but one folder with a different name (typical for
    /// extracted downloads like `project-main/` and `project-2.1/`), those inner folders.
    var innerFolderSuggestion: (left: DiffNode, right: DiffNode)? {
        guard hasScanned else { return nil }
        let visible = rootNodes.filter { $0.status != .ignored }
        guard visible.count == 2,
              let left = visible.first(where: { $0.status == .leftOnly && $0.leftMetadata?.kind == .directory }),
              let right = visible.first(where: { $0.status == .rightOnly && $0.rightMetadata?.kind == .directory })
        else { return nil }
        return (left, right)
    }

    /// Compares the suggested inner folders instead, keeping access to their parents.
    func compareInnerFolders() {
        guard canChangeFolders else { return }
        guard editSession == nil else {
            requestLeavingEdits { [weak self] in self?.compareInnerFolders() }
            return
        }
        guard let suggestion = innerFolderSuggestion,
              let left = suggestion.left.leftURL, let right = suggestion.right.rightURL
        else { return }
        inheritedAccesses.append(contentsOf: [leftAccess, rightAccess].compactMap { $0 })
        adoptFolders(left: left, right: right)
    }

    private func adoptFolders(left: URL, right: URL, saved: UUID? = nil) {
        activeSavedID = saved
        leaveFileComparison()
        leftAccess = SecurityScopedAccess(url: left)
        rightAccess = SecurityScopedAccess(url: right)
        leftFolderURL = left
        rightFolderURL = right
        folderPairDidChange()
    }

    private func folderPairDidChange() {
        cancelScan()
        moveTask?.cancel()
        clearSelection()
        rootNodes = []
        moves = MoveMap()
        summary = DiffSummary()
        expandedPaths = []
        sidebarRows = []
        changeSections = []
        scanIssues = []
        hasScanned = false
        watchers.removeAll()
        undoManager?.removeAllActions(withTarget: self)
        if isFileComparison, let left = leftFileURL, let right = rightFileURL {
            settings.recordRecentComparison(left: left, right: right, isFiles: true)
        } else if let left = leftFolderURL, let right = rightFolderURL {
            settings.recordRecentComparison(left: left, right: right)
        }
        rescan()
    }

    // MARK: - Saved comparisons

    /// The window's saved comparison's settings, if it has any.
    var overrides: ComparisonOverrides? {
        activeSavedID.flatMap { settings.savedComparison(withID: $0)?.overrides }
    }

    /// The app's comparison settings with the saved comparison's in place.
    var effectiveScanConfiguration: ScanConfiguration {
        overrides?.applied(to: settings.scanConfiguration) ?? settings.scanConfiguration
    }

    var effectiveDetectsMoves: Bool {
        overrides?.detectsMoves ?? settings.detectsMoves
    }

    var activeSavedComparison: RecentComparison? {
        activeSavedID.flatMap { settings.savedComparison(withID: $0) }
    }

    func openSaved(_ saved: RecentComparison) {
        guard canChangeFolders else { return }
        guard editSession == nil else {
            requestLeavingEdits { [weak self] in self?.openSaved(saved) }
            return
        }
        guard let left = BookmarkStore.resolve(saved.leftBookmark, allowsMounting: true),
              let right = BookmarkStore.resolve(saved.rightBookmark, allowsMounting: true)
        else {
            alert = AlertMessage(
                title: saved.isFiles == true ? String(localized: "Files Unavailable") : String(localized: "Folders Unavailable"),
                message: String(localized: "“\(saved.title)” can’t be opened. Its folders or files may have been moved, renamed or deleted, or are on a drive that isn’t connected.")
            )
            return
        }
        inheritedAccesses = []
        settings.touchSavedComparison(saved.id, left: left, right: right)
        if saved.isFiles == true {
            adoptFiles(left: left, right: right, saved: saved.id)
        } else {
            adoptFolders(left: left, right: right, saved: saved.id)
        }
    }

    /// File → Save Comparison…: names the current comparison (or edits its saved settings).
    func beginSavingComparison() {
        if let saved = activeSavedComparison {
            savedComparisonDraft = saved
            return
        }
        let left = isFileComparison ? leftFileURL : leftFolderURL
        let right = isFileComparison ? rightFileURL : rightFolderURL
        guard let left, let right,
              let leftBookmark = BookmarkStore.bookmark(for: left),
              let rightBookmark = BookmarkStore.bookmark(for: right)
        else { return }
        savedComparisonDraft = RecentComparison(
            leftPath: left.path(percentEncoded: false),
            rightPath: right.path(percentEncoded: false),
            leftBookmark: leftBookmark,
            rightBookmark: rightBookmark,
            lastOpened: .now,
            isFiles: isFileComparison ? true : nil,
            name: "\(left.lastPathComponent) ↔ \(right.lastPathComponent)",
            overrides: ComparisonOverrides()
        )
    }

    /// Saves a recent comparison from the start screen.
    func beginSaving(_ recent: RecentComparison) {
        var draft = recent
        draft.id = UUID()
        draft.name = recent.pairTitle
        draft.overrides = ComparisonOverrides()
        savedComparisonDraft = draft
    }

    func editSaved(_ saved: RecentComparison) {
        savedComparisonDraft = saved
    }

    /// Stores the sheet's draft. If this window shows those folders, it now uses the
    /// saved settings (and rescans if they change what is compared).
    func commitSavedComparison(_ draft: RecentComparison) {
        var saved = draft
        if saved.overrides?.isEmpty == true { saved.overrides = nil }
        settings.saveComparison(saved)
        savedComparisonDraft = nil
        let left = (isFileComparison ? leftFileURL : leftFolderURL)?.path(percentEncoded: false)
        let right = (isFileComparison ? rightFileURL : rightFolderURL)?.path(percentEncoded: false)
        if activeSavedID == saved.id || (left == saved.leftPath && right == saved.rightPath) {
            activeSavedID = saved.id
            scanConfigurationDidChange()
            moveDetectionSettingDidChange()
        }
    }

    // MARK: - Two files

    /// File → Compare Files…: one panel for both files, or a second one if only one is picked.
    func chooseFiles() async {
        guard canChangeFolders else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.title = String(localized: "Compare Files")
        panel.message = String(localized: "Select two files to compare, or one to choose the other next.")
        panel.prompt = String(localized: "Compare", comment: "Button of the panel that chooses files to compare")
        guard await run(panel) == .OK else { return }
        let urls = panel.urls
        if urls.count >= 2 {
            openFiles(left: urls[0], right: urls[1])
        } else if let first = urls.first {
            await chooseFile(toCompareWith: first)
        }
    }

    /// Asks for the file to compare `left` with.
    func chooseFile(toCompareWith left: URL) async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.title = String(localized: "Compare “\(left.lastPathComponent)” With")
        panel.prompt = String(localized: "Compare", comment: "Button of the panel that chooses files to compare")
        panel.directoryURL = left.deletingLastPathComponent()
        guard await run(panel) == .OK, let right = panel.url else { return }
        openFiles(left: left, right: right)
    }

    /// Picks another file for one side of a two-file comparison.
    func chooseFile(for side: Side) async {
        guard canChangeFolders, isFileComparison else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.title = side == .left ? String(localized: "Choose Left File") : String(localized: "Choose Right File")
        panel.directoryURL = fileURL(for: side)?.deletingLastPathComponent()
        guard await run(panel) == .OK, let url = panel.url else { return }
        let other = fileURL(for: side.opposite)
        if let other {
            openFiles(left: side == .left ? url : other, right: side == .left ? other : url)
        }
    }

    private func run(_ panel: NSOpenPanel) async -> NSApplication.ModalResponse {
        if let window = NSApp.keyWindow {
            return await panel.beginSheetModal(for: window)
        }
        return panel.runModal()
    }

    func openFiles(left: URL, right: URL) {
        guard canChangeFolders else { return }
        guard editSession == nil else {
            requestLeavingEdits { [weak self] in self?.openFiles(left: left, right: right) }
            return
        }
        if left.standardizedFileURL.path(percentEncoded: false) == right.standardizedFileURL.path(percentEncoded: false) {
            alert = AlertMessage(
                title: String(localized: "Same File"),
                message: String(localized: "Choose two different files to compare.")
            )
            return
        }
        inheritedAccesses = []
        adoptFiles(left: left, right: right)
    }

    private func adoptFiles(left: URL, right: URL, saved: UUID? = nil) {
        activeSavedID = saved
        leftAccess = SecurityScopedAccess(url: left)
        rightAccess = SecurityScopedAccess(url: right)
        comparisonKind = .files
        leftFileURL = left
        rightFileURL = right
        leftFolderURL = left.deletingLastPathComponent()
        rightFolderURL = right.deletingLastPathComponent()
        folderPairDidChange()
    }

    private func leaveFileComparison() {
        comparisonKind = .folders
        leftFileURL = nil
        rightFileURL = nil
    }

    /// Items dropped on the start screen: two files or two folders fill both sides; one
    /// folder fills `side`; one file asks for the file to compare it with.
    @discardableResult
    func openDropped(_ urls: [URL], on side: Side) -> Bool {
        guard canChangeFolders, var first = urls.first else { return false }
        let isFolder = { (url: URL) in !FilePairScanner.isFile(url) }
        if urls.count >= 2 {
            var second = urls[1]
            // The first in the selection goes left; holding Option swaps them.
            if NSEvent.modifierFlags.contains(.option) { swap(&first, &second) }
            switch (isFolder(first), isFolder(second)) {
            case (false, false):
                openFiles(left: first, right: second)
            case (true, true):
                guard editSession == nil else { return false }
                inheritedAccesses = []
                adoptFolders(left: first, right: second)
            default:
                alert = AlertMessage(
                    title: String(localized: "Can’t Compare a File with a Folder"),
                    message: String(localized: "Drop two folders, or two files.")
                )
                return false
            }
            return true
        }
        if isFolder(first) {
            setFolder(first, for: side)
        } else if isFileComparison, let other = fileURL(for: side.opposite) {
            openFiles(left: side == .left ? first : other, right: side == .left ? other : first)
        } else {
            Task { await chooseFile(toCompareWith: first) }
        }
        return true
    }

    private func rescanFiles() {
        guard let left = leftFileURL, let right = rightFileURL else { return }
        scanTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration
        let configuration = effectiveScanConfiguration
        scanConfiguration = configuration
        let isInitialScan = !hasScanned
        let start = ContinuousClock.now
        isScanning = true
        scanProgress = ScanProgress(phase: .comparing)
        scanTask = Task { [weak self] in
            do {
                let node = try await FilePairScanner.node(left: left, right: right, options: configuration.options)
                guard let self, self.scanGeneration == generation else { return }
                self.scanIssues = []
                self.finishScan([node], isInitialScan: isInitialScan, duration: ContinuousClock.now - start)
                if self.selectedIDs != [node.id] { self.select(nodeID: node.id) }
            } catch {
                guard let self, self.scanGeneration == generation else { return }
                self.isScanning = false
                guard !(error is CancellationError) else { return }
                self.alert = AlertMessage(title: String(localized: "Couldn’t Compare Files"), message: error.localizedDescription)
            }
        }
    }

    /// Swaps the folders and mirrors the existing results instead of rescanning.
    func swapFolders() {
        guard canChangeFolders else { return }
        guard editSession == nil else {
            requestLeavingEdits { [weak self] in self?.swapFolders() }
            return
        }
        guard leftFolderURL != nil || rightFolderURL != nil else { return }
        let previousLeft = leftFolderURL
        leftFolderURL = rightFolderURL
        rightFolderURL = previousLeft
        swap(&leftAccess, &rightAccess)
        undoManager?.removeAllActions(withTarget: self)
        if isFileComparison, let left = rightFileURL, let right = leftFileURL {
            // The node is named after the left file: compare again rather than mirror.
            clearSelection()
            hasScanned = false
            leftFileURL = left
            rightFileURL = right
            settings.recordRecentComparison(left: left, right: right, isFiles: true)
            rescan()
            return
        }

        if let left = leftFolderURL, let right = rightFolderURL {
            settings.recordRecentComparison(left: left, right: right)
        }
        guard hasScanned, !isScanning else {
            rescan()
            return
        }

        // In-flight refreshes were computed for the old orientation.
        scanGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        moveTask?.cancel()
        moves = moves.mirrored()
        applyTree(DiffTree.mirrored(rootNodes), changedPaths: [""], detectMoves: false)
        restartWatchers()
        drainRefreshQueue()
    }

    // MARK: - Scanning

    /// Rescans everything, re-reading every file instead of trusting remembered results.
    func rescanIgnoringCache() {
        guard let left = leftFolderURL, let right = rightFolderURL else { return }
        scanTask?.cancel()
        let scanner = self.scanner
        Task { [weak self] in
            await scanner.clearCaches(leftRoot: left, rightRoot: right)
            self?.rescan()
        }
    }

    func rescan() {
        if isFileComparison {
            rescanFiles()
            return
        }
        guard let left = leftFolderURL, let right = rightFolderURL else { return }
        scanTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        moveTask?.cancel()
        pendingRefreshPaths.removeAll()
        scanGeneration += 1
        scanStartEventID = FolderWatcher.currentEventID
        let generation = scanGeneration
        let configuration = effectiveScanConfiguration
        scanConfiguration = configuration
        let rules = configuration.rules
        self.rules = rules
        let isInitialScan = !hasScanned
        let start = ContinuousClock.now
        logger.info("Scanning \(left.path(percentEncoded: false), privacy: .private) vs \(right.path(percentEncoded: false), privacy: .private)")

        LongOperations.shared.cancel(scanActivity)
        let activity = LongOperations.shared.begin(.scan, model: self)
        scanActivity = activity
        let reportProgress: FolderScanner.ProgressHandler = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.scanGeneration == generation, self.isScanning else { return }
                self.scanProgress = progress
                let fraction = progress.phase == .comparing && progress.filesToCompare > 0
                    ? Double(progress.filesCompared) / Double(progress.filesToCompare) : nil
                LongOperations.shared.update(activity, fraction: fraction)
            }
        }

        isScanning = true
        scanProgress = ScanProgress(phase: .enumerating)
        scanTask = Task { [weak self, scanner] in
            do {
                let outcome = try await scanner.scan(
                    leftRoot: left,
                    rightRoot: right,
                    rules: rules,
                    options: configuration.options,
                    progress: reportProgress
                )
                guard let self, self.scanGeneration == generation else {
                    LongOperations.shared.cancel(activity)
                    return
                }
                self.scanIssues = outcome.issues
                self.finishScan(outcome.nodes, isInitialScan: isInitialScan, duration: ContinuousClock.now - start)
                LongOperations.shared.end(
                    activity,
                    title: String(localized: "Comparison finished", comment: "Notification after a long scan"),
                    body: "\(self.windowName) · " + String(localized: "\(self.summary.differences) differences", comment: "Notification after a long scan")
                )
            } catch {
                guard let self, self.scanGeneration == generation else {
                    LongOperations.shared.cancel(activity)
                    return
                }
                self.isScanning = false
                if !(error is CancellationError) {
                    self.logger.error("Scan failed: \(error.localizedDescription, privacy: .public)")
                    self.alert = AlertMessage(title: String(localized: "Scan Failed"), message: error.localizedDescription)
                    LongOperations.shared.end(activity, title: String(localized: "Comparison couldn’t finish", comment: "Notification after a long scan failed"), body: self.windowName)
                } else {
                    LongOperations.shared.cancel(activity)
                }
            }
        }
    }

    func cancelScan() {
        guard isScanning else { return }
        LongOperations.shared.cancel(scanActivity)
        scanTask?.cancel()
        scanTask = nil
        scanGeneration += 1
        isScanning = false
    }

    /// Called (debounced) when ignore patterns or comparison options change.
    func scanConfigurationDidChange() {
        guard hasBothFolders, effectiveScanConfiguration != scanConfiguration else { return }
        rescan()
    }

    func watchSettingDidChange() {
        restartWatchers()
    }

    func moveDetectionSettingDidChange() {
        scheduleMoveDetection(after: .zero)
    }

    private func finishScan(_ nodes: [DiffNode], isInitialScan: Bool, duration: Duration) {
        isScanning = false
        hasScanned = true
        lastScanDuration = duration
        logger.info("Scan finished in \(duration.formatted(), privacy: .public): \(nodes.count) top-level items, \(self.scanIssues.count) issues")
        if isInitialScan {
            // Open folders that exist on both sides and contain differences; folders that
            // exist on one side only stay collapsed as a single unit.
            let differences = DiffSummary(nodes: nodes).differences
            var paths = Set<String>()
            DiffTree.forEachDepthFirst(nodes) { node in
                guard node.isDirectory, node.status == .modified, !node.hasKindMismatch else { return }
                if differences <= Self.autoExpandLimit || !node.relativePath.contains("/") {
                    paths.insert(node.id)
                }
            }
            expandedPaths = paths
        }
        applyTree(nodes, changedPaths: [""], detectMoves: true)
        // Files can change while a long scan runs, after they were read: the watchers replay
        // everything since the scan started.
        restartWatchers(since: scanStartEventID)
        scanStartEventID = nil
        drainRefreshQueue()
    }

    /// Installs a new tree and updates everything derived from it.
    /// `changedPaths` containing `""` means the whole tree changed.
    func applyTree(_ nodes: [DiffNode], changedPaths: [String], detectMoves: Bool) {
        let previousNodes = rootNodes
        rootNodes = nodes
        moves = validMoves(moves, in: nodes)
        var count = 0
        var order: [String] = []
        DiffTree.forEachDepthFirst(nodes) { node in
            count += 1
            if (!node.isDirectory || node.hasKindMismatch) && node.status.isDifference {
                order.append(node.id)
            }
        }
        nodeCount = count
        changedFileOrder = order
        changedFileIndex = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        recomputeSummary()
        rebuildSidebar()
        refreshSelection(changedPaths: changedPaths)
        replanOpenBatchSync()
        // Changes that can't create or remove a possible move (edits of files on both sides)
        // leave a running detection alone: on large, busy folders restarting it on every
        // change could keep it from ever finishing.
        if detectMoves, changedPaths == [""] || Self.affectsMoveCandidates(changedPaths, old: previousNodes, new: nodes) {
            scheduleMoveDetection(after: changedPaths == [""] ? .zero : .milliseconds(400))
        }
    }

    /// Keeps an open Sync sheet's dry run in step with the folders: it shows (and the sync
    /// runs) what is on disk now. Bursts of changes are planned once; ticks are kept.
    private func replanOpenBatchSync() {
        guard let session = batchSync, !session.isRunning, session.result == nil else { return }
        scheduleBatchPlan(after: .milliseconds(300))
    }

    private func recomputeSummary() {
        var newSummary = DiffSummary(nodes: rootNodes)
        newSummary.apply(moves, in: rootNodes)
        summary = newSummary
    }

    /// Re-resolves the selection against the current tree and reloads the diff if needed.
    private func refreshSelection(changedPaths: [String]) {
        let existing = selectedIDs.filter { DiffTree.node(at: $0, in: rootNodes) != nil }
        if existing != selectedIDs { selectedIDs = existing }

        guard let selected = selectedNode else { return }
        guard let updated = DiffTree.node(at: selected.id, in: rootNodes) else {
            if editSession?.nodeID == selected.id {
                // The edited file is gone (trashed, or removed by another app). Ask about the
                // unsaved edits instead of hiding them behind a cleared selection.
                requestLeavingEdits { [weak self] in self?.clearSelection() }
            } else {
                clearSelection()
            }
            return
        }
        let isAffected = changedPaths.contains { changed in
            changed.isEmpty || activeDiffPaths.contains { DiffTree.isSameOrDescendant($0, of: changed) }
        }
        if updated != selected || isAffected {
            selectedNode = updated
            loadDiff(for: updated, preservePosition: true)
        }
    }

    // MARK: - Partial refresh

    /// Queues paths (relative to the roots) whose tree nodes must be rebuilt.
    func scheduleRefresh(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        if isFileComparison {
            // Paths are relative to folders that aren't scanned: compare the two files again.
            if !isScanning { rescan() }
            return
        }
        pendingRefreshPaths.formUnion(paths)
        drainRefreshQueue()
    }

    private func drainRefreshQueue() {
        guard refreshTask == nil, hasScanned, !isScanning, !pendingRefreshPaths.isEmpty else { return }
        let generation = scanGeneration
        refreshTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.scanGeneration == generation, !self.pendingRefreshPaths.isEmpty {
                let batch = DiffTree.minimalPaths(self.pendingRefreshPaths)
                self.pendingRefreshPaths.removeAll()
                await self.refresh(batch, generation: generation)
            }
            if let self, self.scanGeneration == generation {
                self.refreshTask = nil
            }
        }
    }

    private func refresh(_ paths: [String], generation: Int) async {
        guard let left = leftFolderURL, let right = rightFolderURL, let options = scanConfiguration?.options else { return }
        let rules = self.rules
        var nodes = rootNodes
        var changed: [String] = []
        for path in paths {
            let target = DiffTree.refreshTarget(for: path, in: nodes)
            // `nil` means the item is gone from both sides; an error leaves the tree as is.
            let result: (node: DiffNode?, issues: [ScanIssue])
            do {
                result = try await scanner.scanItem(relativePath: target, leftRoot: left, rightRoot: right, rules: rules, options: options)
            } catch {
                continue
            }
            guard scanGeneration == generation else { return }
            nodes = DiffTree.replacing(path: target, with: result.node, in: nodes)
            scanIssues.removeAll { DiffTree.isSameOrDescendant($0.path, of: target) }
            scanIssues.append(contentsOf: result.issues)
            changed.append(target)
        }
        guard scanGeneration == generation, !changed.isEmpty else { return }
        applyTree(nodes, changedPaths: changed, detectMoves: true)
    }

    // MARK: - File system events

    private func restartWatchers(since eventID: UInt64? = nil) {
        watchers.removeAll()
        hasNetworkFolder = Side.allCases.contains { side in
            guard let root = folderURL(for: side) else { return false }
            return (try? root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
        }
        guard settings.watchForChanges, hasScanned else { return }
        if isFileComparison {
            // A file's parent folder is watched; only events for the two files count.
            for side in Side.allCases {
                guard let file = fileURL(for: side) else { continue }
                let parentPath = FolderWatcher.canonicalPath(file.deletingLastPathComponent().path(percentEncoded: false))
                let watcher = FolderWatcher(path: parentPath, since: eventID) { [weak self] paths, requiresRescan in
                    Task { @MainActor [weak self] in
                        self?.handleFileEvents(paths, requiresRescan: requiresRescan)
                    }
                }
                if let watcher { watchers.append(watcher) }
            }
            return
        }
        for side in Side.allCases {
            guard let root = folderURL(for: side) else { continue }
            let rootPath = FolderWatcher.canonicalPath(root.path(percentEncoded: false))
            let watcher = FolderWatcher(path: rootPath, since: eventID) { [weak self] paths, requiresRescan in
                Task { @MainActor [weak self] in
                    self?.handleFileSystemEvents(paths, rootPath: rootPath, requiresRescan: requiresRescan)
                }
            }
            if let watcher { watchers.append(watcher) }
        }
    }

    /// More changed paths than this (a checkout, an unzip, a formatter run) are handled with
    /// one rescan, which the remembered results make fast; refreshing each path on its own
    /// costs time on the main thread for every one of them.
    private static let maximumIncrementalPaths = 500

    private func handleFileEvents(_ paths: [String], requiresRescan: Bool) {
        guard hasScanned, !watchers.isEmpty, !isScanning else { return }
        let files = Set(Side.allCases.compactMap { fileURL(for: $0) }.map { FolderWatcher.canonicalPath($0.path(percentEncoded: false)) })
        if requiresRescan || paths.contains(where: { files.contains($0.hasSuffix("/") ? String($0.dropLast()) : $0) }) {
            rescan()
        }
    }

    private func handleFileSystemEvents(_ paths: [String], rootPath: String, requiresRescan: Bool) {
        guard hasScanned, !watchers.isEmpty else { return }
        if requiresRescan || paths.count + pendingRefreshPaths.count > Self.maximumIncrementalPaths {
            rescan()
            return
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var relativePaths = Set<String>()
        for path in paths where path.hasPrefix(prefix) {
            var relative = String(path.dropFirst(prefix.count))
            while relative.hasSuffix("/") { relative.removeLast() }
            guard !relative.isEmpty else { continue }

            // Ignore rules changed: what is in the tree at all may change everywhere.
            if rules.respectsGitIgnore && (relative.hasSuffix("/.gitignore") || relative == ".gitignore" || relative == ".git/info/exclude") {
                rescan()
                return
            }
            // Churn inside ignored folders (.git, build output, node_modules) is irrelevant.
            if DiffTree.isInsideIgnoredNode(relative, in: rootNodes) { continue }
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            if rules.matcher.isPathOrAncestorIgnored(relative, isDirectory: isDirectory.boolValue) { continue }
            relativePaths.insert(relative)
        }
        scheduleRefresh(relativePaths)
    }

    // MARK: - Move detection

    /// Whether changes at `paths` touch an item that exists on one side only (before or after
    /// the change), which is what move detection pairs.
    static func affectsMoveCandidates(_ paths: [String], old: [DiffNode], new: [DiffNode]) -> Bool {
        func containsOneSided(_ node: DiffNode) -> Bool {
            if node.status == .leftOnly || node.status == .rightOnly { return true }
            guard node.isDirectory, node.status != .identical, node.status != .ignored else { return false }
            return (node.children ?? []).contains(where: containsOneSided)
        }
        for path in paths {
            if path.isEmpty { return true }
            for tree in [old, new] {
                if let node = DiffTree.node(at: path, in: tree), containsOneSided(node) { return true }
            }
        }
        return false
    }

    func scheduleMoveDetection(after delay: Duration) {
        moveTask?.cancel()
        guard effectiveDetectsMoves, hasScanned, !isFileComparison else {
            if !moves.isEmpty { applyMoves(MoveMap()) }
            isDetectingMoves = false
            moveDetectionProgress = nil
            return
        }
        let nodes = rootNodes
        let generation = scanGeneration
        let method = scanConfiguration?.options.comparisonMethod ?? settings.comparisonMethod
        moveDetectionRun += 1
        let run = moveDetectionRun
        moveTask = Task { [weak self, scanner] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self else { return }
            // However this ends (finished, failed, cancelled, or made stale by a new scan),
            // the spinner goes away unless a newer detection has taken over.
            defer {
                if self.moveDetectionRun == run {
                    self.isDetectingMoves = false
                    self.moveDetectionProgress = nil
                }
            }
            guard !Task.isCancelled, self.scanGeneration == generation else { return }
            self.isDetectingMoves = true
            let report: @Sendable (MoveDetectionProgress) -> Void = { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.isDetectingMoves, self.scanGeneration == generation else { return }
                    self.moveDetectionProgress = progress
                }
            }
            do {
                let detected = try await scanner.detectMoves(in: nodes, method: method, progress: report)
                guard !Task.isCancelled, self.scanGeneration == generation else { return }
                self.isDetectingMoves = false
                self.moveDetectionProgress = nil
                self.applyMoves(self.validMoves(detected, in: self.rootNodes))
            } catch {}
        }
    }

    private func applyMoves(_ newMoves: MoveMap) {
        guard newMoves != moves else { return }
        moves = newMoves
        recomputeSummary()
        rebuildSidebar()
        if let selected = selectedNode {
            let target = comparisonTarget(for: selected)
            if target.paths != activeDiffPaths || target.node != activeDiffNode {
                loadDiff(for: selected, preservePosition: false)
            }
        }
    }

    /// Drops matches whose items are no longer one-sided (the tree changed since detection).
    private func validMoves(_ map: MoveMap, in nodes: [DiffNode]) -> MoveMap {
        guard !map.isEmpty else { return map }
        var result = MoveMap()
        for match in map.allMatches {
            guard DiffTree.node(at: match.leftPath, in: nodes)?.status == .leftOnly,
                  DiffTree.node(at: match.rightPath, in: nodes)?.status == .rightOnly
            else { continue }
            result.insert(match)
        }
        return result
    }
}

//
//  ScaleBenchmarkTests.swift
//  PathDiffTests
//
//  A 150,000-file comparison, as a repeatable benchmark.
//  It is skipped in normal test runs. Measure an optimized build (Debug's -Onone is about
//  20% slower on the first comparison), and run only this suite:
//
//    TEST_RUNNER_PATHDIFF_BENCH=1 xcodebuild test -scheme PathDiff -destination 'platform=macOS' \
//      -derivedDataPath /tmp/pathdiff-bench SWIFT_OPTIMIZATION_LEVEL=-O -only-testing:PathDiffTests/ScaleBenchmarkTests
//
//  Set TEST_RUNNER_PATHDIFF_BENCH_OUT=/some/file.txt to also write the results to a file.
//  It writes about 1.8 GB of temporary files and removes them afterwards (about 90 s in all).
//  Results depend on the Mac and on the files, so compare them with earlier runs of this
//  benchmark on the same Mac rather than with the README's figures.
//

import Foundation
import Testing

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PATHDIFF_BENCH"] == "1"))
struct ScaleBenchmarkTests {
    /// Files present and identical on both sides.
    static let sameFiles = 150_000
    /// Of those, files whose last byte differs on the right (same size, so they must be read).
    static let modifiedFiles = 1_500
    /// Files only on the left, and only on the right.
    static let leftOnlyFiles = 1_500
    static let rightOnlyFiles = 1_500
    /// Files at a different path on each side with the same contents.
    static let movedFiles = 1_500
    static let fileSize = 6_000
    static let filesPerFolder = 500

    private let rules = ScanRules(matcher: IgnoreMatcher(patterns: IgnoreMatcher.defaultPatterns), respectsGitIgnore: false)

    @Test func baseline150k() async throws {
        let fixture = try FolderFixture()
        let cacheDirectory = fixture.root.appending(path: "cache", directoryHint: .isDirectory)
        var report = Report()
        report.line("PathDiff scale benchmark, \(Self.versionString)")
        report.line("\(ProcessInfo.processInfo.activeProcessorCount) cores, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        let generation = try measure { try Self.generate(in: fixture) }
        report.line("Generated \(Self.sameFiles + Self.leftOnlyFiles + Self.movedFiles) left and \(Self.sameFiles + Self.rightOnlyFiles + Self.movedFiles) right files of \(Self.fileSize) bytes in \(generation.formatted)")
        report.line("Note: the files were just written, so they are in the page cache (a warm first scan).")

        // First comparison: nothing remembered.
        let scanner = FolderScanner(cacheDirectory: cacheDirectory)
        var outcome: ScanOutcome?
        let first = try await measureAsync {
            outcome = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions())
        }
        let nodes = try #require(outcome?.nodes)
        var summary = DiffSummary(nodes: nodes)
        report.line("First comparison: \(first.formatted)")

        // Refresh: same scanner, results in memory.
        let refresh = try await measureAsync {
            _ = try await scanner.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions())
        }
        report.line("Refresh (results in memory): \(refresh.formatted)")

        // Reopening after relaunch: a new scanner that loads the results saved on disk.
        try await waitForSavedResults(at: ComparisonCacheStore(directory: cacheDirectory).fileURL(leftRoot: fixture.left, rightRoot: fixture.right, options: DiffOptions()))
        let reopened = FolderScanner(cacheDirectory: cacheDirectory)
        let reopen = try await measureAsync {
            _ = try await reopened.scan(leftRoot: fixture.left, rightRoot: fixture.right, rules: rules, options: DiffOptions())
        }
        report.line("Reopen (results loaded from disk): \(reopen.formatted)")

        // Move detection (SHA-256 of left-only and right-only files).
        var moves = MoveMap()
        let detection = try await measureAsync {
            moves = try await scanner.detectMoves(in: nodes)
        }
        summary.apply(moves, in: nodes)
        report.line("Move detection: \(detection.formatted), \(moves.fileMoveCount) moves found")

        // Sync planning for a mirror with moves (the sheet's dry run).
        var options = BatchSyncOptions()
        options.deleteExtras = true
        var plan = BatchSyncPlan()
        let planning = measure {
            plan = BatchSyncPlanner.plan(scope: nil, tree: nodes, moves: moves, options: options, leftRoot: fixture.left, rightRoot: fixture.right)
        }
        report.line("Mirror plan with moves: \(planning.formatted), \(plan.operations.count) operations")

        report.line("Totals: \(summary.modified) modified, \(summary.leftOnly) left only, \(summary.rightOnly) right only")
        report.finish()

        #expect(summary.modified == Self.modifiedFiles)
        #expect(moves.fileMoveCount == Self.movedFiles)
    }

    // MARK: Fixture

    private static var versionString: String {
        let info = Bundle(for: ProgressReporter.self).infoDictionary ?? [:]
        return "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))"
    }

    private static func generate(in fixture: FolderFixture) throws {
        var bytes = [UInt8](repeating: 0, count: fileSize)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7) }

        func contents(_ seed: Int, lastByte: UInt8? = nil) -> Data {
            var copy = bytes
            withUnsafeBytes(of: UInt64(seed).littleEndian) { stamp in
                for (offset, byte) in stamp.enumerated() { copy[offset] = byte }
            }
            if let lastByte { copy[copy.count - 1] = lastByte }
            return Data(copy)
        }
        var createdFolders = Set<URL>()
        func write(_ data: Data, to url: URL) throws {
            let folder = url.deletingLastPathComponent()
            if createdFolders.insert(folder).inserted {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try data.write(to: url)
        }
        func path(_ group: String, _ index: Int) -> String {
            "\(group)/d\(index / (filesPerFolder * 10))/s\(index / filesPerFolder % 10)/file\(index).dat"
        }

        for index in 0..<sameFiles {
            let data = contents(index)
            try write(data, to: fixture.url(.left, path("same", index)))
            let isModified = index % (sameFiles / modifiedFiles) == 0
            try write(isModified ? contents(index, lastByte: data.last! &+ 1) : data, to: fixture.url(.right, path("same", index)))
        }
        for index in 0..<leftOnlyFiles {
            try write(contents(1_000_000 + index), to: fixture.url(.left, path("leftonly", index)))
        }
        for index in 0..<rightOnlyFiles {
            try write(contents(2_000_000 + index), to: fixture.url(.right, path("rightonly", index)))
        }
        for index in 0..<movedFiles {
            let data = contents(3_000_000 + index)
            try write(data, to: fixture.url(.left, path("old", index)))
            try write(data, to: fixture.url(.right, "new/m\(index / filesPerFolder)/moved\(index).dat"))
        }
    }

    private func waitForSavedResults(at url: URL) async throws {
        var lastSize = -1
        for _ in 0..<300 {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            if size > 0, size == lastSize { return }
            lastSize = size
            try await Task.sleep(for: .milliseconds(200))
        }
        throw TimeoutError(what: "saved comparison results")
    }

    // MARK: Timing

    private struct Timing {
        let duration: Duration
        var formatted: String {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            return seconds < 1 ? String(format: "%.0f ms", seconds * 1000) : String(format: "%.2f s", seconds)
        }
    }

    private func measure(_ work: () throws -> Void) rethrows -> Timing {
        let clock = ContinuousClock()
        return Timing(duration: try clock.measure(work))
    }

    private func measureAsync(_ work: () async throws -> Void) async rethrows -> Timing {
        let clock = ContinuousClock()
        let start = clock.now
        try await work()
        return Timing(duration: clock.now - start)
    }

    private struct Report {
        private var lines: [String] = []

        mutating func line(_ text: String) {
            lines.append(text)
            print(text)
        }

        func finish() {
            guard let path = ProcessInfo.processInfo.environment["PATHDIFF_BENCH_OUT"], !path.isEmpty else { return }
            try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

//
//  AccessibilityTests.swift
//  PathDiffTests
//
//  What VoiceOver reads for diff rows.
//

import Foundation
import Testing

@Suite("Accessibility")
@MainActor
struct AccessibilityTests {
    private func line(
        _ type: LineDiffType, left: (Int, String)? = nil, right: (Int, String)? = nil
    ) -> LineDiff {
        LineDiff(
            id: 0, leftLineNumber: left?.0, rightLineNumber: right?.0,
            leftContent: left?.1, rightContent: right?.1,
            type: type, hunkIndex: type == .unchanged ? nil : 0
        )
    }

    @Test func sideBySideRowsSayWhatChanged() {
        #expect(DiffAccessibility.label(for: line(.unchanged, left: (4, "let a = 1"), right: (4, "let a = 1")))
            == "Line 4: let a = 1")
        #expect(DiffAccessibility.label(for: line(.unchanged, left: (4, "x"), right: (9, "x")))
            == "Left line 4, right line 9: x")
        #expect(DiffAccessibility.label(for: line(.deleted, left: (5, "old"))) == "Removed. Left line 5: old")
        #expect(DiffAccessibility.label(for: line(.added, right: (6, "new"))) == "Added. Right line 6: new")
        #expect(DiffAccessibility.label(for: line(.modified, left: (7, "a = 1"), right: (8, "a = 2")))
            == "Changed. Left line 7: a = 1. Right line 8: a = 2.")
    }

    @Test func unifiedRowsReadOneSide() {
        let changed = line(.modified, left: (7, "a = 1"), right: (8, "a = 2"))
        #expect(DiffAccessibility.label(for: changed, part: .removed) == "Removed. Left line 7: a = 1")
        #expect(DiffAccessibility.label(for: changed, part: .added) == "Added. Right line 8: a = 2")
        #expect(DiffAccessibility.label(for: line(.unchanged, left: (1, "x"), right: (1, "x")), part: .context) == "Line 1: x")
    }

    @Test func blankAndLongLines() {
        #expect(DiffAccessibility.label(for: line(.added, right: (3, "   "))) == "Added. Right line 3: blank")
        #expect(DiffAccessibility.label(for: line(.added, right: (3, ""))) == "Added. Right line 3: blank")
        let long = String(repeating: "x", count: 5000)
        let spoken = DiffAccessibility.spoken(long)
        #expect(spoken.count == DiffAccessibility.maximumSpokenLength + 1)
        #expect(spoken.hasSuffix("…"))
    }

    @Test func findMatchesAreReported() {
        #expect(DiffAccessibility.findValue(.none) == "")
        var highlights = RowFindHighlights()
        highlights.right = [0..<2]
        #expect(DiffAccessibility.findValue(highlights) == "Match")
        highlights.current = (.right, 0..<2)
        #expect(DiffAccessibility.findValue(highlights) == "Current match")
    }

    /// Announcements are skipped without an application or VoiceOver (as in tests).
    @Test func announcingWithoutVoiceOverDoesNothing() {
        AccessibilityAnnouncer.announce("Change 1 of 2")
        AccessibilityAnnouncer.announce(nil)
    }
}

//
//  DiffAccessibility.swift
//  PathDiff
//

import AppKit

/// What VoiceOver reads for the diff: one element per row, saying what changed, the line
/// numbers and the text.
enum DiffAccessibility {
    /// VoiceOver can be stopped at any time, but a minified file can have a line of a
    /// megabyte; longer lines are cut here.
    static let maximumSpokenLength = 600

    /// A side-by-side row: both sides when it changed, the text once when it didn't.
    static func label(for line: LineDiff) -> String {
        let left = line.leftLineNumber.flatMap { number in line.leftContent.map { (number, spoken($0)) } }
        let right = line.rightLineNumber.flatMap { number in line.rightContent.map { (number, spoken($0)) } }
        switch (line.type, left, right) {
        case (.modified, let left?, let right?):
            return String(localized: "Changed. Left line \(left.0): \(left.1). Right line \(right.0): \(right.1).",
                          comment: "VoiceOver: a changed line; the line numbers and text of both sides")
        case (.unchanged, let left?, let right?):
            return unchanged(left: left.0, right: right.0, text: left.1)
        case (_, let left?, nil):
            return removed(line: left.0, text: left.1)
        case (_, nil, let right?):
            return added(line: right.0, text: right.1)
        case (_, let left?, let right?):
            return unchanged(left: left.0, right: right.0, text: left.1)
        case (_, nil, nil):
            return ""
        }
    }

    /// One line of the unified layout.
    static func label(for line: LineDiff, part: UnifiedPart) -> String {
        switch part {
        case .removed:
            guard let number = line.leftLineNumber, let text = line.leftContent else { return "" }
            return removed(line: number, text: spoken(text))
        case .added:
            guard let number = line.rightLineNumber, let text = line.rightContent else { return "" }
            return added(line: number, text: spoken(text))
        case .context:
            return label(for: line)
        }
    }

    /// Whether the row holds find matches, and whether one of them is the current match.
    static func findValue(_ highlights: RowFindHighlights) -> String {
        if highlights.current != nil {
            return String(localized: "Current match", comment: "VoiceOver: this diff line holds the current Find match")
        }
        if !highlights.left.isEmpty || !highlights.right.isEmpty {
            return String(localized: "Match", comment: "VoiceOver: this diff line holds a Find match")
        }
        return ""
    }

    /// The text as spoken: blank lines said as such, very long lines cut.
    static func spoken(_ text: String) -> String {
        if text.allSatisfy(\.isWhitespace) {
            return String(localized: "blank", comment: "VoiceOver: an empty or whitespace-only line, read as “Line 12: blank”")
        }
        guard text.count > maximumSpokenLength else { return text }
        return String(text.prefix(maximumSpokenLength)) + "…"
    }

    private static func unchanged(left: Int, right: Int, text: String) -> String {
        if left == right {
            return String(localized: "Line \(left): \(text)", comment: "VoiceOver: an unchanged line; its number and text")
        }
        return String(localized: "Left line \(left), right line \(right): \(text)",
                      comment: "VoiceOver: an unchanged line that has a different number on each side")
    }

    private static func removed(line: Int, text: String) -> String {
        String(localized: "Removed. Left line \(line): \(text)", comment: "VoiceOver: a line only on the left side")
    }

    private static func added(line: Int, text: String) -> String {
        String(localized: "Added. Right line \(line): \(text)", comment: "VoiceOver: a line only on the right side")
    }
}

/// Speaks short status changes (a Find result, the change moved to) when VoiceOver is on.
@MainActor
enum AccessibilityAnnouncer {
    static func announce(_ text: String?) {
        // Tests run without an application object.
        guard let text, !text.isEmpty, NSApp != nil, NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }
}

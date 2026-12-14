//
//  ExternalOpening.swift
//  PathDiff
//

import AppKit
import SwiftUI

/// Comparisons asked for from outside a window: Open With and the Dock icon, the Finder
/// Services menu and Shortcuts. Each opens in an empty window, or a new one.
final class ExternalOpenRouter {
    static let shared = ExternalOpenRouter()

    private var openWindow: OpenWindowAction?
    /// Requests that arrived before the first window appeared.
    private var pending: [ComparisonRequest] = []

    /// A request for one or two dropped or opened items. Two folders or two files compare
    /// at once; one item fills the left side (a file then asks for the other one).
    static func request(for urls: [URL]) -> ComparisonRequest? {
        let items = Array(urls.filter(\.isFileURL).prefix(2))
        guard let first = items.first, let leftBookmark = BookmarkStore.bookmark(for: first) else { return nil }
        let firstIsFile = FilePairScanner.isFile(first)
        guard items.count == 2 else {
            return ComparisonRequest(leftBookmark: leftBookmark, rightBookmark: Data(), kind: firstIsFile ? .files : .folders)
        }
        let second = items[1]
        guard FilePairScanner.isFile(second) == firstIsFile, let rightBookmark = BookmarkStore.bookmark(for: second) else { return nil }
        return ComparisonRequest(leftBookmark: leftBookmark, rightBookmark: rightBookmark, kind: firstIsFile ? .files : .folders)
    }

    func open(_ urls: [URL]) {
        guard let request = Self.request(for: urls) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Can’t Compare These Items")
            alert.informativeText = String(localized: "Choose two folders, two files, or one of either.")
            alert.runModal()
            return
        }
        open(request)
    }

    func open(_ request: ComparisonRequest) {
        NSApp?.activate()
        if let model = DiffViewModel.emptyWindowModel() {
            model.window?.makeKeyAndOrderFront(nil)
            model.open(request)
        } else if let openWindow {
            openWindow(value: request)
        } else {
            pending.append(request)
        }
    }

    /// Called as a window appears: it takes the first waiting request, if any, and later
    /// requests open new windows.
    func register(_ openWindow: OpenWindowAction) -> ComparisonRequest? {
        self.openWindow = openWindow
        guard !pending.isEmpty else { return nil }
        let first = pending.removeFirst()
        let rest = pending
        pending = []
        for request in rest { openWindow(value: request) }
        return first
    }
}

/// "Compare with PathDiff" in the Services menu (the Finder's Control-click menu and Finder ▸ Services).
final class ServicesProvider: NSObject {
    @objc func compareItems(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard (1...2).contains(urls.count) else {
            error.pointee = String(localized: "Select one or two folders, or one or two files.") as NSString
            return
        }
        ExternalOpenRouter.shared.open(urls)
    }
}

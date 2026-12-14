//
//  BookmarkStore.swift
//  PathDiff
//

import Foundation

/// A previously compared folder pair, persisted with security-scoped bookmarks so the
/// sandboxed app can reopen it after relaunch.
nonisolated struct RecentComparison: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var leftPath: String
    var rightPath: String
    var leftBookmark: Data
    var rightBookmark: Data
    var lastOpened: Date
    /// Two files rather than two folders (`nil` in entries saved before 1.1).
    var isFiles: Bool?
    /// Saved comparisons: the name given, and the settings used instead of the app's.
    var name: String?
    var overrides: ComparisonOverrides?

    var leftName: String { (leftPath as NSString).lastPathComponent }
    var rightName: String { (rightPath as NSString).lastPathComponent }
    var pairTitle: String { "\(leftName) ↔ \(rightName)" }
    var title: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? pairTitle }
}

nonisolated enum BookmarkStore {
    /// Creates an app-scoped, security-scoped bookmark (requires the
    /// `com.apple.security.files.bookmarks.app-scope` entitlement).
    static func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Resolves without user interface. Unless `allowsMounting`, a bookmark to a volume
    /// that isn't mounted (a disconnected server or drive) fails instead of blocking while
    /// the system tries to mount it.
    static func resolve(_ data: Data, allowsMounting: Bool = false) -> URL? {
        var isStale = false
        var options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        if !allowsMounting { options.insert(.withoutMounting) }
        return try? URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    /// Resolves, and when the bookmark is stale (the folder was renamed or moved, or its
    /// volume remounted) also returns a fresh bookmark to store in its place.
    static func resolveRefreshing(_ data: Data, allowsMounting: Bool = false) -> (url: URL, fresh: Data?)? {
        var isStale = false
        var options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        if !allowsMounting { options.insert(.withoutMounting) }
        guard let url = try? URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale) else { return nil }
        guard isStale else { return (url, nil) }
        // A new security-scoped bookmark can only be made while the old one grants access.
        let access = SecurityScopedAccess(url: url)
        let fresh = withExtendedLifetime(access) { bookmark(for: url) }
        return (url, fresh)
    }
}

/// Keeps a security-scoped resource accessible for as long as the object is alive.
nonisolated final class SecurityScopedAccess: Sendable {
    let url: URL
    private let didStart: Bool

    init(url: URL) {
        self.url = url
        self.didStart = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if didStart { url.stopAccessingSecurityScopedResource() }
    }
}

/// Asks for a new window comparing two specific folders (e.g. a moved folder and its new
/// location). Bookmarks keep sandbox access when the window is restored after relaunch.
nonisolated struct ComparisonRequest: Codable, Hashable, Sendable {
    let leftBookmark: Data
    let rightBookmark: Data
    /// `nil` (requests encoded before 1.1, kept by window restoration) means folders.
    var kind: ComparisonKind? = nil
}

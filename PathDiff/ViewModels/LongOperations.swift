//
//  LongOperations.swift
//  PathDiff
//

import AppKit
import OSLog
import UserNotifications

/// Long scans and syncs: progress on the Dock icon while they run, and a notification when
/// one finishes while PathDiff is in the background.
///
/// Notification permission is asked the first time a long operation finishes in the
/// background, never at launch. Notifications are local: nothing leaves the Mac.
@MainActor
final class LongOperations: NSObject, UNUserNotificationCenterDelegate {
    static let shared = LongOperations()

    enum Kind {
        case scan
        case sync
    }

    struct Activity: Hashable {
        fileprivate let id: UUID
    }

    private struct Entry {
        let kind: Kind
        let start: ContinuousClock.Instant
        var fraction: Double?
        weak var model: DiffViewModel?
    }

    /// Scans show on the Dock, and notify, only once they take this long. Syncs always show.
    static let threshold = Duration.seconds(10)
    nonisolated private static let windowKey = "PathDiffWindow"

    private var entries: [UUID: Entry] = [:]
    private var dockView: DockProgressView?
    private let logger = Logger(subsystem: "com.openappbox.pathdiff", category: "Notifications")

    /// Receives notification clicks. Call once at launch.
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func begin(_ kind: Kind, model: DiffViewModel) -> Activity {
        let activity = Activity(id: UUID())
        entries[activity.id] = Entry(kind: kind, start: .now, fraction: kind == .sync ? 0 : nil, model: model)
        updateDock()
        return activity
    }

    func update(_ activity: Activity?, fraction: Double?) {
        guard let activity, entries[activity.id] != nil else { return }
        entries[activity.id]?.fraction = fraction
        updateDock()
    }

    /// Ends without notifying (cancelled, or replaced by a new scan).
    func cancel(_ activity: Activity?) {
        guard let activity else { return }
        entries[activity.id] = nil
        updateDock()
    }

    /// Ends, and notifies if it took long and PathDiff isn't the active app.
    func end(_ activity: Activity?, title: String, body: String) {
        guard let activity, let entry = entries.removeValue(forKey: activity.id) else { return }
        updateDock()
        // No app object when running in a test runner.
        guard let app = NSApp, ContinuousClock.now - entry.start >= Self.threshold, !app.isActive else { return }
        notify(title: title, body: body, model: entry.model)
    }

    // MARK: Dock

    private func updateDock() {
        let now = ContinuousClock.now
        let shown = entries.values.filter { $0.kind == .sync || now - $0.start >= Self.threshold }
        guard let tile = NSApp?.dockTile else { return }   // none in a test runner
        guard !shown.isEmpty else {
            if dockView != nil {
                dockView = nil
                tile.contentView = nil
                tile.display()
            }
            return
        }
        let fraction = shown.reduce(0) { $0 + ($1.fraction ?? 0) } / Double(shown.count)
        if dockView == nil {
            let view = DockProgressView(frame: NSRect(origin: .zero, size: tile.size))
            dockView = view
            tile.contentView = view
        }
        // Redraw only when the bar visibly moves.
        guard let dockView, abs(dockView.fraction - fraction) >= 0.005 || dockView.fraction == -1 else { return }
        dockView.fraction = fraction
        tile.display()
    }

    // MARK: Notifications

    private func notify(title: String, body: String, model: DiffViewModel?) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let model { content.userInfo = [Self.windowKey: model.instanceID.uuidString] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let logger = logger
        Task {
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined:
                guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            case .denied:
                return
            default:
                break
            }
            do {
                try await center.add(request)
            } catch {
                logger.error("Couldn’t post a notification: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// A click brings the notification's window to the front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.content.userInfo[Self.windowKey] as? String
        await MainActor.run {
            NSApp?.activate()
            if let id, let uuid = UUID(uuidString: id), let window = DiffViewModel.model(withInstanceID: uuid)?.window {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// While PathDiff is active, its windows show the result; banners would only repeat it.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }
}

/// The app icon with a progress bar along its bottom.
private final class DockProgressView: NSView {
    /// -1 until the first value.
    var fraction: Double = -1

    override func draw(_ dirtyRect: NSRect) {
        NSApp?.applicationIconImage?.draw(in: bounds)
        let track = NSRect(x: bounds.width * 0.1, y: bounds.height * 0.08, width: bounds.width * 0.8, height: bounds.height * 0.1)
        let radius = track.height / 2
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        let inset = track.insetBy(dx: 2, dy: 2)
        var filled = inset
        filled.size.width = max(inset.height, inset.width * max(0, min(1, fraction)))
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: filled, xRadius: inset.height / 2, yRadius: inset.height / 2).fill()
    }
}

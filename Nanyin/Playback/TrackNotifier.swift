import AppKit
import ImageIO
import UniformTypeIdentifiers
import UserNotifications

/// Posts a notification when a new song starts while Nanyin is in the
/// background: its name, artist and album, and its cover. Each one replaces
/// the last, so Notification Center keeps one entry, and offers Next.
@MainActor
final class TrackNotifier: NSObject {
    private let player: Player
    private let settings: PlaybackSettings
    private var task: Task<Void, Never>?

    private static let identifier = "now-playing"
    private static let category = "track"
    private static let nextAction = "next"

    init(player: Player, settings: PlaybackSettings) {
        self.player = player
        self.settings = settings
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.category,
                actions: [UNNotificationAction(identifier: Self.nextAction, title: "Next")],
                intentIdentifiers: [])
        ])
    }

    func trackStarted(_ track: CoreTrack) {
        task?.cancel()
        task = nil
        guard settings.notifiesTrackChanges, !NSApp.isActive else { return }
        task = Task {
            let center = UNUserNotificationCenter.current()
            guard await Self.authorized(center) else { return }
            let content = UNMutableNotificationContent()
            content.title = track.name
            content.body = [track.artistNames, track.album].filter { !$0.isEmpty }.joined(separator: " — ")
            content.categoryIdentifier = Self.category
            if let url = track.coverURL,
               let image = await ImageLoader.shared.image(url),
               let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
               let fileURL = await Task.detached(priority: .utility, operation: {
                   Self.writeAttachmentFile(cgImage)
               }).value
            {
                guard !Task.isCancelled, !NSApp.isActive else {
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                if let attachment = try? UNNotificationAttachment(identifier: "cover", url: fileURL) {
                    content.attachments = [attachment]
                } else {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
            // The song changed again, or Nanyin came to the front, meanwhile.
            guard !Task.isCancelled, !NSApp.isActive else { return }
            center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
            try? await center.add(UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
        }
    }

    /// Asks the first time (macOS shows its own prompt), then goes by the
    /// listener's answer in System Settings.
    private static func authorized(_ center: UNUserNotificationCenter) async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert])) ?? false
        default:
            return false
        }
    }

    /// Encodes the cover to a temporary JPEG off the main actor; the system
    /// moves the file into its own store when attaching it.
    private nonisolated static func writeAttachmentFile(_ cgImage: CGImage) -> URL? {
        let url = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID().uuidString).jpg")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }

    private func respond(to action: String) {
        switch action {
        case Self.nextAction:
            player.next()
        case UNNotificationDefaultActionIdentifier:
            AppDelegate.showMainWindow()
        default:
            break
        }
    }
}

/// UserNotifications calls these on its own queue: they must not inherit
/// the class's main-actor isolation (Release builds trap on the check).
extension TrackNotifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        await MainActor.run { respond(to: action) }
    }

    /// Nothing shows while Nanyin is in front: its player bar says it all.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }
}

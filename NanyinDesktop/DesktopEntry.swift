import AppKit

/// What Lody X asks of an app that it loads. Lody X declares the same protocol;
/// the Objective-C runtime matches them by name, so neither needs the other to
/// build. Raise `LodyDesktopInterface` in Info.plist with every change here.
@objc(LodyDesktopApp)
@MainActor
protocol LodyDesktopApp: NSObjectProtocol {
    init()
    /// A new view for a window that is about to open.
    func makeView() -> NSView
    /// Whether that window is in front.
    func setActive(_ isActive: Bool)
    /// The window is gone. The app stays loaded, and may be asked for a view again.
    func windowDidClose()
    /// The host quits.
    func terminate()
}

@objc(NanyinDesktopEntry)
@MainActor
final class DesktopEntry: NSObject, LodyDesktopApp {
    private let app: AppModel
    private let embedding = Embedding()
    private let wakeReconnect = WakeReconnect()

    override required init() {
        // Debug builds only ever show made-up songs, so that trying the
        // desktop never touches a Spotify account.
        #if DEBUG
        app = AppModel(showsDemo: true)
        #else
        app = AppModel()
        #endif
        super.init()
        wakeReconnect.start { [app] in app.handleSystemWake() }
    }

    func makeView() -> NSView {
        let view = GuestView(app: app, embedding: embedding)
        embedding.view = view
        return view
    }

    func setActive(_ isActive: Bool) {
        if embedding.isActive != isActive { embedding.isActive = isActive }
    }

    func windowDidClose() {
        embedding.isActive = false
        embedding.view = nil
        // Covers are quick to load again. Music goes on without its window.
        if !app.player.isPlaying { ImageLoader.shared.clearMemoryCache() }
    }

    func terminate() {
        wakeReconnect.stop()
        app.prepareForTermination()
    }
}

import AppKit
import SwiftUI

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

    override required init() {
        // Debug builds only ever show made-up songs, so that trying the
        // desktop never touches a Spotify account.
        #if DEBUG
        app = AppModel(showsDemo: true)
        #else
        app = AppModel()
        #endif
        super.init()
    }

    func makeView() -> NSView {
        let view = GuestView(embedding: embedding, content: Root(app: app, embedding: embedding))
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

    func terminate() { app.prepareForTermination() }
}

private struct Root: View {
    let app: AppModel
    let embedding: Embedding

    var body: some View {
        MainWindow()
            .environment(app)
            .environment(embedding)
            .environment(\.appearsActive, embedding.isActive)
            .environment(\.colorScheme, .dark)
    }
}

/// Keeps SwiftUI's hands off the host's window: no size limits, no safe area,
/// and no shortcuts while another window is in front.
private final class GuestView: NSView {
    private let embedding: Embedding

    init(embedding: Embedding, content: Root) {
        self.embedding = embedding
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
        appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        embedding.isActive && super.performKeyEquivalent(with: event)
    }
}

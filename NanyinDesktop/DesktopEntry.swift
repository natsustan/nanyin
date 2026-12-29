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
    /// The user quits it, after its window has closed. It stays loaded all the
    /// same, but nothing goes on.
    func quit()
    /// For the menu bar while that window is in front. Asked for whenever the
    /// menu opens or a shortcut is pressed.
    func menuBarMenu() -> NSMenu?
    /// Goes on top of the menu of its icon in the Dock. Asked for whenever that opens.
    func dockMenu() -> NSMenu?
    /// The colors of the host's windows, from top to bottom, by the name of the surface.
    func setTheme(_ theme: [String: [NSColor]])
    /// The host quits, or has uninstalled it and goes on.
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

    func quit() {
        app.player.hush()
        ImageLoader.shared.clearMemoryCache()
    }

    func menuBarMenu() -> NSMenu? { app.playbackMenu(in: embedding) }

    func dockMenu() -> NSMenu? { app.dockMenu() }

    /// What is missing stays as it is in Nanyin.app.
    func setTheme(_ theme: [String: [NSColor]]) {
        func surface(_ name: String, or own: Metal.Surface) -> Metal.Surface {
            // The host's bars look the same in every window. The text on them tells.
            guard let colors = theme[name], colors.count > 1 else { return own }
            return Metal.Surface(active: colors, inactive: colors)
        }
        let own = Metal()
        var metal = Metal(
            toolbar: surface("toolbar", or: own.toolbar), subBar: surface("header", or: own.subBar),
            edge: theme["edge"]?.first ?? own.edge)
        if let texture = theme["texture"]?.first, texture.type == .pattern { metal.texture = texture.patternImage }
        embedding.metal = metal
    }

    func terminate() {
        wakeReconnect.stop()
        app.end()
        ImageLoader.shared.clearMemoryCache()
    }
}

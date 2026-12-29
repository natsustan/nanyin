import AppKit
import Observation

/// Nanyin as a guest: its views sit in a window that another app draws inside
/// its own. Absent from the environment in Nanyin.app.
@MainActor
@Observable
final class Embedding {
    /// Whether that window is the front one. The real window cannot tell.
    var isActive = false
    @ObservationIgnored weak var view: NSView?

    func hasKeyboard(in window: NSWindow) -> Bool {
        isActive && window === view?.window
    }
}

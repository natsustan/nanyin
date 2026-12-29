import AppKit
import SwiftUI

/// The light metal that frames the charcoal library: the toolbar, and the
/// bars above the lists. Nanyin.app has a metal of its own. Inside Lody X it is
/// what the other windows there are made of.
struct Metal: Equatable {
    struct Surface: Equatable {
        /// From top to bottom.
        var active: [NSColor]
        var inactive: [NSColor]
    }

    var toolbar = Surface(active: [Theme.ns(0xDCDCDC), Theme.ns(0xA9A9A9)], inactive: [Theme.ns(0xEDEDED), Theme.ns(0xD3D3D3)])
    var subBar = Surface(active: [Theme.ns(0xC9C9C9), Theme.ns(0x9E9E9E)], inactive: [Theme.ns(0xDEDEDE), Theme.ns(0xC6C6C6)])
    /// Below the toolbar.
    var edge = Theme.ns(0x4E4E4E)
    /// Repeated over the toolbar.
    var texture: NSImage?
}

extension EnvironmentValues {
    @Entry var metal = Metal()
}

/// One of the surfaces, drawn in the metal of the environment.
struct MetalSurface: View {
    let surface: KeyPath<Metal, Metal.Surface>
    var isTextured = false
    @Environment(\.metal) private var metal
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let colors = metal[keyPath: surface]
        LinearGradient(
            colors: (appearsActive ? colors.active : colors.inactive).map(Color.init(nsColor:)),
            startPoint: .top, endPoint: .bottom)
            .overlay {
                if isTextured, let texture = metal.texture {
                    Image(nsImage: texture).resizable(resizingMode: .tile)
                }
            }
    }
}

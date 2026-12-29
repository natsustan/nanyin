import AppKit
import Observation
import SwiftUI

/// Nanyin as a guest: its views sit in a window that another app draws inside
/// its own. Absent from the environment in Nanyin.app.
@MainActor
@Observable
final class Embedding {
    /// What covers Nanyin's window until it is answered.
    struct Sheet {
        let id: UUID
        let view: AnyView
    }

    /// Whether that window is the front one. The real window cannot tell.
    var isActive = false
    /// What the host's own windows are made of.
    var metal = Metal()
    @ObservationIgnored weak var view: NSView?
    @ObservationIgnored private(set) var sheet: Sheet?
    @ObservationIgnored var onSheet: () -> Void = {}

    /// Not while the host asks something: its question has the keyboard then,
    /// and Nanyin's window is still the front one below it.
    func hasKeyboard(in window: NSWindow) -> Bool {
        guard isActive, sheet == nil, let view, window === view.window else { return false }
        guard let focused = window.firstResponder as? NSView else { return true }
        return focused.isDescendant(of: view)
    }

    func show(_ sheet: Sheet) {
        self.sheet = sheet
        onSheet()
    }

    func hide(_ id: UUID) {
        guard sheet?.id == id else { return }
        sheet = nil
        onSheet()
    }
}

/// Closes the sheet that a view is in. `dismiss` only knows the system's.
struct CloseSheet: Equatable {
    var id: UUID?
    var action: @MainActor () -> Void = {}

    @MainActor func callAsFunction() { action() }

    static func == (one: CloseSheet, other: CloseSheet) -> Bool { one.id == other.id }
}

extension EnvironmentValues {
    @Entry var closeSheet = CloseSheet()
}

extension View {
    /// A sheet on Nanyin's window. As a guest that is not a sheet of the real
    /// window, which would block everything else that the host shows there.
    func windowSheet<Item: Identifiable, Sheet: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Sheet
    ) -> some View {
        modifier(WindowSheet(item: item, sheet: content))
    }

    func windowSheet(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> some View) -> some View {
        windowSheet(item: Binding(
            get: { isPresented.wrappedValue ? SoleSheet() : nil },
            set: { isPresented.wrappedValue = $0 != nil }
        )) { _ in content() }
    }
}

private struct SoleSheet: Identifiable {
    let id = 0
}

private struct WindowSheet<Item: Identifiable, Sheet: View>: ViewModifier {
    @Binding var item: Item?
    let sheet: (Item) -> Sheet
    @Environment(Embedding.self) private var embedding: Embedding?
    @State private var id = UUID()

    func body(content: Content) -> some View {
        let close = CloseSheet(id: id) { item = nil }
        if let embedding {
            content
                .onChange(of: item?.id, initial: true) {
                    guard let item else { return embedding.hide(id) }
                    embedding.show(.init(id: id, view: AnyView(sheet(item).environment(\.closeSheet, close))))
                }
                .onDisappear {
                    embedding.hide(id)
                    item = nil
                }
        } else {
            content.sheet(item: $item) { sheet($0).environment(\.closeSheet, close).preferredColorScheme(.dark) }
        }
    }
}

import AppKit
import SwiftUI

/// Keeps SwiftUI's hands off the host's window: no size limits, no safe area,
/// and no shortcuts while another window is in front. Its sheets cover only
/// Nanyin.
final class GuestView: NSView {
    private let app: AppModel
    private let embedding: Embedding
    private var cover: SheetLayer?

    init(app: AppModel, embedding: Embedding) {
        self.app = app
        self.embedding = embedding
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
        appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(rootView: GuestContent(app: app, embedding: embedding, content: MainWindow()))
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        embedding.onSheet = { [weak self] in self?.updateSheet() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard embedding.isActive else { return false }
        return cover.map { $0.performKeyEquivalent(with: event) } ?? super.performKeyEquivalent(with: event)
    }

    private func updateSheet() {
        if let old = cover {
            cover = nil
            // Never taken from whatever the listener has gone on to meanwhile.
            if old.hasKeyboard { window?.makeFirstResponder(self) }
            old.slideOut()
        }
        guard let sheet = embedding.sheet else { return }
        let hosting = NSHostingView(rootView: GuestContent(app: app, embedding: embedding, content: sheet.view))
        hosting.safeAreaRegions = []
        let layer = SheetLayer(sheet: hosting, frame: bounds)
        cover = layer
        addSubview(layer)
        layer.slideIn(takingKeyboard: embedding.isActive)
    }
}

private struct GuestContent<Content: View>: View {
    let app: AppModel
    let embedding: Embedding
    let content: Content

    var body: some View {
        content
            .environment(app)
            .environment(embedding)
            .environment(\.appearsActive, embedding.isActive)
            .environment(\.metal, embedding.metal)
            .environment(\.colorScheme, .dark)
    }
}

/// Holds a sheet above the content that it blocks.
private final class SheetLayer: NSView {
    private let sheet: NSView
    private let shade = NSView()

    init(sheet: NSView, frame: NSRect) {
        self.sheet = sheet
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.masksToBounds = true
        shade.wantsLayer = true
        shade.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        addSubview(shade)
        sheet.setFrameSize(sheet.fittingSize)
        sheet.wantsLayer = true
        sheet.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = .black.withAlphaComponent(0.7)
            shadow.shadowBlurRadius = 14
            shadow.shadowOffset = NSSize(width: 0, height: -4)
            return shadow
        }()
        addSubview(sheet)
        setAccessibilityElement(true)
        setAccessibilityRole(.sheet)
        layoutSheet()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) { layoutSheet() }

    private var restingPlace: NSPoint { NSPoint(x: round((bounds.width - sheet.frame.width) / 2), y: 0) }
    private var hiddenPlace: NSPoint { NSPoint(x: restingPlace.x, y: -sheet.frame.height - 20) }

    private func layoutSheet() {
        shade.frame = bounds
        sheet.setFrameOrigin(restingPlace)
    }

    // MARK: Blocking

    /// On its way out it is no longer in the way.
    private var isLeaving = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isLeaving, let superview, bounds.contains(convert(point, from: superview)) else { return nil }
        let hit = super.hitTest(point)
        return hit === shade ? self : hit ?? self
    }

    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    // MARK: Keyboard

    var hasKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    /// A text field that is being edited hands the keyboard to its editor,
    /// which is inside it. So looking for views is enough.
    private func field(in view: NSView) -> NSView? {
        // Not one further down, where nobody would see what is typed.
        if let field = view as? NSTextField, field.isEditable, !field.visibleRect.isEmpty { return field }
        return view.subviews.lazy.compactMap(field).first
    }

    // MARK: Moving

    private var isStill: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func slideIn(takingKeyboard: Bool) {
        layoutSubtreeIfNeeded()
        if takingKeyboard { window?.makeFirstResponder(field(in: sheet) ?? sheet) }
        guard !isStill, window != nil else { return }
        sheet.setFrameOrigin(hiddenPlace)
        shade.alphaValue = 0
        move(to: restingPlace, shade: 1) {}
    }

    func slideOut() {
        isLeaving = true
        guard !isStill, window != nil else { return removeFromSuperview() }
        move(to: hiddenPlace, shade: 0) { [weak self] in self?.removeFromSuperview() }
    }

    private func move(to place: NSPoint, shade alpha: CGFloat, _ completion: @escaping @MainActor @Sendable () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            sheet.animator().setFrameOrigin(place)
            shade.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated(completion)
        }
    }
}

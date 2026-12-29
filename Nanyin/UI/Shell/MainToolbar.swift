import NanyinKit
import SwiftUI

/// The unified metal title bar and toolbar: traffic lights and the window
/// title on top, history and search below. As a guest, only the latter: the
/// host draws the title bar.
struct MainToolbar: View {
    @Environment(AppModel.self) private var app
    @Environment(Embedding.self) private var embedding: Embedding?
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.metal) private var metal
    @State private var query = ""
    @State private var debounce: Task<Void, Never>?

    static let height: CGFloat = 54
    static let embeddedHeight: CGFloat = 34

    var body: some View {
        let navigator = app.navigator
        let showFull = app.showsLibrary
        ZStack(alignment: .top) {
            if embedding == nil {
                TitleBarDragArea()
                Text("Nanyin")
                    .font(AquaFont.regular(13))
                    .foregroundStyle(Theme.metalText.opacity(appearsActive ? 1 : 0.5))
                    .padding(.top, 4)
                    .allowsHitTesting(false)
                TrafficLights()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 8)
                    .padding(.top, 2)
            }
            // Same height and controls during setup, only disabled, so the
            // window keeps its shape when the library takes over.
            HStack(spacing: 10) {
                HStack(spacing: -1) {
                    Button(action: navigator.goBack) { Image(systemName: "chevron.left") }
                        .buttonStyle(TexturedButtonStyle(width: 27, segment: .leading))
                        .disabled(!navigator.canGoBack)
                        .keyboardShortcut("[", modifiers: .command)
                    Button(action: navigator.goForward) { Image(systemName: "chevron.right") }
                        .buttonStyle(TexturedButtonStyle(width: 27, segment: .trailing))
                        .disabled(!navigator.canGoForward)
                        .keyboardShortcut("]", modifiers: .command)
                }
                AquaSearchField(text: $query, onSubmit: { search(replacing: false) }, focusRequest: navigator.searchFocusRequests)
                    .frame(width: 204)
                    .help("Search songs, artists, albums, playlists, or paste a Spotify link")
                    .onChange(of: query) { scheduleSearch() }
                Spacer()
            }
            .disabled(!showFull)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 1)
        }
        .frame(height: embedding == nil ? Self.height : Self.embeddedHeight)
        .background(MetalSurface(surface: \.toolbar, isTextured: true))
        .hairline(.top, .white.opacity(0.7))
        .hairline(.bottom, Color(nsColor: metal.edge))
        .onChange(of: showFull) { _, visible in
            if !visible {
                debounce?.cancel()
                debounce = nil
                query = ""
            }
        }
    }

    /// Typing searches after a pause, refining the current search page
    /// instead of adding a history entry per pause. Pasting a Spotify link
    /// opens it directly instead of searching the URL text.
    private func scheduleSearch() {
        debounce?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let target = SpotifyLink.parse(text) {
            if target.id.count >= 22 {
                query = ""
                app.openSpotifyLink(target)
            }
            return
        }
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            search(replacing: true)
        }
    }

    private func search(replacing: Bool) {
        debounce?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let target = SpotifyLink.parse(text) {
            query = ""
            app.openSpotifyLink(target)
            return
        }
        if case .search = app.navigator.current {
            app.navigator.go(to: .search(text), replacing: replacing)
        } else {
            app.navigator.go(to: .search(text))
        }
    }
}

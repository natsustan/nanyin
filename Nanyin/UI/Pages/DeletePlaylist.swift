import NanyinKit
import SwiftUI

extension View {
    /// Asks before a playlist of the listener's own is deleted.
    func confirmsDeletion(of playlist: Binding<Playlist?>, delete: @escaping (Playlist) -> Void) -> some View {
        modifier(DeletePlaylist(playlist: playlist, delete: delete))
    }
}

private struct DeletePlaylist: ViewModifier {
    @Binding var playlist: Playlist?
    let delete: (Playlist) -> Void
    @Environment(Embedding.self) private var embedding: Embedding?

    private static let explanation =
        "It is removed from your library. Spotify keeps it for 90 days, so it can be restored from your account page."

    func body(content: Content) -> some View {
        if embedding != nil {
            content.windowSheet(item: $playlist) { DeletePlaylistSheet(playlist: $0, explanation: Self.explanation, delete: delete) }
        } else {
            content.alert(
                "Delete “\(playlist?.name ?? "")”?",
                isPresented: Binding(get: { playlist != nil }, set: { if !$0 { playlist = nil } }),
                presenting: playlist
            ) { playlist in
                Button("Delete", role: .destructive) { delete(playlist) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(Self.explanation)
            }
        }
    }
}

/// The same question where an alert would block the whole desktop.
private struct DeletePlaylistSheet: View {
    let playlist: Playlist
    let explanation: String
    let delete: (Playlist) -> Void
    @Environment(\.closeSheet) private var closeSheet

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Delete Playlist?", subtitle: playlist.name)
            Text(explanation)
                .font(AquaFont.regular(12))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Theme.content)
            SheetFooter {
                Button("Cancel") { closeSheet() }
                    .keyboardShortcut(.cancelAction)
                // Not the default button: Return must not delete anything.
                Button("Delete") {
                    delete(playlist)
                    closeSheet()
                }
            }
        }
        .frame(width: 360)
    }
}

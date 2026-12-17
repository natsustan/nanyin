import NanyinKit
import SwiftUI

/// Search results under a brushed-metal tab strip, as What's New: an
/// overview with a shelf of artists, the top tracks, and shelves of albums
/// and playlists, each leading to a tab with all of its kind.
struct SearchPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.appearsActive) private var appearsActive
    let query: String
    let results: SearchResultsModel

    @State private var metrics = Metrics()

    private struct Metrics: Equatable {
        var grid = CoverGridMetrics.compute(width: 720)
        var showAlbum = true
    }

    /// Tracks the overview lists before "See All".
    private static let overviewTracks = 5

    var body: some View {
        VStack(spacing: 0) {
            if results.tracks == nil {
                MetalSubBar {
                    MetalSubBarTitle(title: "Search", detail: results.error ?? "Searching for “\(query)”…")
                    Spacer(minLength: 0)
                }
                Theme.content
            } else if tabs.count == 1 {
                MetalSubBar {
                    MetalSubBarTitle(title: "Search", detail: "Results for “\(query)”")
                    Spacer(minLength: 0)
                }
                PlaceholderText(message: "No results for “\(query)”.")
            } else {
                tabBar
                content
            }
        }
        .background(Theme.content)
        .onGeometryChange(for: Metrics.self) { proxy in
            Metrics(grid: CoverGridMetrics.compute(width: proxy.size.width), showAlbum: proxy.size.width >= 560)
        } action: { metrics = $0 }
    }

    /// The overview, then a tab for each kind that has results.
    private var tabs: [SearchResultsModel.Tab] {
        SearchResultsModel.Tab.allCases.filter { tab in
            switch tab {
            case .overview: true
            case .tracks: results.tracks?.rows.isEmpty == false
            case .artists: !results.artists.isEmpty
            case .albums: !results.albums.isEmpty
            case .playlists: !results.playlists.isEmpty
            }
        }
    }

    private var tabBar: some View {
        let tabs = tabs
        let selected = tabs.contains(results.tab) ? results.tab : .overview
        return MetalSubBar {
            ForEach(Array(tabs.enumerated()), id: \.element) { index, tab in
                MetalTabButton(
                    title: tab.rawValue,
                    isSelected: selected == tab,
                    isFirst: index == 0,
                    hideTrailingDivider: index + 1 < tabs.count && selected == tabs[index + 1],
                    activeWindow: appearsActive
                ) {
                    results.tab = tab
                }
            }
            Spacer(minLength: 8)
            Text("Results for “\(query)”")
                .font(AquaFont.regular(11))
                .foregroundStyle(Theme.metalSecondaryText.opacity(appearsActive ? 1 : 0.65))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.trailing, 10)
                .layoutPriority(-1)
        }
    }

    @ViewBuilder private var content: some View {
        switch tabs.contains(results.tab) ? results.tab : .overview {
        case .overview:
            overview
        case .tracks:
            if let tracks = results.tracks {
                TrackListTable(list: tracks)
            }
        case .artists:
            grid(results.artists) { Tile(artist: $0, subtitle: artistSubtitle($0)) }
        case .albums:
            grid(results.albums) { Tile(album: $0, subtitle: albumSubtitle($0)) }
        case .playlists:
            grid(results.playlists) { Tile(playlist: $0) }
        }
    }

    // MARK: Overview

    private var overview: some View {
        let layout = metrics.grid
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ForEach(Array(overviewSections.enumerated()), id: \.element) { index, tab in
                    if index > 0 { EtchedDivider() }
                    switch tab {
                    case .artists:
                        shelf(.artists, items: results.artists, layout: layout) {
                            Tile(artist: $0, subtitle: artistSubtitle($0))
                        }
                    case .tracks:
                        trackSection
                    case .albums:
                        shelf(.albums, items: results.albums, layout: layout) {
                            Tile(album: $0, subtitle: albumSubtitle($0))
                        }
                    case .playlists:
                        shelf(.playlists, items: results.playlists, layout: layout) { Tile(playlist: $0) }
                    case .overview:
                        EmptyView()
                    }
                }
            }
            .padding(.horizontal, layout.padding)
            .padding(.top, 18)
            .padding(.bottom, 26)
        }
    }

    /// A name search is most often for an artist, so artists lead.
    private var overviewSections: [SearchResultsModel.Tab] {
        let present = Set(tabs)
        return [.artists, .tracks, .albums, .playlists].filter(present.contains)
    }

    /// One row of covers, with "See All" when the kind has more.
    private func shelf<Item: Identifiable, Cell: View>(
        _ tab: SearchResultsModel.Tab,
        items: [Item],
        layout: CoverGridMetrics,
        @ViewBuilder cell: @escaping (Item) -> Cell
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeading(tab, hasMore: items.count > layout.columns)
            LazyVGrid(columns: layout.gridColumns, alignment: .leading, spacing: 18) {
                ForEach(items.prefix(layout.columns)) { cell($0) }
            }
        }
    }

    private var trackSection: some View {
        let list = results.tracks
        let rows = list?.rows ?? []
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeading(.tracks, hasMore: rows.count > Self.overviewTracks)
            SearchOverviewTracks(
                list: list,
                rows: Array(rows.prefix(Self.overviewTracks)),
                showAlbum: metrics.showAlbum
            )
        }
    }

    private func sectionHeading(_ tab: SearchResultsModel.Tab, hasMore: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(tab.rawValue)
                .font(AquaFont.bold(14))
                .foregroundStyle(Theme.green)
            Spacer(minLength: 8)
            if hasMore {
                Button("See All") { results.tab = tab }
                    .buttonStyle(MetalPillButtonStyle())
                    .help("Show all \(tab.rawValue.lowercased())")
            }
        }
    }

    // MARK: Tabs

    private func grid<Item: Identifiable, Cell: View>(
        _ items: [Item],
        @ViewBuilder cell: @escaping (Item) -> Cell
    ) -> some View {
        let layout = metrics.grid
        return ScrollView {
            LazyVGrid(columns: layout.gridColumns, alignment: .leading, spacing: 20) {
                ForEach(items) { cell($0) }
            }
            .padding(.horizontal, layout.padding)
            .padding(.vertical, 18)
        }
    }

    private func artistSubtitle(_ artist: Artist) -> String {
        guard let followers = artist.followers?.total else { return "Artist" }
        return "\(followers.formatted()) \(followers == 1 ? "follower" : "followers")"
    }

    private func albumSubtitle(_ album: AlbumSummary) -> String {
        [album.artists.names, album.releaseYear ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Isolated search-overview tracks so star/playback state updates never
/// invalidate the surrounding artist/album/playlist grids.
private struct SearchOverviewTracks: View {
    @Environment(AppModel.self) private var app
    let list: TrackList?
    let rows: [TrackRow]
    let showAlbum: Bool

    var body: some View {
        let player = app.player
        let stars = app.stars
        let _ = stars.version
        let playingURIs = player.playingURIs
        let isPlaying = player.isPlaying
        VStack(spacing: 0) {
            CompactTrackHeader(showArtist: true, showAlbum: showAlbum)
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                CompactTrackRow(
                    rank: index + 1,
                    row: row,
                    showArtist: true,
                    showAlbum: showAlbum,
                    isPlaying: playingURIs.contains(row.uri),
                    isPlaybackActive: isPlaying,
                    isStarred: stars.isStarred(row.uri),
                    onPlay: { play(row) },
                    onToggleStar: { stars.toggle(row.uri) },
                    onOpen: { app.navigator.go(to: $0) },
                    menuItems: { app.trackMenu(for: [row], play: play) }
                )
            }
        }
        .overlay(Rectangle().strokeBorder(Theme.divider, lineWidth: 1))
    }

    private func play(_ row: TrackRow) {
        if let list {
            app.player.play(row, in: list)
        }
    }
}

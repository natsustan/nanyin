import NanyinKit
import SwiftUI

/// Artist page in the 2010 Spotify-for-Mac style: fixed header with stats and
/// actions, above a single scrolling view of Popular tracks (with play counts),
/// categorized paginated Discography grid, and Fans Also Like.
struct ArtistPage: View {
    @Environment(AppModel.self) private var app
    let detail: ArtistDetail

    private struct PageMetrics: Equatable {
        var grid = CoverGridMetrics.compute(width: 720)
        var showAlbum = true
    }

    @State private var metrics = PageMetrics()
    @State private var expandedRelated = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(
                title: detail.artist?.name ?? "Artist",
                subtitle: headerSubtitle
            ) {
                CoverImage(url: detail.artist?.images?.best(minimum: 200), size: 80)
            } accessory: {
                if let artist = detail.artist {
                    HStack(spacing: 6) {
                        LibraryToggleButton(
                            status: detail.libraryStatus,
                            addedTitle: "Following",
                            addTitle: "Follow",
                            disabled: detail.isUpdatingFollow,
                            toggle: detail.toggleFollow,
                            retry: detail.retryLibraryStatus
                        )
                        Button("Play") { app.player.play(contextURI: artist.uri) }
                            .buttonStyle(TexturedButtonStyle())
                    }
                } else if detail.error != nil {
                    Button("Try Again") { detail.retryArtist() }
                        .buttonStyle(TexturedButtonStyle())
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    popularSection
                    EtchedDivider()
                    discographySection(layout: metrics.grid)
                    if !detail.relatedArtists.isEmpty {
                        EtchedDivider()
                        relatedSection(layout: metrics.grid)
                    }
                }
                .padding(.horizontal, metrics.grid.padding)
                .padding(.top, 18)
                .padding(.bottom, 26)
            }
            .background(Theme.content)
        }
        .onGeometryChange(for: PageMetrics.self) { proxy in
            PageMetrics(
                grid: CoverGridMetrics.compute(width: proxy.size.width),
                showAlbum: proxy.size.width >= 520
            )
        } action: { newMetrics in
            metrics = newMetrics
        }
    }

    private var headerSubtitle: String {
        if let error = detail.error, detail.artist == nil {
            return error
        }
        var parts: [String] = []
        if let listeners = detail.monthlyListeners {
            let suffix = listeners == 1 ? "monthly listener" : "monthly listeners"
            parts.append("\(listeners.formatted()) \(suffix)")
        }
        if let followers = detail.followersCount {
            let suffix = followers == 1 ? "follower" : "followers"
            parts.append("\(followers.formatted()) \(suffix)")
        }
        if let genres = detail.artist?.genres, !genres.isEmpty {
            parts.append(genres.prefix(3).joined(separator: ", "))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Popular

    private var popularSection: some View {
        let pages = detail.topTracks.pages
        let rows = pages.items
        let displayed = detail.showAllTopTracks ? rows : Array(rows.prefix(5))
        let hasPlays = rows.contains { detail.playCount(for: $0.uri) != nil }
        let showAlbum = metrics.showAlbum

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                sectionHeading("Popular")
                Spacer(minLength: 8)
                if rows.count > 5 {
                    Button(detail.showAllTopTracks ? "Show Less" : "See More") {
                        detail.toggleShowAllTopTracks()
                    }
                    .buttonStyle(MetalPillButtonStyle())
                }
            }

            if rows.isEmpty {
                inlineStatus(
                    message: pages.error ?? (pages.isLoading ? "Loading…" : "No popular songs."),
                    retry: pages.error == nil ? nil : { pages.retry() }
                )
            } else {
                ArtistPopularRows(
                    detail: detail,
                    displayed: displayed,
                    showAlbum: showAlbum,
                    hasPlays: hasPlays
                )
            }
        }
    }

    // MARK: Discography

    private func discographySection(layout: CoverGridMetrics) -> some View {
        let pager = detail.currentDiscography
        let albums = detail.visibleDiscography

        return VStack(alignment: .leading, spacing: 12) {
            sectionHeading("Discography")

            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(ArtistAlbumGroup.allCases, id: \.self) { group in
                        Button(group.label) {
                            detail.selectGroup(group)
                        }
                        .buttonStyle(DarkSegmentButtonStyle(selected: detail.selectedGroup == group))
                    }
                }
            }
            .scrollIndicators(.hidden)

            if albums.isEmpty {
                if pager?.isLoading ?? true {
                    inlineStatus(message: "Loading…", minHeight: 110)
                } else if let error = pager?.error {
                    inlineStatus(message: error, minHeight: 110) { pager?.retry() }
                } else {
                    inlineStatus(message: "No releases in this category.", minHeight: 72)
                }
            } else {
                LazyVGrid(columns: layout.gridColumns, alignment: .leading, spacing: 18) {
                    ForEach(albums) { album in
                        Tile(album: album, subtitle: album.releaseSubtitle)
                    }
                }
                if pager?.isLoading == true {
                    Text("Loading more…")
                        .font(AquaFont.regular(11.5))
                        .foregroundStyle(Theme.secondaryText)
                        .padding(.top, 4)
                } else if let error = pager?.error {
                    HStack(spacing: 10) {
                        Text(error)
                            .font(AquaFont.regular(11.5))
                            .foregroundStyle(Theme.secondaryText)
                        Button("Try Again") { pager?.retry() }
                            .buttonStyle(TexturedButtonStyle())
                    }
                    .padding(.top, 4)
                } else if pager?.hasMore == true {
                    Button("Load More") {
                        pager?.loadNext()
                    }
                    .buttonStyle(MetalPillButtonStyle())
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: Fans Also Like

    private func relatedSection(layout: CoverGridMetrics) -> some View {
        let items = detail.relatedArtists
        let hasMore = items.count > layout.columns
        let displayed = (hasMore && !expandedRelated) ? Array(items.prefix(layout.columns)) : items

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                sectionHeading("Fans Also Like")
                Spacer(minLength: 8)
                if hasMore {
                    Button(expandedRelated ? "Show Less" : "More") {
                        expandedRelated.toggle()
                    }
                    .buttonStyle(MetalPillButtonStyle())
                    .help(expandedRelated ? "Show fewer artists" : "Show all \(items.count) artists")
                }
            }
            LazyVGrid(columns: layout.gridColumns, alignment: .leading, spacing: 18) {
                ForEach(displayed) { artist in
                    Tile(artist: artist, subtitle: "Artist")
                }
            }
        }
    }

    // MARK: Helpers

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(AquaFont.bold(14))
            .foregroundStyle(Theme.green)
    }

    private func inlineStatus(message: String, minHeight: CGFloat = 64, retry: (() -> Void)? = nil) -> some View {
        VStack(spacing: 8) {
            Text(message)
                .font(AquaFont.regular(12.5))
                .foregroundStyle(Theme.secondaryText)
            if let retry {
                Button("Try Again", action: retry)
                    .buttonStyle(TexturedButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, minHeight: minHeight)
    }
}

/// Isolated popular-track list so `app.stars.version` and `app.player` updates
/// never re-evaluate the rest of `ArtistPage` (discography and related grids).
private struct ArtistPopularRows: View {
    @Environment(AppModel.self) private var app
    let detail: ArtistDetail
    let displayed: [TrackRow]
    let showAlbum: Bool
    let hasPlays: Bool

    var body: some View {
        let _ = app.stars.version
        let playingURIs = app.player.playingURIs
        let isPlaying = app.player.isPlaying
        VStack(spacing: 0) {
            CompactTrackHeader(showAlbum: showAlbum, showPlays: hasPlays)
            ForEach(displayed.indices, id: \.self) { index in
                let row = displayed[index]
                CompactTrackRow(
                    rank: index + 1,
                    row: row,
                    playCount: detail.playCount(for: row.uri),
                    showAlbum: showAlbum,
                    showPlays: hasPlays,
                    isPlaying: playingURIs.contains(row.uri),
                    isPlaybackActive: isPlaying,
                    isStarred: app.stars.isStarred(row.uri),
                    onPlay: { app.player.play(row, in: detail.topTracks) },
                    onToggleStar: { app.stars.toggle(row.uri) },
                    onOpen: { app.navigator.go(to: $0) },
                    menuItems: {
                        app.trackMenu(for: [row]) { app.player.play($0, in: detail.topTracks) }
                    }
                )
            }
        }
        .overlay(Rectangle().strokeBorder(Theme.divider, lineWidth: 1))
    }
}

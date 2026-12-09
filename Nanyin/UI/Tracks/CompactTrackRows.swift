import SwiftUI

/// Column headings over `CompactTrackRow`s, styled like the track table's.
struct CompactTrackHeader: View {
    var showArtist = false
    var showAlbum = true
    var showPlays = false

    var body: some View {
        HStack(spacing: 0) {
            Text("#")
                .frame(width: 28, alignment: .trailing)
                .padding(.trailing, 4)
            Spacer().frame(width: 24)
            Text("Track")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 10)
            if showArtist {
                Text("Artist")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 10)
            }
            if showAlbum {
                Text("Album")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 10)
            }
            if showPlays {
                Text("Plays")
                    .frame(width: 96, alignment: .trailing)
                    .padding(.trailing, 10)
            }
            Text("Time")
                .frame(width: 46, alignment: .trailing)
                .padding(.trailing, 8)
        }
        .font(AquaFont.bold(11))
        .foregroundStyle(Theme.text)
        .frame(height: 21)
        .background(Theme.graphite)
        .hairline(.top, Theme.graphiteHighlight)
        .hairline(.bottom, Theme.graphiteEdge)
    }
}

/// One zebra-striped row of a short track list inside a scrolling page (an
/// artist's Popular songs, search's top tracks), matching the 2010 track
/// table without nesting a second vertical NSScrollView.
struct CompactTrackRow: View {
    let rank: Int
    let row: TrackRow
    var playCount: UInt64? = nil
    var showArtist = false
    var showAlbum = true
    var showPlays = false
    let isPlaying: Bool
    let isPlaybackActive: Bool
    let isStarred: Bool?
    let onPlay: () -> Void
    let onToggleStar: () -> Void
    let onOpen: (Route) -> Void
    let menuItems: () -> [TrackMenuItem]

    @State private var hovering = false
    @State private var hoveringAlbum = false

    var body: some View {
        let primaryColor: Color = isPlaying ? Theme.green : (row.isPlayable ? Theme.text : Theme.secondaryText.opacity(0.55))
        let secondaryColor: Color = isPlaying ? Theme.green.opacity(0.85) : Theme.secondaryText

        HStack(spacing: 0) {
            // Rank / Speaker / Hover play trigger
            Button(action: onPlay) {
                Group {
                    if hovering {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(isPlaying ? Theme.green : Theme.text)
                    } else if isPlaying {
                        Image(systemName: isPlaybackActive ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.green)
                    } else {
                        Text("\(rank)")
                            .font(AquaFont.regular(11.5).monospacedDigit())
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                .frame(width: 28, height: 24, alignment: .trailing)
                .padding(.trailing, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Star button
            Button(action: onToggleStar) {
                Group {
                    if let isStarred {
                        Image(systemName: isStarred ? "star.fill" : "star")
                            .font(.system(size: 10.5))
                            .foregroundStyle(isStarred ? Theme.star : Theme.secondaryText.opacity(hovering ? 0.75 : 0.35))
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isStarred == nil)

            // Track title
            Text(row.name)
                .font(isPlaying ? AquaFont.bold(12) : AquaFont.regular(12))
                .foregroundStyle(primaryColor)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 10)

            // Artist links
            if showArtist {
                LinkText(parts: row.artists.map { ($0.name, $0.route) }, color: secondaryColor)
                    .font(AquaFont.regular(11.5))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 10)
            }

            // Album link
            if showAlbum {
                Group {
                    if let route = row.albumRoute, !row.album.isEmpty {
                        Button { onOpen(route) } label: {
                            Text(row.album)
                                .font(AquaFont.regular(11.5))
                                .foregroundStyle(hoveringAlbum ? Theme.text : secondaryColor)
                                .underline(hoveringAlbum)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .onHover { hoveringAlbum = $0 }
                        .pointerStyle(hoveringAlbum ? .link : nil)
                    } else {
                        Text(row.album)
                            .font(AquaFont.regular(11.5))
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.trailing, 10)
            }

            // Play count
            if showPlays {
                Text(playCount.map { $0.formatted() } ?? "")
                    .font(AquaFont.regular(11.5).monospacedDigit())
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
                    .frame(width: 96, alignment: .trailing)
                    .padding(.trailing, 10)
            }

            // Duration
            Text(row.duration)
                .font(AquaFont.regular(11.5).monospacedDigit())
                .foregroundStyle(secondaryColor)
                .lineLimit(1)
                .frame(width: 46, alignment: .trailing)
                .padding(.trailing, 8)
        }
        .frame(height: 25)
        .background(Theme.rowColor(rank - 1))
        .overlay((hovering ? Theme.rowHover : Color.clear).allowsHitTesting(false))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: onPlay)
        .contextMenu {
            TrackMenuContent(items: menuItems())
        }
    }
}

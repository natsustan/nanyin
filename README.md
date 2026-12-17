# Nanyin

A native macOS Spotify client inspired by the 2010 Aqua-era Spotify for Mac: brushed metal chrome, Lucida Grande, and a fast charcoal track table. Built with Swift/SwiftUI for the interface and [librespot](https://github.com/librespot-org/librespot) (Rust) for audio playback.

> **Disclaimer:** Nanyin is an unofficial third-party client and is not affiliated with or endorsed by Spotify.

## Requirements

- **macOS 15.0 (Sequoia) or later** on Apple Silicon (`arm64`)
- A **Spotify Premium** account (required by Spotify both for creating a personal Web API app and for playback via librespot)

## Download & Install

1. Download the latest `Nanyin-<version>.dmg` from [GitHub Releases](https://github.com/natsustan/nanyin/releases/latest).
2. Open the disk image and drag **Nanyin** into your **Applications** folder.
3. Launch Nanyin. Releases are signed with Developer ID, notarized by Apple, and update automatically via Sparkle (**Nanyin → Check for Updates…**).

## First-Time Setup (~2 minutes)

Spotify's Web API rules no longer allow third-party open-source clients to share a single Client ID across users. Each listener registers a personal app once on Spotify's developer dashboard; Nanyin guides you through this on first launch:

1. Open the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) and sign in with your Spotify Premium account.
2. Click **Create app** (any app name and description are fine).
3. Under **Redirect URIs**, add exactly:
   ```
   http://127.0.0.1:8989/login
   ```
4. Tick **Web API**, accept the terms, and click **Save**.
5. Open your app's **Settings**, copy the 32-character **Client ID** (not the Client Secret), paste it into Nanyin, and click **Sign In with Spotify**.
6. Complete the one-time **Approve Playback in Browser** prompt so Nanyin can stream audio and appear as a Spotify Connect device on your Mac.

Nanyin never sees your Spotify password; OAuth tokens and playback credentials are stored in your macOS Keychain.

## What's Included

- **Library & Playlists**: Starred (Liked Songs) with filter and sort, Saved Albums, Followed Artists, creating/renaming/editing/deleting playlists, drag-and-drop tracks onto sidebar playlists and drag-to-reorder within playlists, in-playlist filter and sort, album saving, and artist following.
- **What's New**: Followed artists' new releases, personalized mixes, top artists, top tracks, and recently played history.
- **Search & Links**: Search tracks, artists, albums, and playlists, or paste any `open.spotify.com` URL / `spotify:` URI directly into the search bar.
- **Native Playback & Connect**: High-quality playback (96 / 160 / 320 kbps), optional volume normalization, a choice of audio output device (switched mid-song, following the system default unless you pick one), mute & volume shortcuts, Play Queue management, Spotify Connect device switching and takeover, song credits, macOS media keys and Control Center integration, and automatic recovery after sleep or brief drops.
- **Synced Lyrics**: On-demand synced lyrics panel (`⌘⇧L`) with click-to-seek, powered by Spotify's lyrics service over your playback session with [LRCLIB](https://lrclib.net) fallback and local caching.
- **Mac Integration**: A Dock menu with the song now playing and playback controls, a notification when a song starts while Nanyin is in the background, and `spotify:` links (a browser's “Open in Spotify”, `open spotify:…`) opening in Nanyin.
- **Settings (`⌘,`)**: Song notifications, handling `spotify:` links, audio output, audio quality, volume normalization, custom Connect device name, HTTP/SOCKS5 proxy configuration, cache management, and one-click log access.

## AppleScript & Automation

Nanyin is scriptable, so launchers like Raycast or Alfred, and tools like BetterTouchTool, Shortcuts or `osascript`, can control it. Its terms match Spotify for Mac's dictionary, so existing Spotify scripts work once you change `"Spotify"` to `"Nanyin"`. To see the full dictionary, open **Script Editor → File → Open Dictionary… → Nanyin**.

```applescript
tell application "Nanyin"
    playpause                      -- also: play, pause, next track, previous track
    set sound volume to 60         -- 0…100
    set player position to 90      -- seconds
    set shuffling to true
    set repeating to true          -- repeat the context; `repeating track` repeats one song
    if player state is playing then
        set starred of current track to true   -- add to Liked Songs
        return (name of current track) & " — " & (artist of current track)
    end if
    play track "spotify:track:4uLU6hMCjMI75M1A2tKUQC"
    play track "https://open.spotify.com/album/1DFixLWuPkv3KT3TnV35m3"
    play track "spotify:track:…" in context "spotify:playlist:…"
end tell
```

`current track` has `name`, `artist`, `album`, `id` / `spotify url` (the `spotify:` URI), `share url`, `album id`, `artwork url`, `duration` (ms), `explicit` and `starred`. Like Spotify's, it always means the track playing when the script asks, even when kept in a variable. Commands and property changes report an error when Nanyin cannot carry them out (not signed in, playback not set up, and so on). The first time a script controls Nanyin, macOS asks you to allow it (**System Settings → Privacy & Security → Automation**).

## Known Limitations

- **Spotify Free accounts are not supported** (Spotify requires Premium for playback and personal Development Mode apps).
- **Music only**: Podcasts, audiobooks, and offline downloads are not supported.
- **Proxy for playback**: Browsing, sign-in, and cover art support macOS System Proxy, HTTP, and SOCKS5 (including authentication). Audio playback (librespot) only tunnels through an unauthenticated HTTP proxy (for example `http://127.0.0.1:7890`).

## Troubleshooting

- **Sign-in says "Invalid redirect URI"**: Check that `http://127.0.0.1:8989/login` is saved verbatim in your Spotify Developer app settings (no trailing slash, `127.0.0.1` instead of `localhost`).
- **Library loads, but playback won't connect behind a proxy**: Open **Settings (`⌘,`) → Network**, select **HTTP**, and point it at your local HTTP proxy port without a username/password.
- **Reporting a bug**: Open **Settings (`⌘,`) → Storage & Logs → Reveal in Finder** to locate `core.log` (`~/Library/Logs/Nanyin/core.log`, rotated at 5 MB, no passwords stored) and attach relevant lines to a GitHub issue.

## Building from Source

Dependencies (Rust, `xcodegen`, `xcbeautify`) are managed with [mise](https://mise.jdx.dev):

```sh
mise install
script/build_and_run.sh
```

Run tests:

```sh
swift test --package-path Packages/NanyinKit
(cd core && mise exec -- cargo test && mise exec -- cargo clippy --all-targets)
```

See [AGENTS.md](AGENTS.md) for architecture notes and release scripts.

## License

MIT — see [LICENSE](LICENSE).

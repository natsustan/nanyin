import Sparkle
import SwiftUI

/// Sparkle checks the release feed (`SUFeedURL`). Debug builds ("Nanyin Dev")
/// never check: the feed carries the release app, which would replace them.
#if DEBUG
private let checksForUpdates = false
#else
private let checksForUpdates = true
#endif

@main
struct NanyinApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app: AppModel
    private let updater: SPUStandardUpdaterController

    init() {
        // Configure URLCache.shared before constructing AppModel or Sparkle so
        // every URLSession captures this 64 MB / 512 MB cache instead of macOS's default.
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 512 << 20)
        _app = State(wrappedValue: AppModel())
        updater = SPUStandardUpdaterController(
            startingUpdater: checksForUpdates && !AppInstance.isSecondary,
            updaterDelegate: nil,
            userDriverDelegate: nil)
    }

    var body: some Scene {
        Window("Nanyin", id: "main") {
            MainWindow()
                .environment(app)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandGroup(after: .appInfo) {
                if checksForUpdates {
                    Button("Check for Updates…") { updater.checkForUpdates(nil) }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Playlist") { app.library.begin(.new) }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(!app.library.canEditPlaylists)
            }
            CommandGroup(after: .textEditing) {
                Button("Search") { app.navigator.focusSearch() }
                    .keyboardShortcut("l", modifiers: .command)
            }
            CommandMenu("Playback") {
                // Space plays and pauses too, outside text fields
                // (MainWindow); as a menu shortcut it would eat typed spaces.
                Button(app.player.isPlaying ? "Pause" : "Play") { app.player.togglePlayPause() }
                Button("Next") { app.player.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous") { app.player.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Divider()
                Button("Volume Up") { app.player.adjustVolume(byPercent: 5) }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                Button("Volume Down") { app.player.adjustVolume(byPercent: -5) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                Button(app.player.isMuted ? "Unmute" : "Mute") { app.player.toggleMute() }
                Divider()
                Button("Shuffle") { app.player.toggleShuffle() }
                    .keyboardShortcut("s", modifiers: .command)
                Button("Repeat") { app.player.cycleRepeat() }
                    .keyboardShortcut("r", modifiers: .command)
                Divider()
                Button("Show Current Song") { app.revealPlayingTrack() }
                    .keyboardShortcut("j", modifiers: .command)
                    .disabled(app.player.track == nil)
                Button(app.showLyrics ? "Hide Lyrics" : "Show Lyrics") { app.showLyrics.toggle() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(!app.showsLibrary)
                Divider()
                Picker("Output", selection: Binding(
                    get: { app.outputs.chosenUID ?? "" },
                    set: { uid in
                        // The chosen device while unplugged is listed too; picking it keeps it.
                        guard uid != app.outputs.chosenUID ?? "" else { return }
                        app.outputs.choose(app.outputs.devices.first { $0.uid == uid })
                    }
                )) {
                    Text(app.outputs.systemDefaultTitle).tag("")
                    Divider()
                    ForEach(app.outputs.devices) { device in
                        Text(device.name).tag(device.uid)
                    }
                    if app.outputs.chosenIsMissing, let uid = app.outputs.chosenUID {
                        Text("\(app.outputs.chosenName ?? "Device") (Not Connected)").tag(uid)
                    }
                }
                .pickerStyle(.menu)
            }
        }

        Settings {
            SettingsView()
                .environment(app)
        }
    }
}

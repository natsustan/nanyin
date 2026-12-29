import AppKit

extension AppModel {
    /// The Playback menu of Nanyin.app, for the host's menu bar. Built afresh
    /// whenever it opens and whenever its shortcuts are looked up.
    func playbackMenu(in embedding: Embedding) -> NSMenu {
        let menu = NSMenu(title: "Playback")
        menu.autoenablesItems = false
        // ⌘ with an arrow moves the insertion point, and a menu would win over the field.
        let isTyping = embedding.view?.window?.firstResponder is NSText
        // What a sheet covers is not to change behind it.
        let canNavigate = showsLibrary && embedding.sheet == nil
        let hasTrack = showsLibrary && player.track != nil

        func add(
            _ title: String, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command,
            enabled: Bool, isOn: Bool = false, action: @escaping () -> Void
        ) {
            let item = MenuAction(title: title, action: action)
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = flags
            item.isEnabled = enabled
            item.state = isOn ? .on : .off
            menu.addItem(item)
        }
        func arrow(_ key: Int) -> String { isTyping ? "" : UnicodeScalar(key).map { String($0) } ?? "" }

        add(player.isPlaying ? "Pause" : "Play", enabled: hasTrack) { [player] in player.togglePlayPause() }
        add("Next", arrow(NSRightArrowFunctionKey), enabled: hasTrack) { [player] in player.next() }
        add("Previous", arrow(NSLeftArrowFunctionKey), enabled: hasTrack) { [player] in player.previous() }
        menu.addItem(.separator())
        add("Volume Up", arrow(NSUpArrowFunctionKey), enabled: showsLibrary) { [player] in player.adjustVolume(byPercent: 5) }
        add("Volume Down", arrow(NSDownArrowFunctionKey), enabled: showsLibrary) { [player] in player.adjustVolume(byPercent: -5) }
        add(player.isMuted ? "Unmute" : "Mute", enabled: showsLibrary) { [player] in player.toggleMute() }
        menu.addItem(.separator())
        add("Shuffle", "s", enabled: showsLibrary, isOn: player.shuffle) { [player] in player.toggleShuffle() }
        add("Repeat", "r", enabled: showsLibrary, isOn: player.repeatMode != .off) { [player] in player.cycleRepeat() }
        menu.addItem(.separator())
        add("Search", "l", enabled: canNavigate) { [navigator] in navigator.focusSearch() }
        add("Show Current Song", "j", enabled: canNavigate && hasTrack) { [weak self] in self?.revealPlayingTrack() }
        // With Shift, AppKit compares the capital letter.
        add(showLyrics ? "Hide Lyrics" : "Show Lyrics", "L", [.command, .shift], enabled: canNavigate) { [weak self] in
            self?.showLyrics.toggle()
        }
        if showsLibrary {
            menu.addItem(.separator())
            menu.addItem(outputMenuItem())
        }
        return menu
    }
}

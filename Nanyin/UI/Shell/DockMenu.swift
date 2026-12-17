import AppKit

extension AppModel {
    /// The menu under Nanyin's Dock icon, as iTunes had it: the song now
    /// playing, the transport controls, and Starred, shuffle and repeat.
    /// Built afresh every time the menu opens.
    func dockMenu() -> NSMenu? {
        guard showsLibrary else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false

        if let track = player.track {
            menu.addItem(heading("Now Playing"))
            menu.addItem(indented(track.name))
            let detail = [track.artistNames, track.album].filter { !$0.isEmpty }.joined(separator: " — ")
            if !detail.isEmpty { menu.addItem(indented(detail)) }
            menu.addItem(.separator())
        }

        let hasTrack = player.track != nil
        menu.addItem(item(player.isPlaying ? "Pause" : "Play", enabled: hasTrack) { [player] in
            player.togglePlayPause()
        })
        menu.addItem(item("Next", enabled: hasTrack) { [player] in player.next() })
        menu.addItem(item("Previous", enabled: hasTrack) { [player] in player.previous() })

        if let track = player.track, track.isTrack {
            menu.addItem(.separator())
            let starred = stars.isStarred(track.uri) == true
            menu.addItem(item(starred ? "Remove from Starred" : "Add to Starred") { [stars] in
                stars.set(track.uri, starred: !starred)
            })
        }

        menu.addItem(.separator())
        let shuffle = item("Shuffle") { [player] in player.toggleShuffle() }
        shuffle.state = player.shuffle ? .on : .off
        menu.addItem(shuffle)
        let repeating = NSMenuItem(title: "Repeat", action: nil, keyEquivalent: "")
        repeating.submenu = NSMenu()
        for (title, mode) in [("Off", Player.Repeat.off), ("All", .context), ("One", .track)] {
            let entry = item(title) { [player] in player.setRepeat(mode) }
            entry.state = player.repeatMode == mode ? .on : .off
            repeating.submenu?.addItem(entry)
        }
        menu.addItem(repeating)

        if outputs.devices.count > 1 {
            menu.addItem(.separator())
            menu.addItem(outputMenuItem())
        }
        return menu
    }

    /// "Output" with each device, the one playing ticked.
    func outputMenuItem() -> NSMenuItem {
        let entry = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let follows = item(outputs.systemDefaultTitle) { [outputs] in outputs.choose(nil) }
        follows.state = outputs.chosenUID == nil ? .on : .off
        submenu.addItem(follows)
        submenu.addItem(.separator())
        for device in outputs.devices {
            let choice = item(device.name) { [outputs] in outputs.choose(device) }
            choice.state = outputs.chosenUID == device.uid ? .on : .off
            submenu.addItem(choice)
        }
        if outputs.chosenIsMissing, let name = outputs.chosenName {
            let missing = NSMenuItem(title: "\(name) (Not Connected)", action: nil, keyEquivalent: "")
            missing.state = .on
            missing.isEnabled = false
            submenu.addItem(missing)
        }
        entry.submenu = submenu
        return entry
    }

    private func item(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> NSMenuItem {
        let entry = MenuAction(title: title, action: action)
        entry.isEnabled = enabled
        return entry
    }

    private func heading(_ title: String) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        return entry
    }

    private func indented(_ title: String) -> NSMenuItem {
        let entry = heading(title)
        entry.indentationLevel = 1
        return entry
    }
}

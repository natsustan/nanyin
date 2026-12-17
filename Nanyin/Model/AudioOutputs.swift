import CoreAudio
import Foundation
import Observation

/// The Mac's audio output devices and the one Nanyin plays through.
///
/// The choice is kept by the device's UID, which survives unplugging and
/// renaming. The core opens devices by name (as Core Audio reports it), so
/// whenever the device to use changes (another choice, the chosen device
/// coming or going, a new system default) its name goes to the core, which
/// moves the playing song over between two audio packets.
@MainActor
@Observable
final class AudioOutputs {
    struct Device: Identifiable, Equatable {
        let uid: String
        let name: String
        var id: String { uid }
    }

    private(set) var devices: [Device] = []
    /// The system default output, as Sound settings shows it.
    private(set) var systemDefault: Device?
    /// The device chosen in Nanyin, or nil to follow the system default.
    private(set) var chosenUID: String?
    /// The chosen device's last known name, kept while it is unplugged.
    private(set) var chosenName: String?

    /// The chosen device, when it is connected.
    var chosen: Device? { devices.first { $0.uid == chosenUID } }
    /// True while a chosen device is not connected and the default plays.
    var chosenIsMissing: Bool { chosenUID != nil && chosen == nil }
    /// The device sound comes out of now.
    var playing: Device? { chosen ?? systemDefault }
    /// "System Default", naming the device it is now.
    var systemDefaultTitle: String {
        systemDefault.map { "System Default (\($0.name))" } ?? "System Default"
    }

    private let apply: (String?) -> Void
    /// What was last sent to the core: `.some(nil)` is the default output.
    @ObservationIgnored private var sent: String??

    private static let uidKey = "AudioOutputDeviceUID"
    private static let nameKey = "AudioOutputDeviceName"

    /// `apply` hands a device name (nil: the system default) to the core.
    init(apply: @escaping (String?) -> Void) {
        self.apply = apply
        chosenUID = UserDefaults.standard.string(forKey: Self.uidKey)
        chosenName = UserDefaults.standard.string(forKey: Self.nameKey)
        refresh()
        listen(to: kAudioHardwarePropertyDevices)
        listen(to: kAudioHardwarePropertyDefaultOutputDevice)
    }

    /// Plays through `device` from now on, or follows the system default for nil.
    func choose(_ device: Device?) {
        chosenUID = device?.uid
        chosenName = device?.name
        if let device {
            UserDefaults.standard.set(device.uid, forKey: Self.uidKey)
            UserDefaults.standard.set(device.name, forKey: Self.nameKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.uidKey)
            UserDefaults.standard.removeObject(forKey: Self.nameKey)
        }
        send()
    }

    private func refresh() {
        let ids = Self.outputDeviceIDs()
        devices = ids.compactMap(Self.device)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        systemDefault = Self.defaultOutputID().flatMap(Self.device)
        if let chosen, chosen.name != chosenName {
            chosenName = chosen.name
            UserDefaults.standard.set(chosen.name, forKey: Self.nameKey)
        }
        send()
    }

    /// Tells the core which device to open, when that changed. Following
    /// the default still names it, so a new default reopens the output.
    private func send() {
        let name = playing?.name
        guard sent != .some(name) else { return }
        sent = .some(name)
        apply(name)
    }

    private func listen(to selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        // Lives as long as the app: never removed.
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main,
            Self.listener { [weak self] in self?.refresh() })
    }

    /// Core Audio calls the block on the main queue (passed above); built
    /// outside the main actor so the closure carries no isolation check.
    private nonisolated static func listener(
        _ action: @escaping @MainActor () -> Void
    ) -> AudioObjectPropertyListenerBlock {
        { _, _ in MainActor.assumeIsolated { action() } }
    }

    // MARK: Core Audio

    private nonisolated static func outputDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(hasOutput)
    }

    private nonisolated static func defaultOutputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    private nonisolated static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    /// The UID and the name librespot's audio backend (cpal) matches on.
    private nonisolated static func device(_ id: AudioDeviceID) -> Device? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal),
              let name = string(id, kAudioDevicePropertyDeviceNameCFString, kAudioDevicePropertyScopeOutput)
        else { return nil }
        return Device(uid: uid, name: name)
    }

    private nonisolated static func string(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope
    ) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let value
        else { return nil }
        return value.takeRetainedValue() as String
    }
}

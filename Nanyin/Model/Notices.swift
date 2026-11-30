import Observation

/// The one place a failed action reports to; the notice strip shows the
/// latest report over the standing playback state until it is dismissed.
@MainActor
@Observable
final class Notices {
    private(set) var message: String?
    /// Counts reports, so a caller can tell whether its own action failed.
    @ObservationIgnored private(set) var reportCount = 0

    func report(_ message: String) {
        self.message = message
        reportCount += 1
    }
    func dismiss() { message = nil }
}

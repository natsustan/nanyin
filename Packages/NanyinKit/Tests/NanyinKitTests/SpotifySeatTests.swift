import Foundation
@testable import NanyinKit
import Testing

@MainActor
@Suite struct SpotifySeatTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "SpotifySeatTests-\(UUID().uuidString)")
    /// Requests travel between processes, so every test has a name of its own.
    private let name = UUID().uuidString

    private func seat(
        others: @escaping @MainActor () -> [SpotifySeat.Holder] = { [] },
        holder: SpotifySeat.Holder = .init(pid: 1, name: "Lody X", isNanyin: false),
        quit: @escaping @MainActor (pid_t) -> Void = { _ in },
        patience: Duration = .seconds(5)
    ) -> SpotifySeat {
        SpotifySeat(name: name, folder: folder, others: others, describe: { _ in holder }, quit: quit, patience: patience)
    }

    @Test func onlyOneHoldsTheLock() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "a.lock")
        let first = ProcessLock(url: url), second = ProcessLock(url: url)
        #expect(first.acquire())
        #expect(first.acquire())
        #expect(!second.acquire())
        #expect(second.owner == getpid())
        first.release()
        #expect(second.acquire())
        #expect(!first.acquire())
    }

    /// Some network disks have no locks. Nobody else is to blame for that.
    @Test func aDiskWithoutLocksIsNoReasonToRefuse() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "a.lock")
        // A pipe is a file that cannot be locked either.
        #expect(mkfifo(url.path, 0o600) == 0)
        #expect(ProcessLock(url: url).acquire())
    }

    /// Lody's server goes on after its host has quit.
    @Test func aHelperDoesNotKeepTheLock() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "a.lock")
        let first = ProcessLock(url: url)
        #expect(first.acquire())
        // Without the flag of Foundation's Process, which closes everything.
        var helper: pid_t = 0
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("20"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&helper, "/bin/sleep", nil, nil, arguments, nil) == 0)
        defer {
            kill(helper, SIGKILL)
            waitpid(helper, nil, 0)
        }
        first.release()
        #expect(kill(helper, 0) == 0)
        #expect(ProcessLock(url: url).acquire())
    }

    @Test func theSecondOneWaitsForAClick() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        var log: [String] = []
        let first = seat(), second = seat()
        first.onLost = { log.append("first lost") }
        second.onGained = { log.append("second gained") }
        #expect(first.isOurs)
        #expect(second.holder?.name == "Lody X")
        #expect(log.isEmpty)
        await second.takeOver()
        #expect(second.isOurs && !first.isOurs)
        #expect(log == ["first lost", "second gained"])
        #expect(second.problem == nil && !second.isTakingOver)
        // And back again.
        await first.takeOver()
        #expect(first.isOurs && !second.isOurs)
    }

    /// Released versions know nothing about the lock.
    @Test func anOlderNanyinIsAskedToQuit() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        var running = [SpotifySeat.Holder(pid: 77, name: "Nanyin", isNanyin: true)], asked: [pid_t] = []
        let guest = seat(others: { running }, quit: { pid in
            asked.append(pid)
            running = []
        })
        #expect(guest.holder?.name == "Nanyin")
        #expect(asked.isEmpty)
        await guest.takeOver()
        #expect(asked == [77])
        #expect(guest.isOurs)
    }

    @Test func whoDoesNotLetGoKeepsThePlace() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        var gained = false, asked = 0
        let stubborn = SpotifySeat.Holder(pid: 77, name: "Nanyin", isNanyin: true)
        let guest = seat(others: { [stubborn] }, quit: { _ in asked += 1 }, patience: .milliseconds(350))
        guest.onGained = { gained = true }
        await guest.takeOver()
        #expect(!guest.isOurs && !gained && !guest.isTakingOver)
        #expect(asked == 1)
        #expect(guest.problem?.contains("Nanyin") == true)
    }

    /// Uninstalled in Lody X, whose process goes on.
    @Test func whoLeavesFreesThePlaceForGood() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        var lost = 0
        let guest = seat(), app = seat(quit: { _ in Issue.record("nobody is there") })
        guest.onLost = { lost += 1 }
        guest.onGained = { Issue.record("it has left") }
        guest.leave()
        guest.leave()
        #expect(lost == 1 && !guest.isOurs)
        await app.takeOver()
        #expect(app.isOurs)
        await guest.takeOver()
        #expect(app.isOurs && !guest.isOurs)
    }

    @Test func aFreePlaceIsTakenWithoutAskingAnyone() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        var first: SpotifySeat? = seat()
        let second = seat(quit: { _ in Issue.record("nobody is there") })
        #expect(first?.isOurs == true && !second.isOurs)
        first = nil
        await second.takeOver()
        #expect(second.isOurs)
    }
}

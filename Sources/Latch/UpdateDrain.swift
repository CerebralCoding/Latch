import Foundation

final class UpdateDrain {
    private let intent: FileLatch
    private let activity: FileLatch
    private let gate: FileLatch
    private let scheduler: Scheduler

    init(scheduler: Scheduler) throws {
        self.scheduler = scheduler
        intent = try FileLatch(path: scheduler.directory.appendingPathComponent("update.lock").path)
        activity = try FileLatch(path: scheduler.directory.appendingPathComponent("activity.lock").path)
        gate = try FileLatch(path: scheduler.path)
        do { try intent.acquire(shared: false, timeout: 0) } catch let error as LatchError where error.exitCode == 75 {
            throw LatchError("another update is in progress", exitCode: 75)
        }
    }

    static func admit(in directory: URL) throws -> FileLatch {
        let intent = try FileLatch(path: directory.appendingPathComponent("update.lock").path)
        do { try intent.acquire(shared: true, timeout: 0) } catch let error as LatchError where error.exitCode == 75 {
            throw LatchError("Latch is draining for an update; retry after the update finishes", exitCode: 75)
        }
        defer { intent.release() }
        return try withExtendedLifetime(intent) {
            let activity = try FileLatch(path: directory.appendingPathComponent("activity.lock").path)
            try activity.acquire(shared: true, timeout: 0)
            return activity
        }
    }

    func finish() {
        gate.release()
        activity.release()
        intent.release()
    }

    @discardableResult
    func wait(timeout: Double) throws -> Int? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let watcher = try QueueWatcher(directory: scheduler.directory.path)
        while true {
            let pending = try SchedulerStateFile.readForUpdate(scheduler)?.tasks ?? []
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            if pending.isEmpty {
                try activity.acquire(shared: false, timeout: remaining)
                try gate.acquire(shared: false, timeout: remaining)
                // An admission begun before the drain can commit while activity acquisition waits.
                guard let state = try SchedulerStateFile.readForUpdate(scheduler) else { return nil }
                guard state.isDrained else {
                    throw LatchError(
                        "accepted work remains queued; retry the update after it completes",
                        exitCode: 75)
                }
                return state.version
            }
            guard remaining > 0 else {
                throw LatchError("update drain timed out; installed version is unchanged", exitCode: 75)
            }
            watcher.wait(seconds: min(remaining, 1), pids: pending.map(\.pid))
        }
    }

    static func generation(in directory: URL) throws -> Data? {
        do { return try Data(contentsOf: directory.appendingPathComponent("generation")) } catch CocoaError
            .fileReadNoSuchFile
        { return nil }
    }

    static func advance(in directory: URL) throws {
        try Data(UUID().uuidString.utf8).write(to: directory.appendingPathComponent("generation"), options: .atomic)
    }
}

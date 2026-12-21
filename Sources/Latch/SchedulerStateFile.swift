import Darwin
import Foundation

extension CodingUserInfoKey {
    static let schedulerSchema = CodingUserInfoKey(rawValue: "latch.schedulerSchema")!
}

enum SchedulerStateFile {
    private struct Header: Decodable {
        let version: Int
    }

    static func decode(_ data: Data, forUpdate: Bool = false) throws -> SchedulerState {
        let decoder = JSONDecoder()
        do {
            if forUpdate {
                let version = try decoder.decode(Header.self, from: data).version
                try validate(version)
                decoder.userInfo[.schedulerSchema] = version
            }
            let state = try decoder.decode(SchedulerState.self, from: data)
            guard forUpdate || state.version == SchedulerState.schemaVersion else {
                throw mismatch(state.version)
            }
            return state
        } catch is DecodingError {
            if !forUpdate, let header = try? decoder.decode(Header.self, from: data),
                header.version != SchedulerState.schemaVersion
            {
                throw mismatch(header.version)
            }
            throw LatchError("invalid scheduler state; refusing to discard retained jobs", exitCode: 74)
        }
    }

    private static func mismatch(_ version: Int) -> LatchError {
        LatchError("scheduler state schema \(version) requires a matching Latch update", exitCode: 74)
    }

    static func validate(_ version: Int) throws {
        guard version == 1 || version == SchedulerState.schemaVersion else { throw mismatch(version) }
    }

    // The old service still owns the file during the drain. Never write a translated snapshot here.
    static func readForUpdate(_ scheduler: Scheduler) throws -> SchedulerState? {
        try scheduler.withStateLock { file in try read(scheduler, file: file) }
    }

    private static func read(_ scheduler: Scheduler, file: URL) throws -> SchedulerState? {
        guard try FileIdentity.read(file.path) != nil else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid()
        else { throw LatchError("unsafe scheduler state file", exitCode: 74) }
        var state = try decode(Data(contentsOf: file), forUpdate: true)
        let unfinished = Set(state.jobs.lazy.filter { !$0.complete }.map(\.id))
        try scheduler.pruneExpiredLeases(in: &state, unfinishedJobs: unfinished)
        return state
    }

    struct Backup {
        let original: URL?

        func restore(_ scheduler: Scheduler) throws {
            try scheduler.withStateLock { file in
                if let original {
                    guard rename(original.path, file.path) == 0 else {
                        throw LatchError.system("restore scheduler state from \(original.path)")
                    }
                } else if unlink(file.path) != 0, errno != ENOENT {
                    throw LatchError.system("remove new scheduler state")
                }
            }
        }

        func discard() {
            if let original { try? FileManager.default.removeItem(at: original) }
        }
    }

    static func migrate(_ scheduler: Scheduler, to version: Int) throws -> Backup? {
        try validate(version)
        return try scheduler.withStateLock { file in
            guard var state = try read(scheduler, file: file) else {
                return Backup(original: nil)
            }
            guard state.isDrained else {
                throw LatchError("cannot migrate scheduler state with outstanding work", exitCode: 75)
            }
            guard state.version != version else { return nil }
            state.version = version
            let encoder = JSONEncoder()
            encoder.userInfo[.schedulerSchema] = version
            encoder.outputFormatting = [.sortedKeys]
            let converted = try encoder.encode(state)
            guard try decode(converted, forUpdate: true) == state else {
                throw LatchError("scheduler state migration failed validation", exitCode: 74)
            }
            let original = scheduler.directory.appendingPathComponent("state.\(UUID()).backup")
            try FileManager.default.copyItem(at: file, to: original)
            let backup = Backup(original: original)
            do {
                try converted.write(to: file, options: .atomic)
                return backup
            } catch {
                backup.discard()
                throw error
            }
        }
    }
}

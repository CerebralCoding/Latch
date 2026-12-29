import Darwin
import Foundation

enum SchedulerService {
    struct Status: Codable {
        var running: Bool
        var pid: Int32?
        var path: String
        var serviceRevision: Int?
    }

    static func status(in directory: URL) throws -> Status {
        let lock = try FileLatch(path: directory.appendingPathComponent("service.lock").path)
        do {
            try lock.acquire(shared: false, timeout: 0)
            return Status(running: false, path: directory.deletingPathExtension().path)
        } catch let error as LatchError where error.exitCode == 75 {
            let data = try Data(contentsOf: directory.appendingPathComponent("service.json"))
            let status = try JSONDecoder().decode(Status.self, from: data)
            guard status.running, let pid = status.pid, pid > 0,
                let revision = status.serviceRevision, revision > 0
            else { throw LatchError("invalid scheduler service metadata", exitCode: 74) }
            return status
        }
    }

    static func requireRunning(in directory: URL) throws -> Int32 {
        let state = try status(in: directory)
        guard state.running, let pid = state.pid, pid > 0 else {
            throw LatchError(
                "scheduler service is not running; use latch service install or latch service run (or --standalone)",
                exitCode: 69)
        }
        return pid
    }

    static func latestCompletedJobAt(in state: SchedulerState) -> Date? {
        state.jobs.lazy.filter(\.complete).map(\.updatedAt).max()
    }

    static func samplingOptions(
        for state: SchedulerState, sawActiveWork: Bool, previousCompletedAt: Date?
    ) -> NativeSensors.SamplingOptions {
        let completedAt = latestCompletedJobAt(in: state)
        let resetBaseline = (sawActiveWork && !state.hasActiveWork) || completedAt != previousCompletedAt
        let hasTemperatureGuard = state.tasks.contains { $0.requirements.temperatureGuard != nil }
        return NativeSensors.SamplingOptions(
            reuseBaseline: !resetBaseline,
            fullTemperatureSweep: hasTemperatureGuard || state.hasActiveWork)
    }

    static func shouldResetBaselineAfterRefresh(after: SchedulerState, previousCompletedAt: Date?) -> Bool {
        after.sensorError != nil || latestCompletedJobAt(in: after) != previousCompletedAt
    }

    static func run(path: String) throws {
        var sensors: NativeSensors?
        var samplingOptions = NativeSensors.SamplingOptions()
        let scheduler = try Scheduler(path: path) {
            if sensors == nil {
                sensors = NativeSensors()
            }
            return try sensors!.read(options: samplingOptions)
        }
        let lock = try FileLatch(path: scheduler.directory.appendingPathComponent("service.lock").path)
        do { try lock.acquire(shared: false, timeout: 0) } catch let error as LatchError where error.exitCode == 75 {
            // A GUI login loads the agent into gui/<uid> while a copy started headless still runs in
            // user/<uid>. Under launchd, wait for that copy instead of exiting into a KeepAlive respawn loop.
            guard ServiceInstallation.launchedByService(ProcessInfo.processInfo.environment) else {
                throw LatchError("scheduler service is already running for this latch", exitCode: 75)
            }
            FileHandle.standardError.write(Data("latch: another scheduler holds this latch; waiting\n".utf8))
            try lock.acquire(shared: false, timeout: nil)
        }
        try withExtendedLifetime(lock) {
            let jobs = try DurableJobs(scheduler: scheduler)
            let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
                .resolvingSymlinksInPath()
            let watcher = try QueueWatcher(directory: scheduler.directory.path)
            var cadence = SensorCadence()
            var sawActiveWork = false
            var lastCompletedAt: Date?
            try scheduler.transaction {
                $0.resetCooldowns()
                $0.sensors = nil
                $0.lastSensorAttempt = nil
                lastCompletedAt = Self.latestCompletedJobAt(in: $0)
            }
            let status = Status(
                running: true, pid: getpid(), path: path, serviceRevision: BuildIdentity.serviceRevision)
            try JSONEncoder().encode(status).write(
                to: scheduler.directory.appendingPathComponent("service.json"), options: .atomic)
            while true {
                while waitpid(-1, nil, WNOHANG) > 0 {}
                try jobs.recover(executable: executable)
                let state = try scheduler.snapshot()
                scheduler.observeActivity(state)
                if state.hasActiveWork {
                    sawActiveWork = true
                }
                if cadence.delay(now: ProcessInfo.processInfo.systemUptime) == 0 {
                    let options = Self.samplingOptions(
                        for: state, sawActiveWork: sawActiveWork, previousCompletedAt: lastCompletedAt)
                    if !options.reuseBaseline {
                        sensors?.resetBaseline()
                    }
                    samplingOptions = options
                    cadence.startedAt = ProcessInfo.processInfo.systemUptime
                    try scheduler.refreshSensors(minimumInterval: 0)
                    let after = (try? scheduler.snapshot()) ?? state
                    if Self.shouldResetBaselineAfterRefresh(after: after, previousCompletedAt: lastCompletedAt) {
                        sensors?.resetBaseline()
                    }
                    sawActiveWork = state.hasActiveWork || after.hasActiveWork
                    lastCompletedAt = Self.latestCompletedJobAt(in: after)
                }
                watcher.wait(
                    seconds: max(0.05, cadence.delay(now: ProcessInfo.processInfo.systemUptime)),
                    pids: state.tasks.map(\.pid))
            }
        }
    }
}

struct SensorCadence {
    var startedAt: Double?

    func delay(now: Double) -> Double {
        guard let startedAt, now >= startedAt else { return 0 }
        return max(0, startedAt + SchedulingPolicy.sampleInterval - now)
    }
}

enum ServiceInstallation {
    static let label = InstallationPaths.serviceIdentifier
    static var paths: InstallationPaths { InstallationPaths() }
    static var executable: URL { paths.executable }
    static var plist: URL { paths.plist }

    static var domain: String {
        domain(uid: getuid(), guiSession: hasGUISession())
    }

    /// gui/<uid> exists only while the user is logged in at the console. Over ssh with nobody at the
    /// console (after a reboot, say), the agent loads into the per-user background domain instead.
    static func domain(uid: uid_t, guiSession: Bool) -> String {
        guiSession ? "gui/\(uid)" : "user/\(uid)"
    }

    static func domains(uid: uid_t) -> [String] {
        ["gui/\(uid)", "user/\(uid)"]
    }

    static func launchedByService(_ environment: [String: String]) -> Bool {
        environment["XPC_SERVICE_NAME"] == label
    }

    static func configuration(executable: String, path: String, logs: String, label: String = Self.label) -> [String:
        Any]
    {
        [
            "Label": label,
            "ProgramArguments": [executable, "service", "run", "--file", path],
            "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 10,
            "ProcessType": "Background",
            "LimitLoadToSessionType": ["Aqua", "Background"],
            "StandardOutPath": logs + "/service.log",
            "StandardErrorPath": logs + "/service-error.log",
        ]
    }

    static func configurationData(paths: InstallationPaths, queue: String) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: configuration(
                executable: paths.executable.path, path: URL(fileURLWithPath: queue).standardizedFileURL.path,
                logs: paths.logs.path, label: paths.label), format: .xml, options: 0)
    }

    /// The current launch-agent configuration for the queue the installed agent already serves.
    static func refreshedConfiguration(paths: InstallationPaths = InstallationPaths()) throws -> Data {
        try configurationData(paths: paths, queue: installedPath(paths: paths))
    }

    static func perform(_ action: Options.ServiceAction, path: String, verbose: Bool = false, json: Bool = false) throws
    {
        switch action {
        case .run:
            try SchedulerService.run(path: path)
        case .status:
            let scheduler = try Scheduler(path: path)
            let status = try SchedulerService.status(in: scheduler.directory)
            if json {
                try Latch.printJSON(status)
            } else {
                print(HumanOutput.wrap(HumanOutput.service(status, verbose: verbose), width: HumanOutput.terminalWidth))
            }
            if !status.running {
                throw LatchError("scheduler service is stopped", exitCode: 69)
            }
        case .install:
            let scheduler = try Scheduler(path: path)
            guard try !SchedulerService.status(in: scheduler.directory).running else {
                throw LatchError(
                    "scheduler is already running for this queue; refusing initial installation", exitCode: 75)
            }
            let source = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
                .resolvingSymlinksInPath()
            try ServiceInstall.install(
                source: source, paths: paths, queue: path,
                service: UpdateServiceControl(
                    loaded: isLoaded, revision: { nil }, stop: stopIfLoaded,
                    start: {
                        try launchctl(["bootstrap", domain, plist.path])
                        try waitUntilRunning(path: path)
                    }))
            print("Installed and started \(label)\nCommand: \(executable.path)")
            if !(ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains(
                Substring(executable.deletingLastPathComponent().path))
            {
                print(
                    "Add ~/.local/bin to your shell PATH to run latch by name. MCP hosts use the absolute executable path."
                )
            }
        case .start:
            let installedQueue = try installedPath()
            if let loaded = try loadedDomains().first {
                try launchctl(["kickstart", "\(loaded)/\(label)"])
            } else {
                try launchctl(["bootstrap", domain, plist.path])
            }
            try waitUntilRunning(path: installedQueue)
            print("Started \(label).")
        case .stop:
            try stopIfLoaded()
            print("Stopped \(label). Accepted jobs are retained.")
        case .uninstall:
            try ServiceInstall.uninstall(paths: paths, stop: stopIfLoaded)
        }
    }

    static func installedPath(paths: InstallationPaths = InstallationPaths()) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.plist.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid()
        else { throw LatchError("service configuration must be a regular file owned by this user", exitCode: 74) }
        let config =
            try PropertyListSerialization.propertyList(from: Data(contentsOf: paths.plist), format: nil)
            as? [String: Any]
        guard let arguments = config?["ProgramArguments"] as? [String], arguments.count == 5,
            config?["Label"] as? String == paths.label,
            arguments[0] == paths.executable.path, Array(arguments[1...3]) == ["service", "run", "--file"],
            arguments[4].hasPrefix("/")
        else {
            throw LatchError("invalid installed service configuration", exitCode: 74)
        }
        return arguments[4]
    }

    static func update(rollback: Bool, timeout: Double, restartService: Bool) throws {
        let path = try installedPath()
        let scheduler = try Scheduler(path: path)
        let source = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        let restarted = try ServiceUpdate.apply(
            source: source, target: executable, updates: paths.updates, scheduler: scheduler, rollback: rollback,
            timeout: timeout, restartService: restartService, expectedIdentifier: InstallationPaths.identifier,
            plist: ServicePlist(url: plist, contents: try refreshedConfiguration(paths: paths)),
            service: UpdateServiceControl(
                loaded: isLoaded,
                revision: { try SchedulerService.status(in: scheduler.directory).serviceRevision },
                stop: stopIfLoaded,
                start: {
                    try launchctl(["bootstrap", domain, plist.path])
                    try waitUntilRunning(path: path)
                }))
        print(
            "\(rollback ? "Rolled back" : "Updated") \(executable.path)\nService: \(restarted ? "restarted" : "unchanged")\nReconnect MCP hosts before submitting new work; retrieve retained results by job ID."
        )
    }

    private static func waitUntilRunning(path: String) throws {
        let scheduler = try Scheduler(path: path)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if (try? SchedulerService.requireRunning(in: scheduler.directory)) != nil {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw LatchError("service did not start; inspect \(paths.logs.path)/service-error.log", exitCode: 69)
    }

    private static func hasGUISession() -> Bool {
        (try? invoke(["print", "gui/\(getuid())"], quiet: true)) == 0
    }

    private static func loadedDomains() throws -> [String] {
        try domains(uid: getuid()).filter { try invoke(["print", "\($0)/\(label)"], quiet: true) == 0 }
    }

    private static func isLoaded() throws -> Bool {
        try !loadedDomains().isEmpty
    }

    // Both domains can hold the agent at once (see SchedulerService.run); stop every copy so a waiting
    // one does not take over.
    private static func stopIfLoaded() throws {
        for loaded in try loadedDomains() {
            try launchctl(["bootout", "\(loaded)/\(label)"])
        }
    }

    private static func launchctl(_ arguments: [String]) throws {
        let status = try invoke(arguments, quiet: false)
        guard status == 0 else { throw LatchError("launchctl \(arguments[0]) failed (\(status))", exitCode: 69) }
    }

    private static func invoke(_ arguments: [String], quiet: Bool) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        if quiet {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

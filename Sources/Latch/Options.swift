import Foundation

struct Options {
    enum Command: String {
        case run, benchmark, wait, status, sensors, service, view, mcp, update, rollback, help
        case list, prioritize, clear, stop, tui
        case version = "--version"
        case about = "--about"
    }

    enum ServiceAction: String { case run, install, start, stop, status, uninstall }

    var command: Command
    var file: String?
    var exclusive = false
    var timeout: Double?
    var childArguments: [String] = []
    var taskName: String?
    var owner: String?
    var sessionID: String?
    var requirements = TaskRequirements()
    var standalone = false
    var serviceAction: ServiceAction?
    var restartService = false
    var jobID: String?
    var verbose = false
    var json = false
    var refreshInterval: Double?
    var helpCommand: Command?
    var helpServiceAction: ServiceAction?

    /// Notices the caller prints to stderr: a label taken from the environment that was ignored.
    var warnings: [String] = []

    /// An owner or session label: 1–128 bytes of UTF-8, the unit MCP counts, so both entry points accept the same text.
    private static func label(_ value: String, for what: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 128 else { throw LatchError("\(what) must contain 1–128 bytes") }
        return value
    }

    init(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard let first = arguments.first else {
            command = .help
            return
        }
        if ["help", "--help", "-h"].contains(first) {
            command = .help
            if first != "help", arguments.count != 1 {
                throw LatchError("use latch help COMMAND or latch COMMAND --help")
            }
            if arguments.count > 1 {
                guard arguments.count <= 3, let target = Command(rawValue: arguments[1]), target != .help else {
                    throw LatchError("expected a command after help")
                }
                helpCommand = target
                if arguments.count == 3 {
                    guard target == .service, let action = ServiceAction(rawValue: arguments[2]) else {
                        throw LatchError("expected a service action after help service")
                    }
                    helpServiceAction = action
                }
            }
            return
        }
        if first == "--version" {
            guard arguments.count == 1 else { throw LatchError("unexpected arguments after version") }
            command = .version
            return
        }
        if first == "--about" {
            guard arguments.count == 1 else { throw LatchError("unexpected arguments after about") }
            command = .about
            return
        }
        if first == "schedule" {
            throw LatchError(
                "schedule was replaced by 'latch run' (concurrent default, --exclusive for exclusive) and 'latch benchmark' (thermal + quiet window); see latch --help"
            )
        }
        if first == "guard" {
            throw LatchError("guard was retired; use 'latch run' or 'latch benchmark' to queue and protect a command")
        }
        guard let command = Command(rawValue: first) else {
            throw LatchError("unknown command '\(first)'; see latch --help")
        }
        self.command = command
        var index = 1
        if command == .service {
            if arguments.count > 1, ["--help", "-h"].contains(arguments[1]) {
                guard arguments.count == 2 else { throw LatchError("unexpected arguments after service help") }
                self.command = .help
                helpCommand = .service
                return
            }
            guard arguments.count > 1, let action = ServiceAction(rawValue: arguments[1]) else {
                throw LatchError(
                    "service requires run, install, start, stop, status, or uninstall; see latch service --help")
            }
            serviceAction = action
            index = 2
        }
        let valueOptions: Set<String> = [
            "--file", "--timeout", "--name", "--mode", "--cpu", "--memory-mib",
            "--max-cpu-temp", "--max-gpu-temp", "--cooldown", "--interval", "--owner", "--session", "--stall-timeout",
        ]
        var seen: Set<String> = []
        var operandsOnly = false
        while index < arguments.count {
            let raw = arguments[index]
            index += 1
            if !operandsOnly, raw == "--" {
                if command == .run || command == .benchmark {
                    childArguments = Array(arguments[index...])
                    break
                }
                operandsOnly = true
                continue
            }
            if operandsOnly || !raw.hasPrefix("-") {
                if command == .run || command == .benchmark {
                    throw LatchError("\(command.rawValue) requires -- before the command")
                }
                guard command == .prioritize, jobID == nil, let id = UUID(uuidString: raw) else {
                    throw LatchError("unexpected operand '\(raw)'; see latch \(command.rawValue) --help")
                }
                jobID = id.uuidString
                continue
            }
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let argument = String(parts[0])
            let inlineValue = parts.count == 2 ? String(parts[1]) : nil
            if inlineValue != nil, !valueOptions.contains(argument) {
                throw LatchError("option '\(argument)' does not accept a value")
            }
            if !seen.insert(argument).inserted {
                throw LatchError("duplicate option '\(argument)'")
            }
            func optionValue() throws -> String {
                if let inlineValue { return inlineValue }
                guard index < arguments.count, !arguments[index].hasPrefix("--"), arguments[index] != "-h" else {
                    throw LatchError(
                        "\(argument) requires a value; use \(argument)=VALUE for a value beginning with '-'")
                }
                let result = arguments[index]
                index += 1
                return result
            }
            switch argument {
            case "--interval":
                let text = try optionValue()
                guard command == .tui, let value = Double(text), value.isFinite, (0.5...60).contains(value) else {
                    throw LatchError("--interval requires 0.5–60 seconds for tui")
                }
                refreshInterval = value
            case "--help", "-h":
                helpCommand = command
                helpServiceAction = serviceAction
                self.command = .help
                return
            case "--verbose", "--json":
                guard [.view, .sensors, .list, .service].contains(command) else {
                    throw LatchError("\(argument) is only valid for diagnostic commands")
                }
                if argument == "--verbose" { verbose = true } else { json = true }
            case "--file":
                if command == .service, let action = serviceAction, [.start, .stop, .uninstall].contains(action) {
                    throw LatchError("service \(action.rawValue) uses the installed configuration; --file is not valid")
                }
                let path = try optionValue()
                guard ![.sensors, .update, .rollback].contains(command), file == nil, !path.isEmpty
                else {
                    throw LatchError("--file requires one nonempty path")
                }
                file = path
            case "--exclusive":
                guard command == .run, !exclusive else {
                    throw LatchError("--exclusive may be specified once for run")
                }
                exclusive = true
            case "--shared":
                throw LatchError("--shared is now the default for 'latch run'; omit it")
            case "--benchmark":
                throw LatchError("use 'latch benchmark' instead of --benchmark")
            case "--mode":
                throw LatchError(
                    "--mode was replaced: 'latch run' is concurrent, 'latch run --exclusive' is exclusive, and 'latch benchmark' adds thermal/quiet-window guards"
                )
            case "--timeout":
                let text = try optionValue()
                guard [.run, .benchmark, .wait, .update, .rollback].contains(command), timeout == nil,
                    let value = Double(text), value.isFinite,
                    value >= 0, value <= Double(Int32.max)
                else {
                    throw LatchError(
                        "--timeout requires seconds between 0 and \(Int32.max); cannot combine with --no-wait")
                }
                timeout = value
            case "--stall-timeout":
                let text = try optionValue()
                guard [.run, .benchmark].contains(command), let value = Double(text), value.isFinite, value >= 0
                else {
                    throw LatchError("--stall-timeout requires seconds of 0 or more for run or benchmark")
                }
                requirements.stallTimeout = value
            case "--restart-service":
                guard [.update, .rollback].contains(command) else {
                    throw LatchError("--restart-service is only valid for update or rollback")
                }
                restartService = true
            case "--no-wait":
                guard [.run, .benchmark, .wait].contains(command), timeout == nil else {
                    throw LatchError("--no-wait cannot be repeated, combined with --timeout, or used with status")
                }
                timeout = 0
            case "--name", "--cpu", "--memory-mib":
                guard [.run, .benchmark].contains(command) else {
                    throw LatchError("\(argument) requires a value and is only valid for run or benchmark")
                }
                let value = try optionValue()
                switch argument {
                case "--name":
                    guard !value.isEmpty, value.count <= 128 else {
                        throw LatchError("task name must contain 1–128 characters")
                    }
                    taskName = value
                case "--cpu":
                    guard let count = Int(value) else { throw LatchError("--cpu requires an integer core count") }
                    requirements.cpuCores = count
                default:
                    guard let count = Int(value) else { throw LatchError("--memory-mib requires an integer MiB count") }
                    requirements.memoryMiB = count
                }
            case "--owner", "--session":
                guard [.run, .benchmark].contains(command) else {
                    throw LatchError("\(argument) is only valid for run or benchmark")
                }
                if argument == "--owner" {
                    owner = try Self.label(try optionValue(), for: "owner")
                } else {
                    sessionID = try Self.label(try optionValue(), for: "session id")
                }
            case "--gpu", "--io", "--bandwidth":
                guard [.run, .benchmark].contains(command) else {
                    throw LatchError("\(argument) is only valid for run or benchmark")
                }
                if argument == "--gpu" {
                    requirements.gpu = true
                }
                if argument == "--io" {
                    requirements.io = true
                }
                if argument == "--bandwidth" {
                    requirements.bandwidth = true
                }
            case "--standalone":
                guard [.run, .benchmark].contains(command) else {
                    throw LatchError("--standalone is only valid for run or benchmark")
                }
                standalone = true
            case "--max-cpu-temp", "--max-gpu-temp", "--cooldown":
                let text = try optionValue()
                guard command == .benchmark, let value = Double(text), value.isFinite else {
                    throw LatchError(
                        command == .run
                            ? "run has no temperature guard (OS thermalState == nominal always applies); use 'latch benchmark' for temperature/cooldown limits"
                            : "\(argument) requires a finite number for benchmark")
                }
                if requirements.temperatureGuard == nil {
                    requirements.temperatureGuard = TemperatureGuard()
                }
                if argument == "--max-cpu-temp" {
                    requirements.temperatureGuard?.maxCPU = value
                }
                if argument == "--max-gpu-temp" {
                    requirements.temperatureGuard?.maxGPU = value
                }
                if argument == "--cooldown" {
                    requirements.temperatureGuard?.cooldown = value
                }
            default:
                throw LatchError("unknown option '\(argument)'; see latch \(command.rawValue) --help")
            }
        }
        if command == .run || command == .benchmark, childArguments.isEmpty || childArguments[0].isEmpty {
            throw LatchError("\(command.rawValue) requires -- followed by a command")
        }
        if command == .service, verbose || json, serviceAction != .status {
            throw LatchError("--verbose and --json are only valid for service status")
        }
        if verbose && json { throw LatchError("choose --verbose or --json, not both") }
        if command == .prioritize, jobID == nil {
            throw LatchError("prioritize requires one queued job ID from latch list")
        }
        if command == .run {
            requirements.mode = exclusive ? .isolated : .batch
            requirements.measurement = false
        }
        if command == .benchmark {
            requirements.mode = .isolated
            requirements.measurement = true
            if requirements.temperatureGuard == nil {
                requirements.temperatureGuard = TemperatureGuard()
            }
        }
        if [.run, .benchmark].contains(command) {
            // An empty variable counts as unset, so `LATCH_OWNER= latch ...` clears an exported value. A label is
            // advisory, so a malformed variable is reported and ignored instead of blocking every submission.
            for (name, value) in [("LATCH_OWNER", owner), ("LATCH_SESSION_ID", sessionID)] where value == nil {
                guard let text = environment[name], !text.isEmpty else { continue }
                do {
                    let label = try Self.label(text, for: name)
                    if name == "LATCH_OWNER" { owner = label } else { sessionID = label }
                } catch {
                    warnings.append("ignoring \(name): it must contain 1–128 bytes")
                }
            }
            try requirements.validate()
        }
    }

    func resolvedPath(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        if let path = file ?? environment["LATCH_FILE"] {
            guard !path.isEmpty else { throw LatchError("latch file path must not be empty") }
            return path
        }
        let directory = InstallationPaths().state
        try InstallationPaths.privateDirectory(directory)
        return directory.appendingPathComponent("default.lock").path
    }
}

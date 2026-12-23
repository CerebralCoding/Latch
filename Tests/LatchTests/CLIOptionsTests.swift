import Foundation
import Testing

@testable import Latch

@Test func `long option values support both separators without changing child arguments`() throws {
    let command = ["tool", "--name=child", "--help", "--", "", "a b"]
    let options = try Options(
        arguments: [
            "benchmark", "--file=/queue=a=b", "--name=work=a", "--cpu=1", "--memory-mib=4096",
            "--max-cpu-temp=70", "--max-gpu-temp=75", "--cooldown=1", "--timeout=0.25", "--",
        ] + command)
    let separated = try Options(
        arguments: [
            "benchmark", "--file", "/queue=a=b", "--name", "work=a", "--cpu", "1",
            "--memory-mib", "4096", "--max-cpu-temp", "70", "--max-gpu-temp", "75", "--cooldown", "1",
            "--timeout", "0.25", "--",
        ] + command)
    #expect(options.file == separated.file)
    #expect(options.taskName == separated.taskName)
    #expect(options.requirements == separated.requirements)
    #expect(options.timeout == 0.25)
    #expect(options.childArguments == command)
    #expect(separated.childArguments == command)
    #expect(try Options(arguments: ["run", "--file=--help", "--", "tool"]).file == "--help")
    #expect(try Options(arguments: ["run", "--name=--help", "--", "tool"]).taskName == "--help")
}

@Test func `option boundaries distinguish command operands from flags`() throws {
    let id = UUID().uuidString
    #expect(try Options(arguments: ["prioritize", "--file=/queue", "--", id]).jobID == id)
    #expect(try Options(arguments: ["list", "--"]).command == .list)
    #expect(try Options(arguments: ["service", "status", "--json"]).serviceAction == .status)
    for arguments in [
        ["list", "--", "--json"], ["prioritize", "--", id, "--help"],
        ["service", "--file", "/queue", "status"], ["service", "status", "start"],
        ["service", "start", "--file=/queue"], ["service", "stop", "--file", "/queue"],
        ["service", "uninstall", "--file=/queue"],
        ["view", "--file", "--json"], ["run", "--name", "--", "tool"],
        ["view", "--file=/a", "--file", "/b"], ["wait", "--timeout=1", "--timeout", "2"],
        ["view", "--verbose=true"], ["run", "--exclusive=false", "--", "tool"],
        ["--help", "view"],
    ] {
        #expect(throws: LatchError.self) { try Options(arguments: arguments) }
    }
}

@Test func `help is focused and exits without creating queue state`() throws {
    let fixture = try Fixture()
    for arguments in [
        [], ["--help"], ["-h"], ["help"], ["service", "--help"], ["service", "stop", "--help"],
        ["clear", "--help"], ["stop", "-h"], ["prioritize", "--help"], ["benchmark", "--help"],
    ] {
        let scoped = !arguments.isEmpty && ["clear", "stop", "prioritize"].contains(arguments[0])
        let child = try fixture.launch(arguments, includeFile: scoped)
        #expect(try fixture.finish(child) == 0)
        #expect(child.output.contains("latch") || child.output.contains("Latch"))
        #expect(child.errors.isEmpty)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.lockPath))
    #expect(!FileManager.default.fileExists(atPath: fixture.lockPath + ".queue"))
    let overview = CLIHelp.text(for: nil)
    #expect(overview.contains("ordinary"))
    #expect(overview.contains("exclusive"))
    #expect(overview.contains("benchmark"))
    #expect(overview.contains("73"))
    let service = CLIHelp.text(for: .service, service: .stop)
    #expect(service.contains("Usage: latch service stop"))
    #expect(!service.contains("install    "))
    #expect(!service.contains("--verbose"))
    #expect(!service.contains("--file"))
    let status = CLIHelp.text(for: .status)
    #expect(!status.contains("--shared"))
    #expect(!status.contains("--timeout"))
    #expect(CLIHelp.text(for: .run).contains("--exclusive"))
    #expect(CLIHelp.text(for: .run).contains("--gpu"))
    #expect(CLIHelp.text(for: .benchmark).contains("CPU/GPU <=50°C for 10s"))
}

@Test func `three-class CLI maps run, run --exclusive, and benchmark with unified defaults`() throws {
    let ordinary = try Options(arguments: ["run", "--gpu", "--io", "--bandwidth", "--", "tool"])
    #expect(!ordinary.requirements.measurement)
    #expect(ordinary.requirements.temperatureGuard == nil)
    #expect(ordinary.requirements.mode == .batch)
    #expect(ordinary.requirements.gpu && ordinary.requirements.io && ordinary.requirements.bandwidth)

    let exclusive = try Options(arguments: ["run", "--exclusive", "--", "tool"])
    #expect(!exclusive.requirements.measurement)
    #expect(exclusive.requirements.temperatureGuard == nil)
    #expect(exclusive.requirements.mode == .isolated)

    let benchmark = try Options(arguments: ["benchmark", "--", "tool"])
    #expect(benchmark.requirements.measurement)
    #expect(benchmark.requirements.temperatureGuard == TemperatureGuard(maxCPU: 50, maxGPU: 50, cooldown: 10))
    #expect(benchmark.requirements.mode == .isolated)

    let custom = try Options(
        arguments: ["benchmark", "--max-cpu-temp", "70", "--cooldown", "3", "--", "tool"])
    #expect(custom.requirements.measurement)
    #expect(custom.requirements.temperatureGuard == TemperatureGuard(maxCPU: 70, maxGPU: 50, cooldown: 3))

    for invalid in [
        ["schedule", "--", "tool"],
        ["guard"],
        ["run", "--shared", "--", "tool"],
        ["run", "--benchmark", "--", "tool"],
        ["run", "--mode", "batch", "--", "tool"],
        ["run", "--max-cpu-temp", "105", "--", "tool"],
        ["run", "--cooldown", "0", "--", "tool"],
        ["benchmark", "--exclusive", "--", "tool"],
        ["benchmark", "--shared", "--", "tool"],
        ["benchmark", "--mode", "batch", "--", "tool"],
        ["wait", "--exclusive"],
        ["view", "--gpu"],
        ["list", "--cpu", "2"],
    ] {
        #expect(throws: LatchError.self) { try Options(arguments: invalid) }
    }
}

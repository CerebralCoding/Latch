import Darwin
import Foundation
import Testing

@testable import Latch

private func coolSensors(at uptime: Double) -> SensorSnapshot {
    SensorSnapshot(
        sampledAt: Date(), uptime: uptime, cpuCores: 8, cpuActive: 0, busiestCore: 0,
        gpuActive: 0, aneWatts: 0, memoryAvailableMiB: 24000, memoryTotalMiB: 32000,
        memoryPressure: "normal", thermalState: "nominal", diskBytesPerSecond: 0,
        unavailable: [], cpuTemperature: 40, gpuTemperature: 38)
}

@Test func `temperature cooldown requires consecutive cool readings and resets after gaps`() {
    let request = TaskRequirements(mode: .batch, temperatureGuard: TemperatureGuard(cooldown: 2))
    let task = ScheduledTask(id: UUID().uuidString, name: "guard", pid: getpid(), arguments: [], requirements: request)
    var state = SchedulerState(tasks: [task])
    state.record(coolSensors(at: 10))
    #expect(SchedulingPolicy.reason(for: state.tasks[0], in: state, now: 10) != nil)
    state.record(coolSensors(at: 11))
    state.record(coolSensors(at: 12))
    #expect(SchedulingPolicy.reason(for: state.tasks[0], in: state, now: 12) == nil)
    var hot = coolSensors(at: 13)
    hot.cpuTemperature = 60
    state.record(hot)
    #expect(state.tasks[0].coolSince == nil)
    #expect(SchedulingPolicy.reason(for: state.tasks[0], in: state, now: 13)?.contains("temperature guard") == true)
    state.record(coolSensors(at: 14))
    state.record(coolSensors(at: 18))
    #expect(state.tasks[0].coolSince == 18)
    state.record(coolSensors(at: 9))
    #expect(state.tasks[0].coolSince == 9)
    var missing = coolSensors(at: 10)
    missing.gpuTemperature = nil
    state.record(missing)
    #expect(
        SchedulingPolicy.reason(for: state.tasks[0], in: state, now: 10) == "CPU/GPU temperature sensors unavailable")
    #expect(TemperatureGuard(cooldown: 0).reason(sensors: coolSensors(at: 10), since: nil) == nil)
    #expect(TemperatureGuard(cooldown: 0).reason(sensors: missing, since: nil) != nil)
}

@Test func `SMC temperatures decode both formats and reject invalid readings`() {
    #expect(NativeSMC.decodeTemperature([0, 0, 32, 66], type: NativeSMC.key("flt ")) == 40)
    #expect(NativeSMC.decodeTemperature([40, 128], type: NativeSMC.key("sp78")) == 40.5)
    #expect(NativeSMC.decodeTemperature([255, 128], type: NativeSMC.key("sp78")) == nil)
    #expect(NativeSMC.decodeTemperature([0, 0, 128, 127], type: NativeSMC.key("flt ")) == nil)
    #expect(NativeSMC.decodeTemperature([0, 0], type: NativeSMC.key("sp78")) == nil)
    #expect(NativeSMC.decodeTemperature([40], type: NativeSMC.key("sp78")) == nil)
}

@Test func `full SMC scans catch fifth-sensor spikes before benchmark admission`() {
    let cpuKeys: [UInt32] = (0..<5).map { 0x5470_3030 + $0 }
    let gpuKeys: [UInt32] = [0x5467_3030]
    func snapshot(at uptime: Double, readings: [UInt32: Double]) -> SensorSnapshot {
        let temps = NativeSMC.hottestTemperatures(cpuKeys: cpuKeys, gpuKeys: gpuKeys) { readings[$0] }
        var snap = coolSensors(at: uptime)
        snap.cpuTemperature = temps.cpu
        snap.gpuTemperature = temps.gpu
        return snap
    }
    func recordWithHistory(_ sample: SensorSnapshot, history: inout ColdHistory, state: inout SchedulerState) {
        state.record(sample)
        history.observe(sample, state: &state)
    }

    var readings: [UInt32: Double] = [
        cpuKeys[0]: 35, cpuKeys[1]: 35, cpuKeys[2]: 35, cpuKeys[3]: 35, cpuKeys[4]: 30,
        gpuKeys[0]: 32,
    ]

    // Case 1: --cooldown 0 must not admit when a fifth CPU sensor rises to 56C on the last idle tick.
    var zeroCooldownState = SchedulerState()
    for tick in 0..<10 {
        zeroCooldownState.record(snapshot(at: 100 + Double(tick), readings: readings))
    }
    readings[cpuKeys[4]] = 56
    zeroCooldownState.record(snapshot(at: 110, readings: readings))
    let zeroGuard = TemperatureGuard(maxCPU: 50, maxGPU: 50, cooldown: 0)
    let zeroTask = ScheduledTask(
        id: UUID().uuidString, name: "bench-zero", pid: getpid(), arguments: [],
        requirements: TaskRequirements(measurement: true, temperatureGuard: zeroGuard))
    zeroCooldownState.tasks = [zeroTask]
    #expect(zeroCooldownState.sensors?.cpuTemperature == 56)
    #expect(
        SchedulingPolicy.reason(for: zeroCooldownState.tasks[0], in: zeroCooldownState, now: 110)?
            .contains("temperature guard") == true)

    // Case 2a (control): without the fifth-sensor spike, ColdHistory credits prior idle readings.
    readings[cpuKeys[4]] = 30
    var controlHistory = ColdHistory()
    var controlState = SchedulerState()
    for tick in 0...10 {
        recordWithHistory(
            snapshot(at: 200 + Double(tick), readings: readings), history: &controlHistory, state: &controlState)
    }
    let controlTask = ScheduledTask(
        id: UUID().uuidString, name: "bench-control", pid: getpid(), arguments: [],
        requirements: TaskRequirements(measurement: true, temperatureGuard: TemperatureGuard()),
        queuedUptime: 211)
    controlState.tasks = [controlTask]
    recordWithHistory(snapshot(at: 211, readings: readings), history: &controlHistory, state: &controlState)
    #expect(controlState.tasks[0].coolSince == 200)
    #expect(SchedulingPolicy.reason(for: controlState.tasks[0], in: controlState, now: 211) == nil)

    // Case 2b (spike): a 56C fifth-sensor spike on the last idle tick restarts ColdHistory at 211
    // even if the sensor cools back to 30C before the next scan.
    var spikeHistory = ColdHistory()
    var spikeState = SchedulerState()
    for tick in 0..<10 {
        recordWithHistory(
            snapshot(at: 200 + Double(tick), readings: readings), history: &spikeHistory, state: &spikeState)
    }
    readings[cpuKeys[4]] = 56
    recordWithHistory(snapshot(at: 210, readings: readings), history: &spikeHistory, state: &spikeState)
    let spikeTask = ScheduledTask(
        id: UUID().uuidString, name: "bench-spike", pid: getpid(), arguments: [],
        requirements: TaskRequirements(measurement: true, temperatureGuard: TemperatureGuard()),
        queuedUptime: 211)
    spikeState.tasks = [spikeTask]
    readings[cpuKeys[4]] = 30
    recordWithHistory(snapshot(at: 211, readings: readings), history: &spikeHistory, state: &spikeState)
    #expect(spikeState.tasks[0].coolSince == 211)
    #expect(
        SchedulingPolicy.reason(for: spikeState.tasks[0], in: spikeState, now: 211)
            == "waiting for 10.0 seconds below temperature limits")
}

@Test func `service sampling options reuse counters while idle and reset across job completions`() throws {
    var state = SchedulerState()

    let idle = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(idle.reuseBaseline == true)

    let unguardedQueued = ScheduledTask(
        id: UUID().uuidString, name: "ordinary", pid: getpid(), arguments: [],
        requirements: TaskRequirements(mode: .batch))
    state.tasks = [unguardedQueued]
    let queuedPlan = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(queuedPlan.reuseBaseline == true)

    state.tasks[0].state = .running
    let runningPlan = SchedulerService.samplingOptions(
        for: state, sawActiveWork: true, previousCompletedAt: nil)
    #expect(runningPlan.reuseBaseline == true)

    // Ending active work forces a fresh baseline so post-completion samples never overlap the finished job.
    state.tasks = []
    let endedPlan = SchedulerService.samplingOptions(for: state, sawActiveWork: true, previousCompletedAt: nil)
    #expect(endedPlan.reuseBaseline == false)

    let submission = try MCPSubmission([
        "requestKey": "done", "name": "done", "executable": "/usr/bin/true",
        "workingDirectory": "/", "classification": "ordinary",
    ])
    state.jobs = [DurableJobRecord(id: UUID().uuidString, submission: submission, state: "completed", complete: true)]
    let completedPlan = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(completedPlan.reuseBaseline == false)

    #expect(SchedulerService.shouldResetBaselineAfterRefresh(after: state, previousCompletedAt: nil) == true)
    let completedAt = SchedulerService.latestCompletedJobAt(in: state)
    #expect(SchedulerService.shouldResetBaselineAfterRefresh(after: state, previousCompletedAt: completedAt) == false)
    state.sensorError = "read failed"
    #expect(SchedulerService.shouldResetBaselineAfterRefresh(after: state, previousCompletedAt: completedAt) == true)
}

@Test func `native sensors continuous reuse advances without sleeping and reset restores fresh window`() throws {
    let sensors = NativeSensors()
    let options = NativeSensors.SamplingOptions(reuseBaseline: true)
    let first = try sensors.read(options: options)
    Thread.sleep(forTimeInterval: 0.25)
    let beforeReuseRead = ProcessInfo.processInfo.systemUptime
    let second = try sensors.read(options: options)
    let reuseDuration = ProcessInfo.processInfo.systemUptime - beforeReuseRead
    #expect(second.uptime > first.uptime)
    #expect(second.cpuCores == first.cpuCores)
    #expect((0...1).contains(second.cpuActive))
    #expect(reuseDuration < 0.19)

    sensors.resetBaseline()
    // Sleep past minimumDeltaSeconds so only an actually cleared baseline forces the 0.2s fresh window.
    Thread.sleep(forTimeInterval: 0.25)
    let beforeResetRead = ProcessInfo.processInfo.systemUptime
    let third = try sensors.read(options: options)
    let resetDuration = ProcessInfo.processInfo.systemUptime - beforeResetRead
    #expect(third.uptime > second.uptime)
    #expect(resetDuration >= 0.19)
}

@Test func `service and benchmark options validate temperature limits`() throws {
    let options = try Options(arguments: [
        "benchmark", "--max-cpu-temp", "48", "--max-gpu-temp", "49", "--cooldown", "3.5", "--timeout",
        "60", "--", "true",
    ])
    #expect(options.requirements.temperatureGuard == TemperatureGuard(maxCPU: 48, maxGPU: 49, cooldown: 3.5))
    #expect(try Options(arguments: ["service", "install"]).serviceAction == .install)
    for arguments in [
        ["service"], ["service", "start", "stop"], ["benchmark", "--cooldown", "nan", "--", "true"],
        ["benchmark", "--cooldown", "-1", "--", "true"], ["benchmark", "--max-cpu-temp", "126", "--", "true"],
        ["benchmark", "--max-gpu-temp", "0", "--", "true"], ["guard"], ["list", "--standalone"],
    ] {
        #expect(throws: LatchError.self) { try Options(arguments: arguments) }
    }
}

private func waitForTask(_ scheduler: Scheduler, state: ScheduledTask.State = .queued) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 4
    while ProcessInfo.processInfo.systemUptime < deadline {
        if try scheduler.snapshot().tasks.contains(where: { $0.state == state }) {
            return
        }
        Thread.sleep(forTimeInterval: 0.01)
    }
    throw LatchError("test task did not reach \(state)")
}

private func fakeService(_ scheduler: Scheduler) throws -> FileLatch {
    let lease = try FileLatch(path: scheduler.directory.appendingPathComponent("service.lock").path)
    try lease.acquire(shared: false, timeout: 0)
    let status = SchedulerService.Status(
        running: true, pid: getpid(), path: scheduler.path, serviceRevision: BuildIdentity.serviceRevision)
    try JSONEncoder().encode(status).write(
        to: scheduler.directory.appendingPathComponent("service.json"), options: .atomic)
    return lease
}

@Test func `a full durable queue admits a measurement after continuous cool samples`() throws {
    let fixture = try Fixture()
    let scheduler = try Scheduler(path: fixture.lockPath)
    let service = try fakeService(scheduler)
    let jobs = try DurableJobs(scheduler: scheduler)
    func publishCoolSamples(seconds: Int) throws -> SchedulerState {
        try scheduler.transaction { state in
            guard !state.tasks.contains(where: { $0.state == .running }) else { return state }
            let now = ProcessInfo.processInfo.systemUptime
            for offset in 0...seconds {
                var sensors = coolSensors(at: now - Double(seconds - offset))
                sensors.cpuCores = MachineCapacity.machine.cpuCores
                sensors.memoryTotalMiB = MachineCapacity.machine.memoryMiB
                sensors.memoryAvailableMiB = sensors.memoryTotalMiB * 3 / 4
                state.record(sensors)
            }
            return state
        }
    }
    var ids: [String] = []
    for index in 0..<DurableJobs.globalOutstandingLimit {
        let submission = try MCPSubmission([
            "requestKey": .string(UUID().uuidString), "name": .string("measurement \(index)"),
            "executable": "/bin/sleep", "arguments": ["30"], "classification": "benchmark",
            "workingDirectory": .string(fixture.directory.path),
        ])
        ids.append(try jobs.submit(submission).id)
    }
    // Accepted tickets fill the queue; only its FIFO head needs a worker to test admission.
    try jobs.launch(try #require(ids.first), executable: fixture.executable)
    try withExtendedLifetime(service) {
        let readyDeadline = ProcessInfo.processInfo.systemUptime + 20
        var state = try scheduler.snapshot()
        while state.tasks.first?.pid == 0,
            ProcessInfo.processInfo.systemUptime < readyDeadline
        {
            Thread.sleep(forTimeInterval: 0.05)
            state = try scheduler.snapshot()
        }
        try #require((state.tasks.first?.pid ?? 0) > 0)
        state = try publishCoolSamples(seconds: 9)
        let sensors = try #require(state.sensors)
        #expect(state.tasks.allSatisfy { $0.state == .queued })
        #expect(
            SchedulingPolicy.reason(for: state.tasks[0], in: state, now: sensors.uptime)
                == "waiting for 10.0 seconds below temperature limits")
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while !state.tasks.contains(where: { $0.state == .running }),
            ProcessInfo.processInfo.systemUptime < deadline
        {
            _ = try publishCoolSamples(seconds: 10)
            Thread.sleep(forTimeInterval: 0.01)
            state = try scheduler.snapshot()
        }
        #expect(state.tasks.map(\.id) == ids)
        #expect(state.tasks.first?.state == .running)
        #expect(state.tasks.dropFirst().allSatisfy { $0.state == .queued })
        let admission = try #require(state.tasks.first?.admission)
        let since = try #require(state.tasks.first?.coolSince)
        #expect(admission.sensors.uptime - since >= 10)
    }
}

@Test func `service clients wake from published sensors and preserve command output`() throws {
    let fixture = try Fixture()
    let scheduler = try Scheduler(path: fixture.lockPath)
    let service = try fakeService(scheduler)
    try withExtendedLifetime(service) {
        let child = try fixture.launch([
            "benchmark", "--cooldown", "2", "--", "/usr/bin/printf", "%s", "admitted",
        ])
        try waitForTask(scheduler)
        #expect(child.process.isRunning)
        #expect(try scheduler.snapshot().sensors == nil)
        let now = ProcessInfo.processInfo.systemUptime
        try scheduler.transaction {
            $0.record(coolSensors(at: now - 2))
            $0.record(coolSensors(at: now - 1))
            $0.record(coolSensors(at: now))
        }
        #expect(try fixture.finish(child) == 0)
        #expect(child.output == "admitted")
        #expect(try scheduler.snapshot().tasks.isEmpty)
    }
}

@Test func `service keeps sampling while idle and behind exclusive work and fails parked clients closed on loss`()
    throws
{
    let fixture = try Fixture()
    let scheduler = try Scheduler(path: fixture.lockPath)
    let holder = try FileLatch(path: fixture.lockPath)
    try holder.acquire(shared: false, timeout: 0)
    try withExtendedLifetime(holder) {
        let service = try fixture.launch(["service", "run"])
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while (try? SchedulerService.requireRunning(in: scheduler.directory)) == nil,
            ProcessInfo.processInfo.systemUptime < deadline
        {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(try SchedulerService.requireRunning(in: scheduler.directory) == service.process.processIdentifier)
        let duplicate = try fixture.launch(["service", "run"])
        #expect(try fixture.finish(duplicate) == 75)
        let sampleDeadline = ProcessInfo.processInfo.systemUptime + 5
        while try scheduler.snapshot().lastSensorAttempt == nil,
            ProcessInfo.processInfo.systemUptime < sampleDeadline
        {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let first = try #require(scheduler.snapshot().lastSensorAttempt)
        while (try scheduler.snapshot().lastSensorAttempt ?? 0) <= first,
            ProcessInfo.processInfo.systemUptime < sampleDeadline
        {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(try #require(scheduler.snapshot().lastSensorAttempt) > first)
        #expect(try scheduler.snapshot().tasks.isEmpty)
        let child = try fixture.launch(["benchmark", "--", "/bin/sleep", "30"])
        try waitForTask(scheduler)
        let idleSample = try #require(scheduler.snapshot().lastSensorAttempt)
        let activeDeadline = ProcessInfo.processInfo.systemUptime + 5
        while (try scheduler.snapshot().lastSensorAttempt ?? 0) <= idleSample,
            ProcessInfo.processInfo.systemUptime < activeDeadline
        {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(try #require(scheduler.snapshot().lastSensorAttempt) > idleSample)
        #expect(kill(service.process.processIdentifier, SIGTERM) == 0)
        #expect(try fixture.finish(service) == SIGTERM)
        #expect(try fixture.finish(child) == 69)
        #expect(try scheduler.snapshot().tasks.isEmpty)
        #expect(try !SchedulerService.status(in: scheduler.directory).running)
    }
}

@Test func `running telemetry and samples overlapping completion cannot earn measurement readiness`() {
    var running = ScheduledTask(
        id: UUID().uuidString, name: "work", pid: getpid(), arguments: [],
        requirements: TaskRequirements(), state: .running)
    running.startedAt = Date()
    let next = ScheduledTask(
        id: UUID().uuidString, name: "measurement", pid: getpid(), arguments: [],
        requirements: TaskRequirements(measurement: true, temperatureGuard: TemperatureGuard(cooldown: 2)))
    var state = SchedulerState(tasks: [running, next])
    for time in 10...12 { state.record(coolSensors(at: Double(time))) }
    #expect(state.sensors?.uptime == 12)
    #expect(state.idleBaseline == nil)
    #expect(state.quietSince == nil)
    #expect(state.tasks[1].coolSince == nil)
    state.tasks.removeFirst()
    state.record(coolSensors(at: 13), workloadActive: true)
    #expect(state.idleBaseline == nil)
    #expect(state.quietSince == nil)
    #expect(state.tasks[0].coolSince == nil)
    state.record(coolSensors(at: 14))
    state.record(coolSensors(at: 15))
    #expect(SchedulingPolicy.reason(for: state.tasks[0], in: state, now: 15) != nil)
    state.record(coolSensors(at: 16))
    #expect(SchedulingPolicy.reason(for: state.tasks[0], in: state, now: 16) == nil)
}

@Test func `running commands retain leases after the service stops`() throws {
    let fixture = try Fixture()
    let scheduler = try Scheduler(path: fixture.lockPath)
    let service = try fakeService(scheduler)
    let child = try fixture.launch(["run", "--", "/bin/sleep", "30"])
    try waitForTask(scheduler)
    try scheduler.transaction { $0.record(coolSensors(at: ProcessInfo.processInfo.systemUptime)) }
    try waitForTask(scheduler, state: .running)
    service.release()
    #expect(try !SchedulerService.status(in: scheduler.directory).running)
    #expect(child.process.isRunning)
    #expect(try scheduler.snapshot().tasks.first?.state == .running)
    let probe = try FileLatch(path: fixture.lockPath)
    #expect(throws: LatchError.self) { try probe.acquire(shared: false, timeout: 0) }
    #expect(kill(child.process.processIdentifier, SIGTERM) == 0)
    #expect(try fixture.finish(child) == SIGTERM)
    #expect(try scheduler.snapshot().tasks.isEmpty)
}

@Test func `benchmark times out without the client collecting sensors`() throws {
    let fixture = try Fixture()
    let scheduler = try Scheduler(path: fixture.lockPath)
    let service = try fakeService(scheduler)
    try withExtendedLifetime(service) {
        let child = try fixture.launch(["benchmark", "--timeout", "0.1", "--", "/usr/bin/true"])
        #expect(try fixture.finish(child) == 75)
        #expect(child.errors.contains("fresh sensors"))
        #expect(try scheduler.snapshot().lastSensorAttempt == nil)
        #expect(try scheduler.snapshot().tasks.isEmpty)
    }
}

@Test func `launch agent configuration uses stable executable and the selected latch`() throws {
    let config = ServiceInstallation.configuration(
        executable: "/path with spaces/latch", path: "/state/custom.lock", logs: "/logs")
    let data = try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0)
    let decoded = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(
        decoded["ProgramArguments"] as? [String] == [
            "/path with spaces/latch", "service", "run", "--file", "/state/custom.lock",
        ])
    #expect(decoded["KeepAlive"] as? Bool == true)
    #expect(decoded["Label"] as? String == InstallationPaths.serviceIdentifier)
    #expect(decoded["RunAtLoad"] as? Bool == true)
    #expect(decoded["UserName"] == nil)
    #expect(decoded["LimitLoadToSessionType"] as? [String] == ["Aqua", "Background"])
}

@Test func `service loads into the background domain when nobody is logged in at the console`() {
    #expect(ServiceInstallation.domain(uid: 501, guiSession: true) == "gui/501")
    #expect(ServiceInstallation.domain(uid: 501, guiSession: false) == "user/501")
    #expect(ServiceInstallation.domains(uid: 501) == ["gui/501", "user/501"])
}

@Test func `only a launchd-started scheduler waits for the latch`() {
    #expect(ServiceInstallation.launchedByService(["XPC_SERVICE_NAME": ServiceInstallation.label]))
    #expect(!ServiceInstallation.launchedByService(["XPC_SERVICE_NAME": "com.example.other"]))
    #expect(!ServiceInstallation.launchedByService([:]))
}

@Test func `planning view explains queue order headroom and stale sensors without sampling`() throws {
    let fixture = try Fixture()
    var samples = 0
    let scheduler = try Scheduler(path: fixture.lockPath) {
        samples += 1
        return coolSensors(at: ProcessInfo.processInfo.systemUptime)
    }
    let service = try fakeService(scheduler)
    let running = try scheduler.reserve(
        name: "build", arguments: [], requirements: TaskRequirements(mode: .batch, cpuCores: 2, memoryMiB: 2048),
        timeout: 0)
    let id = UUID().uuidString
    let lease = try FileLatch(path: scheduler.directory.appendingPathComponent(id + ".lease").path)
    try lease.acquire(shared: false, timeout: 0)
    try withExtendedLifetime((service, running, lease)) {
        try scheduler.transaction {
            $0.tasks.append(
                ScheduledTask(
                    id: id, name: "benchmark", pid: getpid(), arguments: [],
                    requirements: TaskRequirements(temperatureGuard: TemperatureGuard())))
        }
        let view = try SchedulerView(scheduler: scheduler)
        #expect(view.sensorsFresh)
        #expect(view.processLatch == "shared")
        #expect(view.capacity.reservedCPUCores == 2)
        #expect(view.capacity.batchCPUHeadroom == 6)
        #expect(view.capacity.memoryHeadroomMiB == 18752)
        #expect(view.nextTaskID == id)
        #expect(view.tasks[1].queuePosition == 1)
        #expect(view.tasks[1].blockedBy == "waiting for running tasks to drain")
        #expect(view.tasks[1].cooldownRemainingSeconds == 10)
        try scheduler.transaction { $0.sensors?.uptime -= 10 }
        let stale = try SchedulerView(scheduler: scheduler)
        #expect(!stale.sensorsFresh)
        #expect(stale.capacity.batchCPUHeadroom == nil)
        #expect(stale.capacity.memoryHeadroomMiB == nil)
        let child = try fixture.launch(["view", "--json"])
        #expect(try fixture.finish(child) == 0)
        let json = try #require(JSONSerialization.jsonObject(with: Data(child.output.utf8)) as? [String: Any])
        #expect(json["version"] as? Int == 1)
        #expect(json["sensorsFresh"] as? Bool == false)
        #expect(samples == 1)
    }
}

@Test func `completion of running work restarts queued cooldowns`() throws {
    let fixture = try Fixture()
    let scheduler = try Scheduler(path: fixture.lockPath) { coolSensors(at: ProcessInfo.processInfo.systemUptime) }
    var running: TaskReservation? = try scheduler.reserve(
        name: "build", arguments: [], requirements: TaskRequirements(mode: .batch), timeout: 0)
    let id = UUID().uuidString
    let lease = try FileLatch(path: scheduler.directory.appendingPathComponent(id + ".lease").path)
    try lease.acquire(shared: false, timeout: 0)
    try withExtendedLifetime(lease) {
        try scheduler.transaction {
            $0.tasks.append(
                ScheduledTask(
                    id: id, name: "next", pid: getpid(), arguments: [],
                    requirements: TaskRequirements(temperatureGuard: TemperatureGuard()), coolSince: 1))
        }
        #expect(try scheduler.snapshot().tasks.last?.coolSince == 1)
        withExtendedLifetime(running) {}
        running = nil
        #expect(try scheduler.snapshot().tasks.last?.coolSince == nil)
    }
}

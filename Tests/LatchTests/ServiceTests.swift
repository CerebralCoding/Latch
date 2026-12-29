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

@Test func `SMC temperature cache tracks hotspots and resweeps on spikes, expiry, dropouts, or missing sensors`() {
    let cpuKeys: [UInt32] = (0..<20).map { 0x5470_3030 + $0 }
    let gpuKeys: [UInt32] = (0..<40).map { 0x5467_3030 + $0 }
    var values: [UInt32: Double] = [:]
    for (index, key) in cpuKeys.enumerated() { values[key] = 30.0 + Double(index) * 0.25 }
    for (index, key) in gpuKeys.enumerated() { values[key] = 28.0 + Double(index) * 0.1 }
    var reads = 0
    func read(_ key: UInt32) -> Double? {
        reads += 1
        return values[key]
    }

    var cache = SMCTemperatureCache()

    let first = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 100, read: read)
    #expect(reads == 60)
    #expect(first.cpu == 34.75)
    #expect(first.gpu == 31.9)

    reads = 0
    let fast = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 101, read: read)
    #expect(reads == 8)
    #expect(fast.cpu == 34.75)
    #expect(fast.gpu == 31.9)

    values[cpuKeys[19]] = 36.65
    reads = 0
    let subThresholdCPU = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 101.5, read: read)
    #expect(reads == 8)
    #expect(subThresholdCPU.cpu == 36.65)

    values[cpuKeys[19]] = 36.75
    values[cpuKeys[0]] = 42.5
    reads = 0
    let cpuSpiked = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 102, read: read)
    #expect(reads == 8 + 60)
    #expect(cpuSpiked.cpu == 42.5)

    reads = 0
    let tracked = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 103, read: read)
    #expect(reads == 8)
    #expect(tracked.cpu == 42.5)

    values[gpuKeys[39]] = 33.8
    reads = 0
    _ = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 103.5, read: read)
    #expect(reads == 8)

    values[gpuKeys[39]] = 33.9
    values[gpuKeys[0]] = 51.0
    reads = 0
    let gpuSpiked = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 104, read: read)
    #expect(reads == 8 + 60)
    #expect(gpuSpiked.gpu == 51.0)

    reads = 0
    _ = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 109, read: read)
    #expect(reads == 60)

    reads = 0
    _ = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: true, now: 110, read: read)
    #expect(reads == 60)

    reads = 0
    _ = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 50, read: read)
    #expect(reads == 60)

    for key in [cpuKeys[0], cpuKeys[19], cpuKeys[18], cpuKeys[17]] { values.removeValue(forKey: key) }
    reads = 0
    let recoveredCPU = cache.sample(cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 51, read: read)
    #expect(reads == 8 + 60)
    #expect(recoveredCPU.cpu == 34.0)

    var gpuMissingValues: [UInt32: Double] = [:]
    for (index, key) in cpuKeys.enumerated() { gpuMissingValues[key] = 30.0 + Double(index) * 0.25 }
    for (index, key) in gpuKeys.enumerated() { gpuMissingValues[key] = 28.0 + Double(index) * 0.1 }
    var gpuMissingCache = SMCTemperatureCache()
    _ = gpuMissingCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 100, read: { gpuMissingValues[$0] })
    for key in [gpuKeys[39], gpuKeys[38], gpuKeys[37], gpuKeys[36]] { gpuMissingValues.removeValue(forKey: key) }
    reads = 0
    let recoveredGPU = gpuMissingCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 101,
        read: {
            reads += 1
            return gpuMissingValues[$0]
        })
    #expect(reads == 8 + 60)
    #expect(recoveredGPU.gpu == 31.5)

    // Asymmetric sensor families still cache when one family exceeds hotKeyCount.
    let smallCPU = Array(cpuKeys.prefix(2))
    let largeGPU = Array(gpuKeys.prefix(12))
    var asymValues: [UInt32: Double] = [:]
    for (index, key) in smallCPU.enumerated() { asymValues[key] = 30.0 + Double(index) }
    for (index, key) in largeGPU.enumerated() { asymValues[key] = 28.0 + Double(index) }
    var asymCache = SMCTemperatureCache()
    reads = 0
    _ = asymCache.sample(
        cpuKeys: smallCPU, gpuKeys: largeGPU, fullSweep: false, now: 10,
        read: {
            reads += 1
            return asymValues[$0]
        })
    #expect(reads == 14)
    reads = 0
    _ = asymCache.sample(
        cpuKeys: smallCPU, gpuKeys: largeGPU, fullSweep: false, now: 11,
        read: {
            reads += 1
            return asymValues[$0]
        })
    #expect(reads == 6)

    // Partial sweep dropout must not pin a degraded hot-key subset once keys recover.
    var dropoutCache = SMCTemperatureCache()
    var dropoutValues: [UInt32: Double] = [cpuKeys[0]: 30.0]
    for (index, key) in gpuKeys.enumerated() { dropoutValues[key] = 28.0 + Double(index) * 0.1 }
    reads = 0
    let partial = dropoutCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 200,
        read: {
            reads += 1
            return dropoutValues[$0]
        })
    #expect(reads == 60)
    #expect(partial.cpu == 30.0)
    for (index, key) in cpuKeys.enumerated() { dropoutValues[key] = 30.0 + Double(index) }
    dropoutValues[cpuKeys[19]] = 85.0
    reads = 0
    let afterRecovery = dropoutCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 201,
        read: {
            reads += 1
            return dropoutValues[$0]
        })
    #expect(reads == 60)
    #expect(afterRecovery.cpu == 85.0)

    // Mid-uptime dropout below peak valid count (20 -> 19) must force a resweep on the next tick.
    dropoutValues.removeValue(forKey: cpuKeys[18])
    reads = 0
    _ = dropoutCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 206,
        read: {
            reads += 1
            return dropoutValues[$0]
        })
    #expect(reads == 60)
    dropoutValues[cpuKeys[18]] = 91.0
    reads = 0
    let afterMidDropout = dropoutCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 207,
        read: {
            reads += 1
            return dropoutValues[$0]
        })
    #expect(reads == 60)
    #expect(afterMidDropout.cpu == 91.0)

    // GPU partial sweep dropout must also trigger an immediate resweep on recovery.
    var gpuDropoutCache = SMCTemperatureCache()
    var gpuDropoutValues: [UInt32: Double] = [gpuKeys[0]: 28.0]
    for (index, key) in cpuKeys.enumerated() { gpuDropoutValues[key] = 30.0 + Double(index) * 0.25 }
    reads = 0
    let gpuPartial = gpuDropoutCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 300,
        read: {
            reads += 1
            return gpuDropoutValues[$0]
        })
    #expect(reads == 60)
    #expect(gpuPartial.gpu == 28.0)
    for (index, key) in gpuKeys.enumerated() { gpuDropoutValues[key] = 28.0 + Double(index) }
    gpuDropoutValues[gpuKeys[39]] = 84.0
    reads = 0
    let gpuAfterRecovery = gpuDropoutCache.sample(
        cpuKeys: cpuKeys, gpuKeys: gpuKeys, fullSweep: false, now: 301,
        read: {
            reads += 1
            return gpuDropoutValues[$0]
        })
    #expect(reads == 60)
    #expect(gpuAfterRecovery.gpu == 84.0)
}

@Test func `service sampling options keep full sweeps under work and reset across job completions`() throws {
    var state = SchedulerState()

    let idle = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(idle.reuseBaseline == true)
    #expect(idle.fullTemperatureSweep == false)

    let unguardedQueued = ScheduledTask(
        id: UUID().uuidString, name: "ordinary", pid: getpid(), arguments: [],
        requirements: TaskRequirements(mode: .batch))
    state.tasks = [unguardedQueued]
    let queuedPlan = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(queuedPlan.reuseBaseline == true)
    #expect(queuedPlan.fullTemperatureSweep == false)

    state.tasks[0].residentMemoryMiB = 512
    let parkedPlan = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(parkedPlan.reuseBaseline == true)
    #expect(parkedPlan.fullTemperatureSweep == false)

    state.tasks[0].state = .running
    let unguardedRunningPlan = SchedulerService.samplingOptions(
        for: state, sawActiveWork: true, previousCompletedAt: nil)
    #expect(unguardedRunningPlan.reuseBaseline == true)
    #expect(unguardedRunningPlan.fullTemperatureSweep == true)

    let guarded = ScheduledTask(
        id: UUID().uuidString, name: "bench", pid: getpid(), arguments: [],
        requirements: TaskRequirements(measurement: true, temperatureGuard: TemperatureGuard()))
    state.tasks = [guarded]
    let guardedPlan = SchedulerService.samplingOptions(for: state, sawActiveWork: false, previousCompletedAt: nil)
    #expect(guardedPlan.reuseBaseline == true)
    #expect(guardedPlan.fullTemperatureSweep == true)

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
    let options = NativeSensors.SamplingOptions(reuseBaseline: true, fullTemperatureSweep: false)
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

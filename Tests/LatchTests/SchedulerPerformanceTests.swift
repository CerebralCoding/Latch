import Foundation
import Testing

@testable import Latch

@Suite(.serialized)
struct SchedulerPerformanceTests {
    private static func makeLargeState(
        completedCount: Int, liveTaskCount: Int = 0
    ) -> (SchedulerState, [String]) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let totalJobs = completedCount + liveTaskCount
        var jobs: [DurableJobRecord] = []
        jobs.reserveCapacity(totalJobs)
        var ids: [String] = []
        ids.reserveCapacity(totalJobs)
        var tasks: [ScheduledTask] = []
        tasks.reserveCapacity(liveTaskCount)
        for index in 0..<totalJobs {
            let id = UUID().uuidString
            ids.append(id)
            let isLive = index < liveTaskCount
            let submission = try! MCPSubmission([
                "requestKey": .string("bench-\(index)"),
                "name": .string("job-\(index)"),
                "executable": "/usr/bin/true",
                "arguments": ["--flag", .string("value-\(index)")],
                "workingDirectory": "/tmp",
                "classification": .string(index % 5 == 0 ? "benchmark" : (index % 3 == 0 ? "exclusive" : "ordinary")),
                "owner": "agent-bench",
                "sessionID": "session-1",
            ])
            jobs.append(
                DurableJobRecord(
                    id: id,
                    submission: submission,
                    updatedAt: now.addingTimeInterval(Double(-index)),
                    state: isLive ? "running" : "completed",
                    complete: !isLive))
            if isLive {
                tasks.append(
                    ScheduledTask(
                        id: id,
                        name: "task-\(index)",
                        pid: getpid(),
                        arguments: ["true"],
                        requirements: TaskRequirements(mode: .batch, cpuCores: 1, memoryMiB: 512)))
            }
        }
        let sample = SensorSnapshot(
            sampledAt: now, uptime: uptime, cpuCores: 18, cpuActive: 0.1, busiestCore: 0.2,
            gpuActive: 0, aneWatts: 0, memoryAvailableMiB: 65536, memoryTotalMiB: 131072,
            memoryPressure: "normal", thermalState: "nominal", diskBytesPerSecond: 0,
            unavailable: [], cpuTemperature: 40, gpuTemperature: 38)
        let state = SchedulerState(jobs: jobs, tasks: tasks, sensors: sample, lastSensorAttempt: uptime)
        return (state, ids)
    }

    @Test func `spliceJobsJSON is byte-identical to full sorted encoding including decoy strings`() throws {
        var (state, _) = Self.makeLargeState(completedCount: 5, liveTaskCount: 1)
        state.sensorError = #"decoy {"jobs":[]} \"jobs\":[] end"#
        let encoder = JSONStore.sortedEncoder()
        let full = try encoder.encode(state)
        let jobsJSON = try encoder.encode(state.jobs)
        var hot = state
        hot.jobs = []
        let template = try encoder.encode(hot)
        let spliced = try #require(Scheduler.spliceJobsJSON(templateWithoutJobs: template, jobsJSON: jobsJSON))
        #expect(spliced == full)
    }

    @Test func `claimControls and acknowledge bypass state lock and serialize per job`() throws {
        let fixture = try Fixture()
        let scheduler = try Scheduler(path: fixture.lockPath)
        let store = try DurableJobs(scheduler: scheduler)
        let jobA = UUID().uuidString
        let jobB = UUID().uuidString
        let controlA = try MCPControl(
            operation: "latch_input",
            arguments: MCPArguments(["requestKey": "a1", "text": "x"], allowed: ["requestKey", "text"]))
        let controlB = try MCPControl(
            operation: "latch_input",
            arguments: MCPArguments(["requestKey": "b1", "text": "y"], allowed: ["requestKey", "text"]))
        try store.writeControls(jobA, [controlA])
        try store.writeControls(jobB, [controlB])

        // Holding global state.lock must not block claimControls or acknowledge.
        let stateLock = try FileLatch(path: scheduler.directory.appendingPathComponent("state.lock").path)
        try stateLock.acquire(shared: false, timeout: 0)
        let claimedA = try store.claimControls(jobA)
        #expect(claimedA.count == 1)
        var doneA = claimedA[0]
        doneA.state = "delivered"
        try store.acknowledge(doneA, id: jobA)
        #expect(try store.controls(jobA).first?.state == "delivered")
        stateLock.release()

        // Holding job A's controls.lock must block claimControls(A) while claimControls(B) proceeds immediately.
        let lockA = try FileLatch(path: store.file(jobA, "controls.lock").path)
        try lockA.acquire(shared: false, timeout: 0)
        let claimedB = try store.claimControls(jobB)
        #expect(claimedB.count == 1)
        let finishedA = DispatchSemaphore(value: 0)
        let storeCopy = store
        DispatchQueue.global().async {
            _ = try? storeCopy.claimControls(jobA)
            finishedA.signal()
        }
        #expect(finishedA.wait(timeout: .now() + .milliseconds(150)) == .timedOut)
        lockA.release()
        #expect(finishedA.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @Test func `forgetControl rejects after job forget and leaves no orphaned receipts`() throws {
        let fixture = try Fixture()
        let scheduler = try Scheduler(path: fixture.lockPath)
        let store = try DurableJobs(scheduler: scheduler)
        let sub = try MCPSubmission([
            "requestKey": "forget-race", "name": "forget-race", "executable": "/usr/bin/true",
            "workingDirectory": .string(fixture.directory.path), "classification": "ordinary",
        ])
        let record = try store.submit(sub)
        try store.publish(record.id, result: ["jobID": .string(record.id), "state": "completed", "complete": true])
        var control = try MCPControl(
            operation: "latch_input",
            arguments: MCPArguments(["requestKey": "c1", "text": "x"], allowed: ["requestKey", "text"]))
        control.state = "delivered"
        try store.writeControls(record.id, [control])
        try store.forget(record.id)
        #expect(throws: MCPFailure.self) { try store.forgetControl(control.id, id: record.id) }
        #expect(!FileManager.default.fileExists(atPath: store.file(record.id, "controls.json").path))
    }

    @Test func `cold history resets when another scheduler completes a job during sensor collection`() throws {
        let fixture = try Fixture()
        let now = Date()
        let sample: (Double) -> SensorSnapshot = { uptime in
            SensorSnapshot(
                sampledAt: now.addingTimeInterval(uptime - 1000), uptime: uptime, cpuCores: 18,
                cpuActive: 0.01, busiestCore: 0.1, gpuActive: 0, aneWatts: 0,
                memoryAvailableMiB: 24000, memoryTotalMiB: 32000, memoryPressure: "normal",
                thermalState: "nominal", diskBytesPerSecond: 0, unavailable: [],
                cpuTemperature: 30, gpuTemperature: 30)
        }
        let writer = try Scheduler(path: fixture.lockPath, collect: { sample(1000) })
        let sub = try MCPSubmission([
            "requestKey": "prior", "name": "prior", "executable": "/usr/bin/true",
            "workingDirectory": .string(fixture.directory.path), "classification": "ordinary",
        ])
        let prior = DurableJobRecord(
            id: UUID().uuidString, submission: sub, updatedAt: now, state: "completed", complete: true)
        try writer.transaction { $0.jobs = [prior] }

        var tick = 1000.0
        var injectCompletion = false
        let collector = try Scheduler(
            path: fixture.lockPath,
            collect: {
                let s = sample(tick)
                if injectCompletion {
                    let otherSub = try MCPSubmission([
                        "requestKey": "mid", "name": "mid", "executable": "/usr/bin/true",
                        "workingDirectory": .string(fixture.directory.path), "classification": "ordinary",
                    ])
                    let benchID = UUID().uuidString
                    try writer.transaction { state in
                        state.jobs.append(
                            DurableJobRecord(
                                id: UUID().uuidString, submission: otherSub,
                                updatedAt: now.addingTimeInterval(15), state: "completed", complete: true))
                        state.jobs.append(
                            DurableJobRecord(
                                id: benchID, submission: otherSub,
                                updatedAt: now.addingTimeInterval(15), state: "queued", complete: false))
                        state.tasks.append(
                            ScheduledTask(
                                id: benchID, name: "bench", pid: 0, arguments: ["bench"],
                                requirements: TaskRequirements(
                                    measurement: true,
                                    temperatureGuard: TemperatureGuard(maxCPU: 50, maxGPU: 50, cooldown: 10)),
                                queuedUptime: 1011))
                    }
                    injectCompletion = false
                }
                return s
            })
        for t in 1000...1010 {
            tick = Double(t)
            try collector.refreshSensors(minimumInterval: 0)
        }
        tick = 1011
        injectCompletion = true
        try collector.refreshSensors(minimumInterval: 0)
        let after = try collector.snapshot()
        let bench = try #require(after.tasks.first)
        #expect(bench.coolSince == 1011)
    }

    @Test func `sensor ticks stay fast with 1000 retained jobs and history cursor covers all unique IDs`() throws {
        let fixture = try Fixture()
        let scheduler = try Scheduler(path: fixture.lockPath)
        let (large, _) = Self.makeLargeState(completedCount: 1000, liveTaskCount: 16)
        try scheduler.transaction { $0 = large }

        let tickStart = ContinuousClock.now
        for i in 0..<100 {
            try scheduler.transaction { state in
                state.lastSensorAttempt = ProcessInfo.processInfo.systemUptime + Double(i) * 0.001
                state.sensors?.cpuActive = Double(i % 10) * 0.01
            }
        }
        let tickElapsed = tickStart.duration(to: .now)
        #expect(tickElapsed < .seconds(2))
        #expect(try scheduler.snapshot().tasks.count == 16)

        let view = SchedulerView(
            state: large, service: SchedulerService.Status(running: true, path: fixture.lockPath),
            processLatch: "free", now: ProcessInfo.processInfo.systemUptime)
        var seen: Set<String> = []
        var cursor: String?
        while true {
            var dict: [String: MCPValue] = ["scope": "history", "limit": 50]
            if let cursor { dict["cursor"] = .string(cursor) }
            let page = try MCPDiagnostics.page(
                state: large, view: view,
                arguments: MCPArguments(.object(dict), allowed: ["scope", "limit", "cursor"]))
            guard case .array(let items)? = page["jobs"] else {
                Issue.record("missing jobs page")
                return
            }
            for item in items {
                if let id = item["jobID"]?.string { seen.insert(id) }
            }
            if page["hasMore"] == false { break }
            cursor = try #require(page["nextCursor"]?.string)
        }
        #expect(seen.count == 1000)
    }
}

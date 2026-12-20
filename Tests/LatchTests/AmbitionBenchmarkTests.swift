import Foundation
import Testing

@testable import Latch

@Suite(.serialized)
struct AmbitionBenchmarkTests {
    private static func makeLargeState(jobCount: Int, taskCount: Int = 0) -> (SchedulerState, [String]) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        var jobs: [DurableJobRecord] = []
        jobs.reserveCapacity(jobCount)
        var ids: [String] = []
        ids.reserveCapacity(jobCount)
        for index in 0..<jobCount {
            let id = UUID().uuidString
            ids.append(id)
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
                    state: "completed",
                    complete: true))
        }
        var tasks: [ScheduledTask] = []
        for index in 0..<taskCount {
            tasks.append(
                ScheduledTask(
                    id: jobs[index].id,
                    name: "task-\(index)",
                    pid: getpid(),
                    arguments: ["true"],
                    requirements: TaskRequirements(mode: .batch, cpuCores: 1, memoryMiB: 512)))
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
        var (state, _) = Self.makeLargeState(jobCount: 5, taskCount: 1)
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

    @Test func `claimControls and acknowledge do not block on global state lock`() throws {
        let fixture = try Fixture()
        let scheduler = try Scheduler(path: fixture.lockPath)
        let store = try DurableJobs(scheduler: scheduler)
        let jobID = UUID().uuidString
        let control = try MCPControl(
            operation: "latch_input",
            arguments: MCPArguments(["requestKey": "k1", "text": "x"], allowed: ["requestKey", "text"]))
        try store.writeControls(jobID, [control])
        let stateLock = try FileLatch(path: scheduler.directory.appendingPathComponent("state.lock").path)
        try stateLock.acquire(shared: false, timeout: 0)
        defer { stateLock.release() }
        let claimed = try store.claimControls(jobID)
        #expect(claimed.count == 1)
        var done = claimed[0]
        done.state = "delivered"
        try store.acknowledge(done, id: jobID)
        #expect(try store.controls(jobID).first?.state == "delivered")
    }

    @Test func `sensor ticks stay fast with 1000 retained jobs`() throws {
        let fixture = try Fixture()
        let scheduler = try Scheduler(path: fixture.lockPath)
        let store = try DurableJobs(scheduler: scheduler)
        let (large, ids) = Self.makeLargeState(jobCount: 1000, taskCount: 16)
        try scheduler.transaction { $0 = large }

        let tickStart = ContinuousClock.now
        for i in 0..<100 {
            try scheduler.transaction { state in
                state.lastSensorAttempt = ProcessInfo.processInfo.systemUptime + Double(i) * 0.001
                state.sensors?.cpuActive = Double(i % 10) * 0.01
            }
        }
        let tickElapsed = tickStart.duration(to: .now)
        // Baseline before caching jobsJSON was ~8.28s in debug; keep generous headroom for busy CI runners.
        #expect(tickElapsed < .seconds(2))

        let controlJobID = ids[0]
        try scheduler.transaction { state in
            state.jobs[0].complete = false
            state.jobs[0].state = "running"
        }
        let controlStart = ContinuousClock.now
        for i in 0..<200 {
            let control = try MCPControl(
                operation: "latch_input",
                arguments: MCPArguments(
                    ["requestKey": .string("ctrl-\(i)"), "text": "x"], allowed: ["requestKey", "text"]))
            try store.writeControls(controlJobID, [control])
            let claimed = try store.claimControls(controlJobID)
            if var first = claimed.first {
                first.state = "delivered"
                try store.acknowledge(first, id: controlJobID)
            }
        }
        let controlElapsed = controlStart.duration(to: .now)

        let view = SchedulerView(
            state: large, service: SchedulerService.Status(running: true, path: fixture.lockPath),
            processLatch: "free", now: ProcessInfo.processInfo.systemUptime)
        let pageStart = ContinuousClock.now
        var cursor: String?
        for i in 0..<50 {
            var dict: [String: MCPValue] = ["scope": "history", "limit": 20]
            if i > 0, let cursor { dict["cursor"] = .string(cursor) }
            let page = try MCPDiagnostics.page(
                state: large, view: view,
                arguments: MCPArguments(.object(dict), allowed: ["scope", "limit", "cursor"]))
            if i == 0 {
                cursor = page["nextCursor"]?.string
            }
        }
        let pageElapsed = pageStart.duration(to: .now)

        var live = MCPLiveOutput()
        let chunk = Data(repeating: 65, count: 8192)
        let liveStart = ContinuousClock.now
        for _ in 0..<128 {
            live.append(chunk, output: true)
        }
        let liveElapsed = liveStart.duration(to: .now)

        let sub = try MCPSubmission([
            "requestKey": "status-bench", "name": "status-bench", "executable": "/bin/sleep",
            "arguments": ["5"], "workingDirectory": .string(fixture.directory.path),
            "classification": "benchmark",
        ])
        let exec = try MCPExecution(
            id: UUID().uuidString, submission: sub, directory: store.directory,
            path: fixture.lockPath, executable: fixture.executable,
            updateDescriptor: dup(STDERR_FILENO))
        let status = MCPWorkerStatus(
            admitted: true, taskID: exec.id, error: nil, code: nil, reason: nil,
            plan: TaskPlanner.plan(arguments: ["5"], classification: .benchmark),
            admittedAt: ProcessInfo.processInfo.systemUptime,
            admissionSensors: large.sensors,
            admission: AdmissionSnapshot(state: large, measurement: true),
            waitingSeconds: 0.5)
        try JSONEncoder().encode(status).write(to: exec.statusURL, options: .atomic)
        let resultStart = ContinuousClock.now
        for _ in 0..<200 {
            _ = try exec.result(includeOutput: false)
        }
        let resultElapsed = resultStart.duration(to: .now)
        exec.cancel(now: ProcessInfo.processInfo.systemUptime)
        exec.update(now: ProcessInfo.processInfo.systemUptime + 3)

        print(
            """
            === AMBITION BENCHMARK (N=1000 jobs, T=16 tasks) ===
            1. sensor_tx_100:     \(tickElapsed)
            2. control_ops_200:   \(controlElapsed)
            3. history_page_50:   \(pageElapsed)
            4. live_append_1MiB:  \(liveElapsed)
            5. exec_result_200:   \(resultElapsed)
            ====================================================
            """)
    }
}

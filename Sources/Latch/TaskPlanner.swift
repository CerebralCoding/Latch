import Foundation

struct TaskPlan: Codable, Equatable {
    var arguments: [String]
    var requirements: TaskRequirements
    var admissionTimeout: Double? = nil
    var reason: String
}

enum TaskPlanner {
    static func plan(
        arguments: [String], classification: MCPSubmission.Classification = .exclusive,
        cpuCount: Int = MachineCapacity.machine.cpuCores,
        memoryMiB: Int = MachineCapacity.machine.memoryMiB
    ) -> TaskPlan {
        let benchmark = classification == .benchmark
        let ordinary = classification == .ordinary
        let guardrail: TemperatureGuard? = benchmark ? TemperatureGuard() : nil
        return TaskPlan(
            arguments: arguments,
            requirements: TaskRequirements(
                mode: ordinary ? .batch : .isolated,
                cpuCores: max(1, ordinary ? min(2, cpuCount) : cpuCount),
                memoryMiB: max(1, ordinary ? min(1024, memoryMiB / 10) : memoryMiB / 4),
                measurement: benchmark, temperatureGuard: guardrail),
            reason: benchmark
                ? "performance benchmark" : ordinary ? "agent-declared ordinary work" : "exclusive non-benchmark work")
    }
}

import Darwin
import Foundation

enum PosixSpawn {
    static var currentExecutable: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }

    static func check(_ code: Int32, _ context: String) throws {
        guard code == 0 else {
            throw LatchError("\(context): \(String(cString: strerror(code)))", exitCode: 74)
        }
    }

    static func withCStringArrays<T>(
        arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment,
        _ body: (inout [UnsafeMutablePointer<CChar>?], inout [UnsafeMutablePointer<CChar>?]) throws -> T
    ) throws -> T {
        let argv = arguments.map { strdup($0) }
        let env = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { for pointer in argv + env { free(pointer) } }
        guard (argv + env).allSatisfy({ $0 != nil }) else {
            throw LatchError("out of memory", exitCode: 71)
        }
        var argvPointers = argv + [nil]
        var envPointers = env + [nil]
        return try body(&argvPointers, &envPointers)
    }

    static func addNullStdio(to actions: inout posix_spawn_file_actions_t?, context: String) throws {
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            try check(
                posix_spawn_file_actions_addopen(
                    &actions, fd, "/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0),
                context)
        }
    }

    static func spawnDaemon(
        executable: String, arguments: [String], inherit descriptors: [Int32],
        environment: [String: String] = ProcessInfo.processInfo.environment, context: String
    ) throws -> Int32 {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions), context)
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes), context)
        defer { posix_spawnattr_destroy(&attributes) }
        try addNullStdio(to: &actions, context: context)
        for fd in descriptors { try check(posix_spawn_file_actions_addinherit_np(&actions, fd), context) }
        try check(posix_spawnattr_setpgroup(&attributes, 0), context)
        var mask = sigset_t(0)
        try check(posix_spawnattr_setsigmask(&attributes, &mask), context)
        try check(
            posix_spawnattr_setflags(
                &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)),
            context)
        return try withCStringArrays(arguments: arguments, environment: environment) { argv, env in
            var pid: Int32 = 0
            try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &env), context)
            return pid
        }
    }
}

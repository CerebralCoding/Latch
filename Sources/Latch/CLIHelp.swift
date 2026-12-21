import Foundation

enum CLIHelp {
    static let overview = """
        Latch — FIFO workload scheduler for agents and humans sharing an Apple Silicon Mac.

        Workload classes (all keep FIFO order, resource checks, memory pressure, and OS nominal thermal state)
          ordinary   latch run [OPTS] -- CMD                 Concurrent within capacity; no temperature guard
          exclusive  latch run --exclusive [OPTS] -- CMD     Exclusive access; no temperature guard
          benchmark  latch benchmark [OPTS] -- CMD           Exclusive + CPU/GPU <=50°C for 10s + quiet window

        Quick examples
          latch run --name build --cpu 8 --memory-mib 16384 -- cargo build --release
          latch run --gpu --memory-mib 8192 -- swift test
          latch run --exclusive --name fixed-port -- ./integration-test
          latch benchmark --cpu 8 --memory-mib 8192 -- ./bench
          latch list --json

        Inspect
          view                 Service health, running work, queue, and admission blockers
          list                 Outstanding jobs with copyable IDs (completed history omitted)
          tui                  Live operator dashboard, charts, and queue controls
          sensors              Actively sample sensors (use view for cached readings)
          status               Process latch: free (0) or held (75)

        Operate
          prioritize JOB_ID    Move a queued job to the front; never preempts running work
          clear                Cancel never-started jobs; preserve started work
          stop                 Cancel all outstanding jobs, including running work
          service ACTION       install, start, stop, status, uninstall, run
          update | rollback    Drain work and replace the installed binary
          wait | mcp           Wait without holding subsequent work | MCP stdio transport

        Rules
          - Finite foreground commands only (never dev servers, watchers, or daemons).
          - Correctness tests, accuracy evaluations, and model-quality checks use 'latch run', not 'latch benchmark'.
          - Latch options precede --; everything after -- is passed unchanged to COMMAND.
          - Reserve only memory the job adds (not an already-resident server).
          - Use 'latch COMMAND --help' for flags, defaults, and examples.

        Diagnostics: short text by default; --verbose expands it, --json emits structured data.
        Exit codes: 64 usage/capacity, 69 service unavailable, 71 allocation,
                    73 unsatisfiable (memory held outside Latch past --stall-timeout),
                    74 I/O, 75 busy/timeout, 126 cannot execute, 127 not found;
                    run/benchmark otherwise return COMMAND's exit status.
        Other: latch --version | latch --about
        """

    static func text(for command: Options.Command?, service: Options.ServiceAction? = nil) -> String {
        guard let command else { return overview }
        let file = "File: --file PATH, then LATCH_FILE, then ~/.local/state/latch/default.lock."
        let output = "Short text by default. --verbose expands diagnostics; --json emits the full snapshot. Choose one."
        switch command {
        case .tui:
            return """
                Usage: latch tui [--file PATH] [--interval SECONDS]
                Open the native terminal dashboard. Requires an interactive Unicode terminal.
                Jobs are on the overview. Arrows or j/k: select. Enter/Tab: details. Tab/Esc: close details.
                /: filter jobs. s: sort. h: retained history. Space: freeze display. +/-: refresh interval.
                P: prioritize selected job. x: cancel selected job. C: clear never-started work. S: stop all.
                Queue changes require confirmation and a matching running service; guards still apply.
                i: sensors modal. ?: help modal. Same key or Esc closes. q or Ctrl-C: quit.
                Refresh restores your last setting, initially 1 second (range 0.5–60).
                --interval overrides the saved value. Both --interval and +/- save your selection.
                Settings: $XDG_CONFIG_HOME/latch/tui.json, default ~/.config/latch/tui.json.
                Uses cached scheduler sensors; never actively samples. Charts cover this session.
                NO_COLOR disables color. Narrow terminals use a compact layout.
                \(file)
                """
        case .view, .list:
            let purpose =
                command == .view
                ? "Show service health, outstanding jobs, and why the next job is waiting."
                : "List outstanding jobs with full, copyable IDs; completed history is omitted."
            return """
                Usage: latch \(command.rawValue) [--file PATH] [--verbose | --json]
                \(purpose)
                \(output)
                Uses cached readings; never samples or reserves resources.
                Shared samples arrive every second, whether idle or running jobs.
                No start-time estimate is made.
                \(file)
                """
        case .sensors:
            return """
                Usage: latch sensors [--verbose | --json]
                Collect CPU/GPU/ANE, memory, thermal, disk, and temperature readings.
                \(output)
                Active sampling can affect measurements; use view for cached diagnostics.
                """
        case .prioritize:
            return """
                Usage: latch prioritize JOB_ID [--file PATH]
                Move a queued job to the front for its next admission. Copy its full ID from latch list.
                Thermal guards and isolation still apply. Never preempts or starts new work.
                Requires the matching running service. Human operator override only.
                \(file)
                """
        case .clear:
            return """
                Usage: latch clear [--file PATH]
                Request cancellation of jobs that have never started.
                Running jobs and started checkpoints, including parked iterations, are preserved.
                Cancellation is asynchronous; results and retry keys remain available.
                Requires the matching running service. Human operator override only.
                \(file)
                """
        case .stop:
            return """
                Usage: latch stop [--file PATH]
                Request cancellation of all outstanding jobs in the selected queue, across all scopes.
                Includes running jobs and parked checkpoints. Completed results and retry keys remain.
                Active workloads receive TERM, then KILL after two seconds if necessary.
                Cancellation is asynchronous; use latch list or latch view to check outstanding work.
                The scheduler stays running and accepts subsequent submissions. Unmanaged processes are unaffected.
                Requires the matching running service. Human operator override only.
                \(file)
                """
        case .service:
            if let service {
                let selectsFile = [.run, .install, .status].contains(service)
                let description: String
                switch service {
                case .install:
                    description =
                        "Copy to ~/.local/bin/latch and start the per-user login service.\nInitial install refuses an existing installation; use update to replace it."
                case .start:
                    description = "Load the installed scheduler service. Accepted jobs are retained."
                case .stop:
                    description =
                        "Unload the scheduler service. Accepted jobs are retained.\nUse latch stop to cancel workloads while leaving the scheduler running."
                case .status:
                    description = "Report service state; exit 69 when stopped.\n\(output)"
                case .uninstall:
                    description = "Remove the installation; retain queue data and logs."
                case .run:
                    description = "Serve in the foreground. This is a persistent service, not a queued workload."
                }
                return """
                    Usage: latch service \(service.rawValue)\(selectsFile ? " [--file PATH]" : "")\(service == .status ? " [--verbose | --json]" : "")
                    \(description)
                    Label: \(ServiceInstallation.label)
                    \(selectsFile ? file : "Uses the installed service configuration.")
                    """
            }
            return """
                Usage: latch service ACTION [OPTIONS]
                install    Copy to ~/.local/bin/latch and start the per-user login service.
                start/stop Load or unload the installed service; accepted jobs are retained.
                status     Report service state; exit 69 when stopped. \(output)
                uninstall  Remove the installation; retain queue data and logs.
                run        Serve in the foreground (not a queued workload).
                Label: \(ServiceInstallation.label)
                Initial install refuses an existing installation. Use update to replace it.
                --file applies to install, run, and status. --verbose and --json apply only to status.
                \(file)
                """
        case .update, .rollback:
            return """
                Usage: latch \(command.rawValue) [--timeout SECONDS] [--restart-service]
                Drain accepted work before atomically replacing the installed binary.
                Run update from the newly built binary. The prior binary is retained for rollback.
                Replacing a binary restarts a loaded service. --restart-service forces a restart.
                A stopped service stays stopped. Drain timeout defaults to 600 seconds.
                Reconnect MCP hosts after replacement; retained results remain available by job ID.
                Never submit installation or update commands through Latch itself.
                """
        case .run:
            return """
                Usage: latch run [--name NAME] [--exclusive]
                       [--cpu CORES] [--memory-mib MIB] [--gpu] [--io] [--bandwidth]
                       [--owner NAME] [--session ID] [--timeout SECONDS | --no-wait]
                       [--stall-timeout SECONDS] [--standalone] [--file PATH] -- COMMAND [ARG...]

                Queue and protect a finite foreground command with FIFO admission.
                Default class is ordinary (concurrent within capacity, no temperature guard or quiet window).
                Add --exclusive when overlap would corrupt results (shared fixtures, fixed ports, etc.).
                OS thermalState == nominal and normal memory pressure still apply.
                Use 'latch benchmark' for latency, throughput, or profiling runs that need cooling and a quiet window.
                Correctness tests, accuracy evaluations, and model-quality checks use 'latch run', not 'latch benchmark'.

                Defaults: ordinary (concurrent), 1 CPU core, 512 MiB, no temperature guard, stall timeout 300s.

                Options
                  --name NAME               Job label shown in list/view/tui (1–128 chars; default: COMMAND)
                  --exclusive               Wait for all other Latch jobs to drain before starting
                  --cpu CORES               Peak CPU cores to reserve (advisory; match command worker flags)
                  --memory-mib MIB          Additional MiB the job allocates (do not count resident servers)
                  --gpu | --io | --bandwidth
                                            Reserve shared GPU, disk I/O, or memory bandwidth on concurrent runs
                  --owner NAME              Caller label (1–128 bytes; fallback: LATCH_OWNER)
                  --session ID              Session label (1–128 bytes; fallback: LATCH_SESSION_ID)
                  --timeout SECONDS         Max admission wait (never limits runtime); --no-wait fails immediately
                  --stall-timeout SECONDS   Exit 73 when unmanaged memory stays short (default 300; 0 waits forever)
                  --standalone              Skip the running scheduler service
                  --file PATH               Lock file override

                Examples
                  latch run --name build --cpu 8 --memory-mib 16384 -- swift build
                  latch run --gpu --memory-mib 8192 -- ./correctness-test
                  latch run --exclusive --name port-8080 -- ./integration-test

                Notes for agents
                  - Finite commands only; never submit dev servers, watchers, or daemons.
                  - Everything after -- goes verbatim to COMMAND (including its flags).
                  - Do not nest Latch calls inside a running Latch job (it can deadlock behind itself).
                  - Check progress with 'latch list --json' or 'latch view --json' (cached; never actively samples).
                  - Exit 64: bad usage or request exceeds machine capacity (cores or memory minus 10% reserve).
                  - Exit 73: unsatisfiable memory shortfall held outside Latch; do not resubmit unchanged.
                  - Moving from 0.23? Use 'run --exclusive' for the old 'run' and 'run' for 'run --shared' or 'schedule --mode batch'.
                \(file)
                """
        case .benchmark:
            return """
                Usage: latch benchmark [--name NAME]
                       [--cpu CORES] [--memory-mib MIB] [--gpu] [--io] [--bandwidth]
                       [--max-cpu-temp C] [--max-gpu-temp C] [--cooldown SECONDS]
                       [--owner NAME] [--session ID] [--timeout SECONDS | --no-wait]
                       [--stall-timeout SECONDS] [--standalone] [--file PATH] -- COMMAND [ARG...]

                Queue a finite performance measurement with exclusive admission, temperature guards, and a quiet window.
                Use ONLY when concurrent work or die temperature would invalidate latency, throughput, or profile numbers.
                For builds, correctness tests, accuracy evaluations, or model-quality checks, use 'latch run' instead.

                Defaults: exclusive, 1 CPU core, 512 MiB, CPU/GPU <=50°C for 10s, adaptive quiet window, stall timeout 300s.

                Options
                  --name NAME               Job label shown in list/view/tui (1–128 chars; default: COMMAND)
                  --cpu CORES               Peak CPU cores to reserve (advisory)
                  --memory-mib MIB          Additional MiB the job allocates (do not count resident servers)
                  --gpu | --io | --bandwidth
                                            Declare GPU, disk I/O, or memory bandwidth usage
                  --max-cpu-temp C          CPU temperature ceiling (1–125°C; default 50)
                  --max-gpu-temp C          GPU temperature ceiling (1–125°C; default 50)
                  --cooldown SECONDS        Continuous seconds below ceilings before start (0–3600; default 10)
                  --owner NAME              Caller label (1–128 bytes; fallback: LATCH_OWNER)
                  --session ID              Session label (1–128 bytes; fallback: LATCH_SESSION_ID)
                  --timeout SECONDS         Max admission wait (never limits runtime); --no-wait fails immediately
                  --stall-timeout SECONDS   Exit 73 when unmanaged memory stays short (default 300; 0 waits forever)
                  --standalone              Skip the running scheduler service
                  --file PATH               Lock file override

                Examples
                  latch benchmark --name tok-s --cpu 8 --memory-mib 8192 -- ./bench
                  latch benchmark --max-cpu-temp 55 --max-gpu-temp 55 --cooldown 5 -- ./profile

                Notes for agents
                  - Finite commands only; thermal and quiet-window waits never trigger --stall-timeout (exit 73).
                  - Missing or stale temperature sensors block admission.
                  - Everything after -- goes verbatim to COMMAND.
                  - Do not nest Latch calls inside a running Latch job.
                  - Use 'benchmark' for measurements previously run with 'schedule --mode isolated'.
                \(file)
                """
        case .wait:
            return """
                Usage: latch wait [--file PATH] [--timeout SECONDS | --no-wait]
                Wait for exclusive holders to leave; shared holders do not block this check.
                Returns immediately when free. Protects no subsequent work; use run or benchmark for that.
                \(file)
                """
        case .status:
            return """
                Usage: latch status [--file PATH]
                Print free (exit 0) or held (exit 75), including shared holders.
                This is process-latch state, not admission eligibility; use view for scheduler status.
                \(file)
                """
        case .mcp:
            return """
                Usage: latch mcp [--file PATH]
                Serve agent tools over newline-delimited JSON-RPC on stdin/stdout.
                Uses the matching installed scheduler; never installs, replaces, or restarts it.
                Agents declare classification (ordinary | exclusive | benchmark); Latch owns resources and FIFO.
                Submit finite foreground work only. Never submit services, watch modes, or REPLs.
                \(file)
                """
        case .version: return "Usage: latch --version\nPrint the binary version without contacting the service."
        case .about:
            return
                "Usage: latch --about\nPrint author, license, contact, and sponsorship information without contacting the service."
        case .help: return overview
        }
    }
}

# Latch

Latch is a local workload scheduler for autonomous agents sharing an Apple Silicon Mac.

It exists to solve a problem that becomes surprisingly obvious once several agents are allowed to work independently on the same machine: they have no shared understanding of when they should compete for resources and when they absolutely should not.

A build starting halfway through a benchmark can invalidate the measurement. Two agents launching expensive inference or compilation jobs at once can turn both into worse measurements of the machine rather than useful work. A benchmark started immediately after sustained load may produce different results simply because the CPU or GPU is still hot. And asking individual agents to reason about CPU usage, memory pressure, thermal state, cooldown periods, or what every other agent might currently be doing quickly becomes unreliable.

Latch gives them one place to coordinate.

Agents submit finite work to a shared scheduler instead of launching it directly. Latch decides when that work may start based on queue order, workload classification, available capacity, memory pressure, thermal conditions, and machine activity. Ordinary jobs may overlap when doing so is safe, while exclusive work and benchmarks receive exclusive admission and benchmarks additionally wait for the machine to return to a suitable idle and thermal state.

Latch is deliberately not an agent framework, sandbox, process manager, or distributed scheduler. It is a small coordination primitive for one Mac.

## Requirements

**Apple Silicon and macOS 26+ only.** Install the precompiled, signed and notarized release binary; no Swift toolchain, Xcode, or administrator access is required to run Latch. Agents communicate through MCP. The CLI is primarily for human inspection, intervention, and service management.

## Why Latch exists

Latch started from a fairly mundane problem: I increasingly had multiple autonomous coding agents working on the same Mac.

Most of the time, concurrent work is desirable. If one agent is reading files while another compiles something, there is little reason to serialize them. But some tasks depend heavily on the state of the machine itself.

Benchmarks, profiling runs, inference measurements, compiler comparisons, and other performance-sensitive work are only useful when the conditions surrounding them are reasonably controlled. An unrelated agent deciding to start a build, run tests, invoke a model, or saturate memory bandwidth at the wrong moment can quietly invalidate the result.

The obvious solution is to tell agents to wait.

That works until there are several of them.

Each agent can observe only part of the system, coordination through prompts is fragile, polling wastes resources, process ownership becomes ambiguous after reconnects, and manually chosen sleeps are a poor substitute for knowing whether the machine has actually cooled down or become quiet. The more autonomous the agents become, the less reasonable it is to expect each of them to independently implement the same scheduling logic correctly.

Latch moves that responsibility out of the agents.

The agent only needs to describe what kind of work it wants to perform. Latch owns the shared queue, admission decisions, thermal guards, resource reservations, process supervision, recovery state, and benchmark isolation.

The resulting model is intentionally simple:

- normal work can run concurrently when the machine has capacity;
- exclusive work waits for exclusive access;
- benchmarks additionally wait for controlled thermal and idle conditions;
- finite jobs remain recoverable even if an agent disconnects;
- agents coordinate through one scheduler instead of trying to coordinate with each other.

The goal is not maximum utilization at all costs. It is to let autonomous agents share a powerful workstation without making performance-sensitive work nondeterministic or forcing every agent to become a miniature operating-system scheduler.

## Install

### Agent installation

Give your agent this prompt:

> Install and configure Latch by following https://raw.githubusercontent.com/CerebralCoding/Latch/main/INSTALL.md

### Manual installation

For manual installation, use the installer attached to an official [release](https://github.com/CerebralCoding/Latch/releases). Replace `X.Y.Z` below with that release's version:

```sh
curl --fail --location --proto '=https' --proto-redir '=https' https://github.com/CerebralCoding/Latch/releases/download/vX.Y.Z/install.sh --output latch-install.sh
/bin/sh latch-install.sh
```

Run as your normal macOS login user. The installer downloads the pinned release, verifies its SHA-256 checksum, Developer ID signature and version, and installs:

| Location | Purpose |
| --- | --- |
| `~/.local/bin/latch` | Executable |
| `~/Library/LaunchAgents/com.cerebralcoding.latch.scheduler.plist` | Per-user login service |
| `~/.local/state/latch/` | Queue state, retained results, logs and rollback data |
| `~/.cache/latch/` | Temporary installer downloads, removed afterward |

The service starts immediately and at login. macOS restarts it after an unexpected exit. With nobody logged in at the console (over ssh after a reboot), `install` and `start` load it into the per-user background domain (`user/<uid>`) instead of `gui/<uid>`; a later console login starts a second copy that waits for the first to stop. The installer refuses conflicting files, symlinks and incomplete installations rather than overwriting them.

Source builds without an embedded application identifier or certificate-backed signing identifier use `<account>.latch.scheduler` and the matching `.plist` filename. Explicit application identifiers have `.scheduler` appended. `latch service status --verbose` reports the resolved label. Updates and rollbacks must retain the installed binary's service identifier.

### Shell configuration and verification

Ensure `~/.local/bin` is on your shell's `PATH`. For zsh, add this to `~/.zshrc` if needed, then open a new terminal:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

Check the installation:

```sh
latch --version
latch service status
latch view
```

## Connect an agent

### MCP configuration

Configure your agent host with a local stdio MCP server. Use the installed executable's **absolute path**; replace `<username>` with your macOS account name rather than relying on shell expansion:

```json
{
  "command": "/Users/<username>/.local/bin/latch",
  "args": ["mcp"]
}
```

The MCP endpoint connects to the installed scheduler. It does not install, start, stop or replace the service. All connections share the same queue and can recover work by `jobID`, including after reconnecting.

### Connection failures and recovery

Connection failures include a readable message and structured `error.data` with `reason`, `action`, `reconnectRequired` and `retryable`. Draining rejects new submissions with `update_in_progress`; accepted work remains recoverable.

After an update, ask the host or user to reconnect Latch MCP before continuing. Pending requests receive recovery guidance; idle connections receive an MCP log notification, and diagnostics also go to stderr. Host presentation varies. A stopped scheduler still allows diagnostics and retained-result retrieval.

Never bypass Latch or automatically install, update or restart it. Recover jobs/controls by their original IDs; retry uncertain operations only with identical arguments and the full original retry key. `retryable` means after the stated recovery action, not immediate repeated calls.

### Submit and wait

Agents submit the actual foreground executable and literal arguments. **Latch owns resource planning, temperature thresholds and scheduling.** Agents declare sensitivity, not CPU/memory budgets or cooling delays. Inspecting the queue is optional, never a prerequisite for submission.

Example `latch_submit` arguments (replace the paths and retry-key placeholder):

```json
{
  "requestKey": "<Latch-issued-prefix>build-1",
  "name": "Release build",
  "executable": "/usr/bin/make",
  "arguments": ["release"],
  "workingDirectory": "/absolute/path/to/project",
  "classification": "ordinary"
}
```

Choose based on what the result depends on:

| Work | Submission | Admission |
| --- | --- | --- |
| Correctness tests, accuracy/loss scores, model-quality evaluations, builds with independent files and devices | `classification: "ordinary"` | May overlap; nominal OS thermal state, no temperature guard |
| Work requiring exclusive use of shared mutable resources | `classification: "exclusive"` | Exclusive; nominal OS thermal state, no temperature guard or quiet window |
| Machine-performance measurements: latency, throughput, resource consumption, or profiling | `classification: "benchmark"` | Exclusive; CPU/GPU <=50°C for 10s and adaptive quiet window |

Would concurrent unrelated work invalidate the result, or merely make it finish later? Choose `ordinary` when it would merely finish later. Independent builds, CPU/GPU correctness checks, numerical parity, and model-quality evaluations can overlap. Using Metal, running inference, long duration, and serializing tests inside one process do not require machine-wide exclusivity. Use `exclusive` for a concrete conflict requiring exclusive execution, such as shared mutable fixtures or a fixed port; serialize your own conflicting operations without reserving the whole Mac when possible. Use `benchmark` when overlap or temperature would invalidate a performance result. Names such as “benchmark” and incidental elapsed-time logging do not determine classification. `classification` is required on every submission. `checkpoints: true` requires `classification: "benchmark"` and rejects any other value.

- With a short host timeout, use `latch_submit`, then `latch_wait` on the returned `jobID`. Waits default to 25 seconds. When `complete` is false, wait on the same ID again; do not resubmit or poll diagnostics.
- Prefer `latch_execute` when the host supports long requests or MCP tasks. It accepts the same submission arguments and waits for completion.

#### Retry keys

New submissions and controls need a stable retry key. Latch supplies a unique prefix in initialization instructions, `_meta["com.cerebralcoding.latch/retryKeyPrefix"]`, and keyed tool descriptions. Append a distinct operation name or number for each new operation; no UUID-generation command is needed. Retry uncertain submissions with the **original key and identical arguments**, including after reconnecting. Intentional repeat runs need new keys. Waits, reads, diagnostics, cancellation and forgetting need no new key.

#### Results and cancellation

Results expose `complete`, `state`, `succeeded`, `exitCode`, `terminationReason` and `phase`. Check these together: a command failure differs from an admission or execution failure. `terminationReason: "unknown"` means execution is uncertain; never blindly replay it. `terminationReason: "unsatisfiable"` (phase `admission`, exit code 73, explanation in `error`) means the job never started because the memory it needs is held by something outside Latch and stayed unavailable for the stall timeout. Free that memory or ask the user to, then resubmit with a new retry key; waiting longer on the same job cannot help.

Disconnecting or cancelling a tool request stops only the wait. Use `latch_cancel`, then `latch_wait`, to stop work and retrieve its final status.

#### Bulk cancellation

For bulk cancellation, call `latch_create_scope`, retain its private `scopeToken`, and attach it to each submission and retry.

`latch_clear_own(scopeToken: ...)` cancels only never-started queued jobs; it preserves running jobs and started checkpoints, including parked iterations or iterations queued for their next permit. `latch_stop_own(scopeToken: ...)` cancels all outstanding jobs in the scope, including running and parked work. Both return IDs for `latch_wait`; final results and retry keys remain available.

Tokens survive reconnects and are omitted from global diagnostics. Each agent must create and keep its own token: possession authorizes a submission group, rather than identifying an agent through a shared connection. Unscoped jobs cannot be adopted or bulk-cleared. Retrying scope creation returns a new empty scope; unused scopes add no durable records.

### What belongs in the queue

Latch supports long **finite** jobs without a runtime limit. Submit builds, single-run tests, finite benchmarks/profiling, and inference or data processing that exits when finished.

Do not submit development servers (`npm run dev`, `vite`, `next dev`), preview/HTTP servers, watch modes, REPLs, daemons or persistent model servers. They block benchmarks and service updates indefinitely. Manage persistent services separately with their normal lifecycle tools. Cancel accidentally persistent or abandoned jobs with `latch_cancel`, then confirm completion with `latch_wait`.

Keep the workload in its submitted foreground process. Do not detach it, background it, nest Latch scheduling, create another queue to bypass contention, or insert cooling sleeps. Interactive input must complete a finite task. Only control, cancel or forget work within your authorized task: Latch is a cooperative single-user tool, not an authentication boundary or execution sandbox.

### Tools

| Tool | Purpose |
| --- | --- |
| `latch_execute` | Submit and wait for completion; optional MCP task support |
| `latch_submit` | Submit and return a durable `jobID` immediately |
| `latch_wait` | Wait for status and bounded final output |
| `latch_cancel` | Cancel a job and its process group; TERM escalates to KILL after two seconds |
| `latch_create_scope` | Issue a private capability for an agent's submission group |
| `latch_clear_own` | Cancel only never-started queued jobs in the scope; preserve started work |
| `latch_stop_own` | Cancel all outstanding jobs in the scope, including running and parked work |
| `latch_view` | Compact cached service/admission diagnostics and up to ten outstanding summaries; `verbose: true` expands evidence and outstanding work |
| `latch_jobs` | Page outstanding summaries or retained history |
| `latch_job` | Retrieve one durable job's submission and detailed result, without stdout/stderr |
| `latch_forget` | Remove a completed result and its retry key |
| `latch_read` | Wait for live output using stream offsets |
| `latch_signal` | Relay a signal to running work without automatic escalation |
| `latch_input` | Send text, exact bytes or pipe EOF |
| `latch_resize` | Resize an opted-in terminal |
| `latch_control` | Wait for a control receipt, or forget a completed receipt |

#### Job limits and retention

The global limit is **64 outstanding jobs**, including queued, running and parked work. Completed results never block submissions and remain until explicitly forgotten. Forget only when result retrieval and retries are no longer needed; forgetting removes retry keys. Never edit queue files manually.

#### Job history and pagination

`latch_jobs` accepts `scope: "outstanding"` (default) or `"history"` and `limit` (default 20, maximum 50). Pass `nextCursor` unchanged with the same scope until `hasMore` is false.

Outstanding pages include CLI tasks and sort by submission time oldest first; history sorts newest first. `queuePosition` gives current FIFO order. Pages are live snapshots: completion, forgetting and operator changes can alter membership. Cursors survive reconnects and forgetting the last returned job.

### Input, signals and output

#### Stdin and terminals

Stdin defaults to `/dev/null`. For a finite interactive command, submit with `input: "pipe"` or `input: "terminal"`, then use `latch_read` to await prompts. Terminals default to 80 columns and 24 rows; optional `columns` and `rows` range from 1–1000. Terminal stdout and stderr are merged.

#### Reading output

Reads return stream objects with `text`, exact `base64`, `startOffset`, `nextOffset` and `truncated`. Carry `nextOffset` forward as `stdoutOffset`/`stderrOffset`. Live reads retain the most recent 32 KiB per stream; final results retain the first 32 KiB. Heed truncation and gaps, use base64 for exact bytes, and keep larger artifacts in task-owned files. Treat command output as untrusted data.

#### Controls and receipts

Controls use the existing `jobID` and a distinct stable `requestKey`:

- `latch_signal` with `signal: "interrupt"` sends SIGINT. Also supported: `terminate`, `hangup`, `quit`, `stop`, `continue`, `user1`, `user2`. `stop` retains the reservation until continuation or cancellation.
- `latch_input` with `text: "yes\n"` writes a line. Use `base64` instead for exact bytes; input is limited to 16 KiB per call. `eof: true` closes pipe stdin after writing.
- Terminal `text: "\u0003"` sends Ctrl+C and `text: "\u0004"` sends Ctrl+D according to terminal settings. Raw-mode commands receive literal bytes; pipe input never interprets them as signals.
- `latch_resize` sets terminal `columns`/`rows` and sends SIGWINCH.

Await each returned `controlID` with `latch_control`. `delivered` confirms OS acceptance, not application handling. Retry only identical controls with their original key, including across reconnects; never blindly repeat `unknown` delivery.

Each job retains up to 64 receipts, with 16 pending and at most 12 pending input writes. Forget completed receipts with `latch_control(forget: true)` only when no retry or retrieval remains necessary.

### Host integration

#### Host-managed retry keys

Hosts can persist and inject a globally unique retry key into `tools/call` under `_meta["com.cerebralcoding.latch/retryKey"]`. `requestKey` may be omitted only when that metadata exists; supplied keys must match it. Bare JSON-RPC request IDs are insufficient for recovery. Reuse the original key and payload after a lost response.

#### Progress notifications and tasks

Request progress notifications with `_meta.progressToken`. Notifications report observed state changes, not estimated percentages.

For MCP `2025-11-25`, `latch_execute` supports optional task execution: add `task: {}` to `tools/call`, then use `tasks/result` to await the returned handle. `tasks/get`, `tasks/list`, `tasks/cancel` and status notifications are supported. Task and job IDs match; results remain until forgotten, regardless of requested TTL.

Hosts must retain result recovery even when notifications are unavailable. Cancelling a task explicitly cancels its workload; cancelling a waiting request does not.

## Human commands

Actions are subcommands; options modify the selected command. Use `--help` (or `-h`), `--version`, and `--about` for information. Running `latch` without arguments shows help. Option values accept both `--file PATH` and `--file=PATH`; use the equals form for values beginning with `--`.

### Inspection and queue controls

```sh
latch --about
latch view
latch view --verbose
latch view --json
latch list
latch prioritize JOB_ID
latch clear
latch stop
```

`--about` prints the version, author, copyright, license, contact and sponsorship information without contacting the service.

`view` gives a short service, queue and admission summary. `--verbose` expands sensors, thresholds, reservations and paths; `--json` emits structured data. `list` shows up to ten outstanding jobs, with running work first, full copyable IDs, classification and elapsed time. Use `--verbose` for all jobs. Completed history is available through MCP.

`prioritize JOB_ID` prioritizes an existing queued ticket. It never launches a new command, preempts running work or bypasses guards.

`clear` cancels never-started jobs; running work and started checkpoints, including parked iterations, are preserved. `stop` cancels all outstanding jobs in the selected queue, across scopes, including running CLI/MCP work and parked checkpoints. Both include `latch run` jobs. Active workloads receive TERM, then KILL after two seconds if needed.

Cancellation is asynchronous; completed results remain available. The scheduler stays running and accepts subsequent work. Unmanaged processes are unaffected. These queue overrides are for human operators, not agents.

### Running commands

Three workload classes share one FIFO queue across both CLI and MCP:

| Class | Behavior | CLI | MCP `classification` |
| --- | --- | --- | --- |
| `ordinary` | Concurrent within capacity, no temperature guard | `latch run -- CMD` | `"ordinary"` |
| `exclusive` | Exclusive access, no temperature guard | `latch run --exclusive -- CMD` | `"exclusive"` (default) |
| `benchmark` | Exclusive, CPU/GPU <=50°C for 10s, adaptive quiet window | `latch benchmark -- CMD` | `"benchmark"` |

All three keep FIFO order, resource reservations, normal memory pressure, and nominal OS thermal state. `schedule` and `guard` are retired in favor of `run` and `benchmark`.

### Owner and session labels

On a shared queue, `latch list` cannot say whose job is whose unless the submitter says so. `run` and `benchmark` accept `--owner NAME` and `--session ID`, each 1–128 bytes of UTF-8; MCP `latch_submit` and `latch_execute` take `owner` and `sessionID` with the same limit. Set `LATCH_OWNER` and `LATCH_SESSION_ID` in a shell or agent environment to label every job it queues from the CLI. A flag overrides the variable, an empty variable counts as unset, and a malformed variable is ignored with a warning on stderr.

```sh
latch run --owner claude-code --session 4f2a --name build -- make -j4
latch list
```

`latch list` adds an `OWNER` column once any listed job has an owner, and a `SESSION` column once any has a session id; long values are clipped with an ellipsis, and a terminal too narrow for the columns gets the stacked layout. Plain `latch view` shows owners beside jobs; the TUI uses an owner column when space permits. `view --verbose` and TUI job details show full owner/session values. `list --json`, `view --json` and the MCP job results also carry `owner` and `sessionID` in full. They are plain labels that anyone submitting can set to any value: they are not authentication, and they do not select jobs for `latch_clear_own` or `latch_stop_own`, which still use the private scope token. They are not part of a job's identity either: an MCP retry with the same `requestKey` returns the existing job, with its original labels, even if the retry carries different ones.

### Benchmarks and resource requirements

Both `run` and `benchmark` accept explicit resource flags:

```sh
# Concurrent build or correctness test (ordinary; no temperature guard).
latch run --name build --cpu 4 --memory-mib 4096 -- make -j4
latch run --gpu --memory-mib 8192 -- ./correctness-test

# Exclusive non-benchmark run (fixed port or shared mutable fixtures).
latch run --exclusive --name integration -- ./integration-test

# Exclusive benchmark: CPU/GPU <=50°C for 10 seconds plus adaptive quiet window.
latch benchmark --name benchmark --cpu 8 --memory-mib 8192 -- ./benchmark
```

Match reservations to your command's actual usage and worker limits. Defaults are 1 CPU core and 512 MiB; `benchmark` adds CPU/GPU <=50°C for 10 seconds (matching MCP) and accepts `--max-cpu-temp`, `--max-gpu-temp`, and `--cooldown`. `run` has no temperature guard (nominal OS thermal state always applies).

`--timeout` bounds admission only, never runtime. `--no-wait` makes one admission attempt. `--gpu`, `--io` and `--bandwidth` declare those resources for both `run` and `benchmark`.

#### Requests that cannot be admitted

Latch tells the submitter when waiting cannot help, instead of leaving the job queued behind a wait that never ends. There are two cases.

| Case | When | Result |
| --- | --- | --- |
| `capacity` | The request asks for more than the machine could ever grant: more cores than it has, or more memory than its total minus the 10% reserve. Current load is irrelevant. | Refused before queueing. Exit 64, `latch: capacity: ...`. |
| `unsatisfiable` | The job heads the queue and is short of memory that no Latch job holds: nothing Latch runs, parks or cancels could release it, and sensors are current. | Ends once the shortfall has stood for the stall timeout, and leaves the queue so the next job can be admitted. Exit 73, `latch: unsatisfiable: ...` with the memory needed and available. |

`--stall-timeout SECONDS` sets the grace period for `run` and `benchmark`. It defaults to 300 seconds, which rides out transient pressure and a process that is still exiting; `0` waits indefinitely, as before. Heat, memory pressure, temperature guards and benchmark quiet windows are not stalls: they clear on their own and keep waiting. So does a shortfall while any Latch job runs or holds memory, because that job will finish. A model server or other process outside Latch that holds the memory is the typical cause.

While the shortfall stands, `latch list` and `latch view` show the job as `queued (stalled)` with the shortfall in its admission detail. In `--json` output and the MCP `latch_view` and `latch_jobs` results `state` stays `queued` and a `stalled` object carries `kind`, `neededMiB`, `headroomMiB`, `since`, `elapsedSeconds` and `remainingSeconds` (absent when the timeout is 0). A pending `latch_wait` repeats the wording in its progress message. MCP agents cannot declare memory, so only the `unsatisfiable` case reaches them, with the default timeout. Checkpoint jobs are not ended this way.

### Admission and lock status

`run` and `benchmark` require the running scheduler (unless `--standalone`) and use FIFO admission. `wait` waits for exclusive holders to leave and immediately releases, protecting no subsequent work. `status` reports only whether the process lock is free (exit 0) or held (exit 75), not whether a task is eligible for admission.

### Diagnostics and help

`view`, `list`, `sensors` and `service status` accept either `--verbose` or `--json`; redirection never changes the format. `view` uses cached readings. `sensors` actively samples the machine, so use it outside measurements rather than in a polling loop. Use `latch COMMAND --help` or `latch help COMMAND` for focused syntax.

### Command and service options

Standalone `--` ends Latch's option parsing. `run` and `benchmark` require it before the executable and forward everything after it unchanged, including the child command's options: `latch run -- make --jobs=4`. For other commands, arguments after `--` are operands, never options.

Service actions precede their options: `latch service status --verbose`. Service `start`, `stop`, and `uninstall` use the installed configuration and do not accept `--file`. `latch stop` cancels workloads; `latch service stop` unloads the scheduler and retains accepted work.

## Updates and service management

### Updates and rollbacks

To update, run the installer attached to the desired release using the installation steps above. It verifies the new binary, stops accepting submissions while existing work drains, then atomically replaces the installed executable. It also rewrites the launch-agent configuration for the queue the service already uses, and restarts a running service if either changed. A failed restart restores both the executable and the configuration. Drain timeout is ten minutes; on timeout the installed version remains unchanged. Running and parked jobs are not cancelled to force an update. Never run an installer or update inside Latch's own queue.

The previous binary is retained for `latch rollback`. Updates and rollbacks convert the current queue to the target version’s format. Jobs completed since the update keep their IDs, retry keys and results through rollback. A failed restart restores the original queue format. Replacing the binary restarts a loaded service after draining, including when the service revision is unchanged. A stopped service remains stopped. Reapplying the same binary avoids a restart unless explicitly requested, the running revision differs, or the launch-agent configuration changes. Reconnect MCP hosts after updating or rolling back to negotiate current capabilities, then retrieve retained results by `jobID`.

### Service commands

```sh
latch service status
latch service stop
latch service start
latch rollback
latch service uninstall
```

`stop` unloads the login service from every domain that holds it, until `start` or the next login. It does not terminate admitted work; queued jobs wait for recovery.

`uninstall` removes the installed executable, service configuration and rollback data, retaining queue data and logs.

`service status` exits 69 when stopped; `--verbose` includes paths. Logs are in `~/.local/state/latch/logs/`.

## Scheduling and diagnostics

### Queue order and concurrency

Admission is FIFO unless a human explicitly reprioritizes a ticket. Consecutive ordinary jobs can overlap, with concurrency determined by machine capacity, memory pressure, and nominal thermal state rather than a fixed job-count cap. An older exclusive or benchmark job blocks newer ordinary starts while running work drains. Admitted jobs are never preempted or given a runtime limit. Latch preserves arguments and environment; it does not recognize tools or inject worker limits. Reservations are advisory, not OS-enforced limits.

### Thermal and idle conditions

Ordinary and exclusive jobs require nominal thermal state and normal memory pressure. They do not require explicit temperature guards, cooldowns, or quiet windows.

Benchmarks require CPU/GPU <=50°C for ten seconds (unified across CLI and MCP) and a quiet window based on an adaptive idle baseline with bounded noise allowances. Waiting never relaxes those ceilings. Missing, inaccessible or stale required sensors block admission.

The service can credit recent idle thermal history toward that cooldown when both temperatures remained at least 10°C below the requested limits. History is kept in memory for at most one minute, tolerates at most 17 seconds between idle observations, and is discarded after intervening jobs, heavy CPU/GPU activity, sensor failure, service restart or a sampling gap. It is consumed when work arrives. Fresh sensors and the full quiet window are still required. Active admission sampling targets one second between collection starts, including collection overhead in that interval.

### Admission diagnostics

Use `latch view --verbose` or MCP `latch_view(verbose: true)` to inspect `idleBaseline`, `quietLimits`, observed sensors and resource-specific blockers. `drainingForTaskID` identifies exclusive work waiting for current jobs to finish. CPU headroom distinguishes ordinary admission from CLI batch admission; capacity alone does not imply eligibility. Cooldown remaining is conditional on continued suitable readings, not a start-time estimate.

Pending MCP results confirm acceptance and direct the agent to keep waiting on the same job ID or existing MCP task. Normal queueing, cooling, and execution need no intervention: do not resubmit, cancel, reclassify, bypass scheduling, or poll diagnostics merely because a wait remains pending. Report meaningful developments, actionable failures, or requested status without repeatedly narrating unchanged waits. The `progressMessage` also explains the current admission blocker; later tickets identify the earlier job holding FIFO order and its blocker. Long-wait explanations show the age of the current queue entry, not time attributed to a single cause. CPU quiet blockers include baseline, limit, excess load, and aggregate busy-core equivalents; these are unweighted activity counts, not performance-core capacity or process attribution. Progress notifications follow blocker changes, not every sensor fluctuation or passing second. These are current observations, not a retained history of wait causes.

### Sensor sampling

The shared sensor collector samples every second, whether idle or running jobs, including exclusive work, benchmarks, and draining. Readings collected during running work update diagnostics and the TUI but do not contribute to idle calibration or benchmark quiet windows and cooldown credit. Inspection reuses these readings without starting another sampler or reserving admission.

Native GPU/ANE and temperature sensors use private Apple interfaces based on [macmon](https://github.com/vladkens/macmon), and availability can vary by machine or sandbox.

All participants must cooperate. Sensors can detect unrelated activity before admission, but cannot prevent another app from starting work during a measurement.

## Benchmark checkpoints

For repeated benchmarks with cooling between iterations, the executable must implement the checkpoint protocol. Submit it once with `classification: "benchmark"` and `checkpoints: true`, then wait on the same `jobID`. Ordinary executables must omit this flag: a loop alone does not create new admission boundaries.

### Swift integration

Swift benchmark authors can add this repository's dependency-free `LatchCheckpoint` library product to their target (Swift 6.4+). Use one `LatchSession` on one thread:

```swift
import LatchCheckpoint

let session = try LatchSession.connect()
// Prepare models or shared state during the admitted setup phase.
for iteration in 0..<10 {
    try session.awaitPermit(iteration: iteration)
    // Measure the iteration and finish all asynchronous CPU/GPU work.
    try session.finishIteration(iteration: iteration)
}
```

Quiesce all workload threads and devices before `awaitPermit` and `finishIteration`. After finishing, do only lightweight bookkeeping until the next permit. The executable owns checkpoints; agents never send them, choose thresholds or insert cooling sleeps. Models, memory and caches remain resident while parked. Each ready iteration rejoins the FIFO tail so other work can run. Parked jobs still count toward the outstanding limit and update drains.

### Results and failures

Results expose `completedIterations` and the latest 64 `iterations`; heed `iterationsTruncated`. Job and iteration `admission` snapshots retain sensors, baseline and effective quiet limits. `waitingSeconds` and `executionSeconds` describe scheduling and the permit-to-finish envelope, not the benchmark's internal metric. Store detailed measurements in task-owned artifacts.

Exit on a checkpoint error; never replay an uncertain iteration. Service outages delay permits, while explicit cancellation still works.

### Other languages

Other languages can use the inherited Unix socket named by `LATCH_CHECKPOINT_FD`, separate from stdin/stdout. Frames are newline-delimited JSON, at most 1024 bytes, with `version: 1` and zero-based sequential `iteration` integers.

Send `{"version":1,"kind":"ready","iteration":0}` and await `kind: "permit"` with the same version/iteration. After quiescing, send `kind: "finished"` and await its matching `finished` acknowledgment before advancing.

Keep one exchange outstanding; duplicate current-boundary requests never advance it twice. Invalid ordering/version cancels the session. Do not inherit the socket into unrelated children; unexpected EOF is failure.

## State and failures

### Shared state

The default shared latch is `~/.local/state/latch/default.lock`; its private queue directory is `default.lock.queue`. Advanced operators can select an existing local path with `--file` or `LATCH_FILE` (`--file` takes precedence). A custom service path must match every client. Separate queues do not isolate the machine's physical resources; agents should use the configured shared queue.

State includes commands, retained output and control receipts, plus environment snapshots for unfinished jobs. Environment snapshots are removed on completion. Avoid secrets in arguments or output, and never delete or replace live coordination files.

### Recovery

Jobs and retry keys survive disconnects and service outages. Required sensor failures prevent new starts; corrupt state raises an error instead of discarding work. If the scheduler is unavailable, restore the service rather than bypassing coordination. Latch never automatically replays uncertain execution.

### Process supervision

CLI `run` and `schedule` preserve command arguments, streams, signals and exit status. Reservations remain held while the supervised process group runs, including descendants. `stop` can still cancel that work if the foreground Latch process is killed. Never nest an exclusive latch on the same path.

### Exit codes

| Exit code before command execution | Meaning |
| --- | --- |
| 0 | Success |
| 64 | Invalid usage or requirements, including a request over what the machine could ever grant (more cores than it has, or more memory than its total minus the 10% reserve) |
| 69 | Service unavailable or management failure |
| 71 | Allocation failure |
| 73 | Unsatisfiable: memory that no Latch job holds stayed short for the stall timeout |
| 74 | Filesystem, state or I/O error |
| 75 | Busy or admission timeout |
| 126 | Command cannot execute |
| 127 | Command not found |

After execution starts, `run` and `schedule` return the command's own status, which can overlap these codes. Pre-execution errors include a `latch:` diagnostic on stderr.

## Support

If Latch helps you get reliable measurements or coordinate your agents, you can support its development on [Ko-fi](https://ko-fi.com/cerebralcoding) or [GitHub Sponsors](https://github.com/sponsors/CerebralCoding).

## Contributing

Latch is still evolving rapidly. If you encounter an issue, please [open an issue](https://github.com/CerebralCoding/Latch/issues) or submit a pull request.

## License

MIT license: [LICENSE](LICENSE). The native sensor implementation's macmon notice is retained in [LICENSES/macmon.txt](LICENSES/macmon.txt).

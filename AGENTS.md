# Agent instructions

Latch has released installations. Keep live requests strict. Persisted state changes require tested, reversible migrations during update and rollback.

## Version and Contract Freeze

The release version is frozen at **0.24.0**. Publication requires explicit user approval. The scheduler-state schema is **2**. The service revision, diagnostic schema and checkpoint wire schema are **1**. MCP supports **2025-11-25** only.

Do not bump the release version or any revision/schema counter, change a persisted or wire contract, or add protocol compatibility without the user's explicit approval for that specific change. Routine implementation requests, verification, commits, and pushes do not authorize those changes. Do not update the installed binary or running service without an explicit installation/update request.

## Formatting

Latch is an explicit exception to the global `zsh -ic 'format'` workflow. Use the official formatter bundled with the selected Swift 6.4 toolchain, scoped to this repository:

```sh
swift format format --in-place --recursive --configuration .swift-format Package.swift Sources Tests
swift format lint --strict --recursive --configuration .swift-format Package.swift Sources Tests
```

Do not run the global formatter or add a formatter package dependency. Use the same Swift 6.4 toolchain for formatting and verification.

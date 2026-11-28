Objective: Phase 03 of native PowerShell CodeMode (deferred discovery and Off/On/Only exposure). Production code, docs and tests are in place. Focused CodeMode (273), module integration (21), and decision (552) checks passed on PowerShell 7.6.9. Details: Docs/CodeMode/PROGRESS.md.
Constraints: one phase at a time; no commits/pushes; do not stage or unstage.
Phase 03 complete: full regression 2,484 checks, diff checks clean. No live provider tests or PowerShell 7.0 runtime verification.

Current objective: Phase 04 only. Audit found per-harness session IDs, new branch IDs on `-ContextPath`, and explicit atomic context exports. Reuse these for committed state, with a host-only transaction per CodeMode script. Use only authorized configured question decision tools with nested approval, the existing protocol adapters and deadline-bound requests. No Git index operations.

Phase 04 complete. Added transactional session state, context-snapshot fork/resume, and typed decision requests with separate approval and usage tracking. Decision tests from completed agent `782e7e24f4424e52b8ba26a38274d738` are integrated. Fixed leaked scoped mocks in the Python and CodeMode decision test fixtures.

Verified on pwsh 7.6.9: focused CodeMode 371, full harness 2,582, module integration 21, standalone decision 556, focused Python 268. Python followed by CodeMode in one fixture passed 444 checks; classify/filter docs example passed with a mock. Diff and format checks clean. No live provider or PowerShell 7.0 testing; synchronous I/O can still return late. Details: `Docs/CodeMode/PROGRESS.md`.

Phase 05 complete at base `8de7246`: `Invoke-AgentTools` reserves bounded batches on the owner and dispatches only audited built-ins in isolated native workers. Added linked cancellation, deferred runspace disposal, supported transport/console waits and owned process cleanup. Default Off and public parameters were preserved. See `Docs/CodeMode/PROGRESS.md` for the audit, tests and remaining limits.

MCP agent `37320175e7e7470b9791006711515c57` and decision transport agent `dbe1d956a5544a229a8fe39b70aa7ce0` completed; results/status are under `.agents/children/<id>/`. On pwsh 7.6.9 / Windows: focused CodeMode 434, full harness 2,645, module integration 21, standalone decisions 564; streaming, shell, Python and console checks also passed. No live providers or PowerShell 7.0 runtime test. Blocking host or raw .NET/native work remains cooperative only.

Next: user review; Phase 06 not started.
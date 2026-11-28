# Phase 05 — Parallel orchestration and lifecycle

## Objective
Support bounded batch tool execution, cancellation propagation and reliable cleanup without violating dispatcher affinity or existing authorization.

## Requirements
- Implement Invoke-AgentTools accepting array of `{name,arguments}` entries and optional throttle. Preserve input order in returned envelopes and per-item IDs. Validate batch and reserve budget atomically before dispatch; define behavior for invalid entries (per-item error or reject whole batch before effects).
- Parallelize only handlers explicitly known safe for concurrent use. Unknown, interactive, mutating, runspace-affine or shared MCP transports default sequential unless existing implementation guarantees safety. Do not use ForEach-Object -Parallel with injected helpers as a substitute for the bridge. Reuse existing concurrency facilities; no shared mutable session objects on arbitrary threads.
- Bound active calls, pending queue, per-tool result size and global invocation duration. Avoid starvation of host UI and cancellation; maintain host pump while approvals and requests are pending. Return results in request order, not completion order. Document fail-fast vs collect-all (default collect-all, cancellation stops new dispatch).
- Propagate host cancellation and deadline to runspace, queue and supported dispatcher/MCP/decision cancellation APIs. Reject new work on cancellation, complete pending waiters, ignore late completions and dispose resources in defined order. Do not retry effects automatically.
- Reuse existing native-process tracking if present. For directly invoked native programs, document process-tree ownership limitations; implement best-effort termination only for reliably tracked owned processes. Never kill unrelated processes. In-process arbitrary .NET/native operations may resist cancellation; report incomplete cleanup and avoid claiming hard timeout. If hard isolation is later desired, propose separate pwsh process as future work, not a sandbox.
- Expose progress via existing UI, bounded/rate-limited. Avoid model context growth from progress events. Maintain compatibility with Ctrl+C and session shutdown.

## Tests and acceptance
- Mock concurrent-safe delayed calls overlap within throttle; unsafe handlers serialize; result order stable.
- Batch over budget rejected without partial execution; per-item error does not erase other successful results.
- Cancellation before start, while queued, during supported MCP request, and during approval returns documented status; no orphaned waiters or unobserved errors.
- Repeated run/cancel stress test and session shutdown; native process test only with disposable owned process; document platform-specific limits.
- Test timeout and partial side effects: successful first call remains committed, staged state not committed if invocation fails.

## Deliverables / gate
Batch scheduler, cancellation and cleanup integration, stress tests, progress docs and limitations. If existing dispatcher cannot safely parallelize, deliver correct sequential fallback with explicit limitation, not fake concurrency.

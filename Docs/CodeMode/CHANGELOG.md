# CodeMode changelog

## Phase 06

- Added optional tightening limits to the existing Mode configuration without changing default Off exposure or snapshot format.
- Added correlated, bounded metadata events through the existing logger and PassThru; payloads and state values are excluded.
- Bounded incidental and diagnostic stream retention during execution, plus explicit result count and serialized reply budgets.
- Fixed oversized errors producing JSON that the ordinary dispatcher could slice; envelopes now reserve failure metadata and report omissions.
- Added a deterministic fake-provider/fake-MCP release workload and strengthened prior-phase cancellation regression setup.

Phases 01-05 introduced the dedicated PowerShell runtime, owner-thread tool bridge, deferred discovery/exposure modes, transactional session state and typed decisions, and bounded batches/cooperative cancellation. Verification and known limits for each phase are recorded in PROGRESS.md.
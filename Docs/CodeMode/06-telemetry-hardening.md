# Phase 06 — Telemetry, resource limits and release readiness

## Objective
Make CodeMode diagnosable, bounded and maintainable, with reliable end-to-end regression coverage and documentation.

## Requirements
- Integrate existing logging/event system. Record outer invocation ID, nested call IDs, tool names, timings, statuses, approval outcomes, counts, output bytes, truncation, state bytes and available model usage. Avoid raw scripts, arguments, outputs and state values by default; respect existing redaction and log retention. Debug logging must be opt-in and documented.
- Enforce configurable script length, time, nested count, queue capacity, concurrency, output/result size, diagnostics, state quotas and discovery limits; choose defaults compatible with architecture and existing tighter limits. Raw PowerShell allocations and CPU consumption cannot be reliably bounded by these application limits; explicitly document lack of memory/CPU sandbox. No claim that script cancellation is a hard kill.
- Return valid provider-compatible results even when truncating: truncate fields before serialization, mark omitted counts, preserve envelope and avoid invalid JSON. Reserve room for status/error metadata. Existing compaction and transcript export/resume must retain coherent outer tool call/result pairs.
- Verify approval coverage, shell-denial parity, recursion guards, stale registry handling, prompt-injection treatment, cancellation and state failure paths. Document direct raw shell access can bypass individual file/network tool checks; disable CodeMode when restrictive policies apply.
- Run local integration using fake provider and fake MCP server if existing fixtures permit. Verify one LLM-generated script can discover a tool, invoke multiple dependent calls, filter output, stage state and return a result. No real services or paid calls by default.
- Update user guide, CLI help, examples, configuration reference, security model, troubleshooting, migration/rollback, changelog and existing contributor instructions. Rollback: switch Off; do not delete user state without request. Ensure new files are loaded by module manifest/import conventions and package/release process.

## Acceptance matrix
| Scenario | Expected |
|---|---|
| Default Off | Existing suite passes |
| On | Direct + CodeMode tools |
| Only | Minimal exposure + discovery |
| No-shell / restricted write | CodeMode unavailable |
| Approval denial | No execution |
| Multiple dependent calls | One outer inference/tool turn |
| MCP/custom tool failure | Structured error |
| Timeout/cancel | Bounded response where cooperative; limitations reported |
| State resume | Correct session values |
| Provider adapters | Valid schemas and transcript |
| Output overflow | Valid bounded envelope |
| Repeated invocations | No observed resource leaks under tested conditions |

## Release gate
Run all focused and existing tests; record commands, environment, failures and skipped cases. Measure schema exposure, returned output size and inference count with mocked deterministic workload (not fabricated savings). Review diff for secrets and unintended changes. Provide list of modified files, known limitations and manual verification instructions. Do not publish or push automatically.

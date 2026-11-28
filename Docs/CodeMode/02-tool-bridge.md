# Phase 02 — Existing dispatcher and MCP bridge

## Objective
Allow generated scripts to call registered built-in, custom and MCP tools without another model inference. Preserve all current authorization and execution behavior.

## Requirements
- Inject Invoke-AgentTool; accept exact name and hashtable arguments. Resolve names through existing per-session registry; validate arguments with existing schema rules, including required keys, nested types and unknown keys where applicable.
- Create invocation-scoped thread-safe request queue and per-request completion signal. Worker enqueues request and waits cancellably. Host pumps queue while script runs; host invokes existing dispatcher on correct owner thread. Correlate request/response IDs, prevent double completion, reject requests after shutdown. Use immutable or safely copied DTOs; no arbitrary cross-runspace scriptblock execution.
- Reuse already connected MCP sessions, provider-independent tool adapters, tool approval and callbacks. Never reconnect per nested call. Preserve tool metadata, errors and structured outputs; respect existing MCP result and image conventions. Unsupported interactive or reentrant tools must fail explicitly rather than deadlock.
- Deny nested `codemode` and aliases; prevent indirect recursion via bridge/child-agent pathways according to documented recursion policy. Count every attempted nested invocation against per-execution budget, including denied calls. Enforce host deadline before dispatch; reject late responses after cancellation.
- Nested approvals occur through host UI using existing approval policy. Outer approval does not authorize a nested tool that normally needs separate approval. Never let generated arguments override policy or identity.
- Return normalized envelopes; retain partial results in script memory and expose only explicit output to model. Apply bounded per-result transport limits; do not unnecessarily truncate data before script filtering, but avoid unbounded buffers.

## Example
```powershell
$r = Invoke-AgentTool -Name '<actual registered tool>' -Arguments @{ path = 'README.md' }
if ($r.ok) { Write-AgentResult $r.data } else { Write-AgentResult $r.error }
```

## Tests and acceptance
- Fake tool receives validated arguments and returns exact structured data; multiple dependent calls in one script require one outer tool turn.
- Mock MCP transport reused; no extra connection; errors and unsupported content handled.
- Unknown, unauthorized, invalid args, nested recursion and exceeded budget rejected without executing handlers.
- Host-thread callback and nested approval verified; denial has no side effect.
- Timeout while queued/in flight, late response, dispatcher exception and worker failure do not deadlock or leak pending completions.
- Outer tool response valid for every supported provider; nested calls do not create orphan tool messages.

## Deliverables / gate
Bridge, registry adapter, envelope mapping, approval integration, mock tests and MCP examples. Sequential nested execution is sufficient for this phase.

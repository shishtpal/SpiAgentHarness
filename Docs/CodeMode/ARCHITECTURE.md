# Shared architecture and contracts

## Goal
Enable the model to generate raw PowerShell that orchestrates existing tools and performs deterministic data processing without intermediate model inference. Preserve original tool semantics and support token-efficient deferred schema discovery.

## Trust boundary
FullLanguage PowerShell runs with the host account privileges. A dedicated runspace is not a sandbox; scripts can access files, environment variables, network, native commands and .NET, and may interfere with host process state. Never claim that tool ACLs, AST filtering, or ConstrainedLanguage toggles alone enforce read-only access. Only enable raw execution when the existing policy allows unrestricted shell access and explicit approval (or an existing explicitly enabled YOLO equivalent). If a write restriction or shell denial applies, fail closed and omit CodeMode; do not silently weaken restrictions. Do not inject credentials, dispatcher internals or privileged session objects. Tool calls through the bridge must independently honor normal policy. CodeMode is not suitable for untrusted multi-tenant execution. No OS sandbox is required by this project.

## Flow
```
LLM -> codemode({code,description,timeout_seconds})
    -> host policy / approval / execution budget
    -> dedicated PowerShell runspace (fresh per invocation)
    -> injected helpers -> request queue -> owner-thread dispatcher
    <- structured tool response / error
    -> explicit output collector -> existing provider tool result
```
The host drains bridge requests while the script runspace runs, rather than blocking in EndInvoke. The bounded bridge admits one request at a time; the owner atomically reserves all slots in a batch before dispatch. Only registry-bound, audited text handlers can use the isolated native runspace pool. Workers receive copied call data and a minimal root context, not live session state or credentials. Owner-affine handlers, including shared MCP connections and approvals, are ordering barriers. No arbitrary PowerShell callbacks run on unmanaged threads.

## Model-facing tool
`codemode`: required `code` (string) and `description` (string); optional `timeout_seconds` (positive integer). Use existing provider schema adapter rather than hardcode OpenAI format. Host clamps timeout to configured bounds. One outer tool result. Nested calls are internal telemetry, not synthetic unmatched provider tool messages.

## Script helper contract
| Helper | Input | Result |
|---|---|---|
| Invoke-AgentTool | -Name string -Arguments hashtable | normalized envelope |
| Find-AgentTool | optional `-Query string -Limit int -Offset int` | ranked descriptor page |
| Get-AgentTool | -Name string | exact authorized schema |
| Get-AgentTools | optional `-Limit int -Offset int` | bounded descriptor page |
| Invoke-AgentTools | -Calls array -ThrottleLimit int | ordered envelopes |
| Write-AgentResult | pipeline input or explicit value | adds JSON-safe output |
| Write-AgentImage | supported image input | existing multimodal output adapter, if available |
| Write-AgentProgress | message | host UI, not model output |
| Save-AgentState | -Key string -Value object | staged JSON value; no output |
| Get-AgentState | -Key string | `{exists, value}` with a defensive copy |
| Remove-AgentState | -Key string | staged deletion; returns whether it existed |
| Invoke-AgentDecision | -Name string -Arguments hashtable | nested envelope from the authorized `questions` package |

Illustrative nested response: `{ok:true, tool:"name", call_id:"...", data:{...}, error:null}`; failures use `{ok:false,error:{code,message,retryable}}`. Preserve actual structured/multimodal payloads and existing error semantics; normalize only at boundary. Keep incidental PowerShell output separate from explicit results; capture bounded diagnostics, avoid formatting objects prematurely. Serialize with explicit depth and limits; reject cycles/unsupported types without exposing secrets. Output ordering is deterministic for explicit writes; batch results ordered by input index.

## Session state and decisions

The invocation context owns the committed state; the owner-thread bridge sees a per-script transaction and the worker sees only JSON requests and copies of returned values. A revision check and map swap commit under one lock after a successful script result. The context writer atomically exports committed state as a versioned `codeModeState` property outside `messages`; the snapshot's existing session ID and parent ID establish branch lineage. Import copies it into the new session, not into chat history. Compaction archives are not state exports.

Typed decisions resolve live, authorized `questions` definitions and fixed active profiles. The bridge validates via the package schema and existing protocol adapters, prepares the exact payload, then obtains approval. Provider replies use the existing decision response validators; only structured results and usage cross into the runspace. Usage is separate from chat, and only successful validated responses are counted. The CodeMode-only HTTP path uses the configured timeout and retries inside the remaining script time, with a linked token for the request and retry waits. Standalone decisions continue to use the original transport.

## Cancellation and ownership

A deadline token and optional host cancellation token are linked per execution. The owner stops admitting requests, resolves queued waiters, discards late results, and asks active pipelines and reliably owned children to stop. Supported console prompts and transport/process waits observe cancellation. Cooperating pipelines are joined and disposed; after a short grace, a non-cooperative pipeline retains its buffers and handles for deferred disposal when it eventually exits. Completed effects are not reverted; arbitrary .NET/native code and blocking embedders cannot be forcibly stopped. PowerShell pipeline interruption (Ctrl+C) unwinds the lifecycle through `finally`, independently of whether a tool envelope can be returned.

## Configuration

`-CodeMode Off|On|Only` and explicit `-CodeModeConfigPath` (`{"Mode":"Only"}`) select exposure. CLI overrides the config's mode only when explicitly supplied. Optional `Limits` can tighten application ceilings without changing shell or approval policies. Defaults: timeout 60 seconds (maximum 300), 100 shared bridge requests, batch concurrency at most 8. Output limits reuse `-MaxToolOutputChars` (CodeMode requires at least 512); the nested transport and explicit collector also have their own ceilings. State uses existing context persistence, and decision opt-in uses `-DecisionConfig` or `-DecisionConfigPath`. Absolute snapshot compatibility limits stay unchanged, so tighter per-invocation quotas never silently delete inherited state. See the [configuration reference](README.md#phase-06-telemetry-and-hardening).

Metadata events use the invocation's existing logger and a bounded in-memory history returned by `-PassThru`. Each event correlates an outer provider call ID and execution ID; requests add internal call IDs. No new telemetry files, retention service, provider tool messages or callbacks into PowerShell from background threads are introduced. Native .NET observers retain bounded record counts in output and diagnostic collections during execution and transfer with deferred cleanup when needed. These record and serialization limits cannot bound a single live object, raw PowerShell allocations, CPU use or external effects.

## Failure model
Stable errors: DISABLED, POLICY_DENIED, APPROVAL_DENIED, INVALID_ARGUMENT, TOOL_NOT_FOUND, TOOL_FAILED, TIMEOUT, CANCELLED, BUDGET_EXCEEDED, SERIALIZATION_FAILED, UNSUPPORTED, RECURSION_DENIED. Map to existing conventions as appropriate. Completed tool effects are not rolled back. Never retry or replay scripts automatically after partial execution. State staging rolls back on failed invocation, not external effects. Return bounded partial output and status when possible.

## Non-goals
JavaScript compatibility; persistent arbitrary runspace variables; new agent/provider implementation; OS-level sandbox; bypassing shell restrictions; automatic git pushes; guaranteed parallel execution of unsafe tools; generic LLM inference through decision API.
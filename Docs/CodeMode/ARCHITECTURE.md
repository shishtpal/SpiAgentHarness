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
The host must drain bridge requests while the runspace is running, not block in EndInvoke waiting for a script that itself waits on a host response. Keep runspace-affine callbacks and MCP session state on their owning execution context. Queue and completion primitives must not execute arbitrary PowerShell callbacks on unmanaged worker threads. Dispose resources on all exits. If existing asynchronous infrastructure differs, adapt while preserving this contract.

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
| Save-AgentState | -Key string -Value object | staged session state |
| Get-AgentState | -Key string | JSON value or explicit missing result |
| Remove-AgentState | -Key string | staged deletion |
| Invoke-AgentDecision | existing decision request shape | existing decision service result |

Illustrative nested response: `{ok:true, tool:"name", call_id:"...", data:{...}, error:null}`; failures use `{ok:false,error:{code,message,retryable}}`. Preserve actual structured/multimodal payloads and existing error semantics; normalize only at boundary. Keep incidental PowerShell output separate from explicit results; capture bounded diagnostics, avoid formatting objects prematurely. Serialize with explicit depth and limits; reject cycles/unsupported types without exposing secrets. Output ordering is deterministic for explicit writes; batch results ordered by input index.

## Configuration (provisional)
Phase 03 implements `-CodeMode Off|On|Only` and an explicit `-CodeModeConfigPath` JSON file (`{"Mode":"Only"}`); see the [usage notes](README.md#phase-03-discovery-and-exposure). Remaining settings below are provisional.

`TimeoutSeconds=60`, `MaxTimeoutSeconds=300`, `MaxToolCallsPerExecution=100`, `MaxParallelToolCalls=4`, `MaxOutputChars=16000`, `MaxStateBytes=1048576`, `MaxStateValueBytes=262144`, `EnablePersistentState=true`, `EnableToolDiscovery=true`, `EnableDecisionModels=true`. Use existing config conventions and stricter existing limits. CLI overrides config only when explicitly supplied. Invalid values fail validation. No independent setting may bypass current shell or approval policies. `Only` retains mandatory interactive/control tools if required by current harness; document actual exceptions.

## Failure model
Stable errors: DISABLED, POLICY_DENIED, APPROVAL_DENIED, INVALID_ARGUMENT, TOOL_NOT_FOUND, TOOL_FAILED, TIMEOUT, CANCELLED, BUDGET_EXCEEDED, SERIALIZATION_FAILED, UNSUPPORTED, RECURSION_DENIED. Map to existing conventions as appropriate. Completed tool effects are not rolled back. Never retry or replay scripts automatically after partial execution. State staging rolls back on failed invocation, not external effects. Return bounded partial output and status when possible.

## Non-goals
JavaScript compatibility; persistent arbitrary runspace variables; new agent/provider implementation; OS-level sandbox; bypassing shell restrictions; automatic git pushes; guaranteed parallel execution of unsafe tools; generic LLM inference through decision API.
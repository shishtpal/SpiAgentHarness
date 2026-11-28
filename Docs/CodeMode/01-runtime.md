# Phase 01 — Native execution runtime

## Objective
Provide a minimal opt-in PowerShell CodeMode tool that runs approved raw scripts in a fresh dedicated runspace, returns structured results and leaves normal agent behavior unchanged.

## Requirements
- Audit existing shell runner and reuse cancellation/approval/output helpers where compatible. Register `codemode` through the current tool registration and provider schema system. Default Off; expose only when shell policy permits.
- Parse code as PowerShell (do not interpolate it into a wrapper string); use AddScript or equivalent. Set intended workspace working directory without changing host location. Define explicit profile/module-loading behavior; do not import user profiles implicitly. FullLanguage only under trusted-shell policy.
- Create fresh runspace per invocation with minimal injected helpers: Write-AgentResult, Write-AgentProgress. Use asynchronous invocation and host-side deadline monitoring; clean up streams, runspace and PowerShell instance in finally. Handle terminating and nonterminating errors consistently, document semantics and expose error stream separately.
- Capture success, failure, duration, explicit JSON results and bounded diagnostic streams. Support pipeline values, scalar, arrays, null and nested objects; avoid accidental enumeration of arrays when preserving a single value. Reject invalid serialization. Never let host UI prompts hang worker execution; document unsupported interactive commands.
- Apply existing output limits and a timeout ceiling. Distinguish cooperative cancellation from hard termination; do not claim arbitrary .NET or native process execution is forcibly stoppable. Phase 05 expands lifecycle handling.
- Deny when existing shell/write restrictions are incompatible. Ask for script approval using existing policy before execution, unless existing YOLO permits. Do not duplicate approval bypass controls.

## Example
```powershell
$items = Get-ChildItem -File | Select-Object Name, Length
Write-AgentResult -InputObject @($items)
```
Use actual helper parameter convention in final docs.

## Tests and acceptance
- Off: no CodeMode tool; identical existing tool exposure.
- On with permission: model-facing tool executes arithmetic, loops, pipeline and structured object; no extra provider call inside execution.
- Denied shell, denied write under trusted execution, rejected approval: no script side effect.
- Invalid syntax, throw, nonterminating errors, empty output, nested JSON, Unicode, oversize output and timeout produce documented results.
- Two invocations do not share script variables; host location and ordinary module variables unchanged by normal scripts.
- Resources disposed after success/error; no lingering runspace on cooperative timeout.

## Deliverables / gate
Runtime, registration, configuration/help, focused tests, example, architecture mapping. Do not proceed until policy and backward compatibility tests pass. No MCP bridge or persistent state exposed yet.

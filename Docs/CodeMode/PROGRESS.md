# Implementation ledger

Repository revision: e93c5f9 (plus uncommitted Phase 01 changes)
PowerShell version / OS: 7.6.9 / Windows 10.0.26200 (code targets PowerShell 7.0+)
Existing test command: `pwsh -NoProfile -File Tests/Invoke-ModuleIntegration.Tests.ps1`, `Tests/Invoke-AgentHarness.Tests.ps1` (focused: `-CodeModeOnly`), `Tests/Invoke-DecisionModel.Tests.ps1`. Custom assertion harness (not Pester).

Actual source mapping:
- Entry point: `Public/Invoke-AgentHarness.ps1` (builds `$ctx`, tool table, system prompt, turn loop).
- Registry: `Private/AgentHarness/Get-AgentHarnessToolTable.ps1` -> `Get-AgentHarnessBuiltinTools.ps1` (feature `Get-*Tools` hashtables: Description, Parameters, RequiresApproval, Script).
- Dispatcher: `Private/AgentHarness/Invoke-AgentHarnessToolCall.ps1` (JSON object arguments, `ERROR:` convention, output limit, tool message).
- Approval: `Private/AgentHarness/Confirm-AgentHarnessAction.ps1` (y/N/guidance, `$ctx.YOLO`).
- Shell/Python runners: `Private/AgentHarness/Shell/*`, `Private/AgentHarness/Python/*` (native processes; not reused for in-process runspaces).
- MCP: `Private/AgentHarness/Mcp/*`; decisions: `Private/AgentHarness/Decisions` + `Private/DecisionModels/*`; sub-agents: `Private/AgentHarness/SubAgents/*`; provider schema: tool table -> OpenAI-compatible request built in the turn loop.

| Phase | Status | Tests / evidence | Decisions / blockers |
|---|---|---|---|
| 01 | Implemented | `-CodeModeOnly`: 218 checks passed (includes fixture import checks); full suites pass (21 / 2429 / 545) | See Phase 01 notes |
| 02 | Not started | — | — |
| 03 | Not started | — | — |
| 04 | Not started | — | — |
| 05 | Not started | — | — |
| 06 | Not started | — | — |

## Phase 01 notes

Changed files:
- New: `Private/AgentHarness/CodeMode/Get-AgentHarnessCodeModeTools.ps1`, `Invoke-AgentHarnessCodeModeTool.ps1`, `Get-AgentHarnessCodeModeHelpers.ps1`, `Format-AgentHarnessCodeModeResult.ps1`, `Write-AgentHarnessCodeModeProgress.ps1`, `New-AgentHarnessCodeModeError.ps1`; `Tests/AgentHarness.CodeMode.Tests.ps1`.
- Modified: `Public/Invoke-AgentHarness.ps1` (`-CodeMode Off|On`, `$ctx.CodeMode`, help), `Private/AgentHarness/Get-AgentHarnessBuiltinTools.ps1` and `Get-AgentHarnessToolTable.ps1` (`-AllowCodeMode`), `Tests/Invoke-AgentHarness.Tests.ps1` (`-CodeModeOnly`, suite inclusion), `Docs/Invoke-AgentHarness.md`, `Docs/CodeMode/README.md`, this file.

API: `Invoke-AgentHarness -CodeMode Off|On` (default Off). Tool `codemode {code, description, timeout_seconds?}`. Runspace helpers `Write-AgentResult [-InputObject] <object> [-Depth <1-64>]` (pipeline-capable), `Write-AgentProgress [-Message] <string>`.

Decisions:
- Registration reuses the existing tool table and dispatcher; no new registry. Exposed only when `On` AND shell AND write are allowed (fail closed); runtime rechecks `$ctx`. Approval reuses `Confirm-AgentHarnessAction` / YOLO; no new bypass.
- Config deviation: only `Mode` (`Off|On`) is a parameter. `Only` belongs to Phase 03. Timeout default 60 / max 300 are fixed constants; requests above 300 are clamped, not rejected. Output limit reuses `-MaxToolOutputChars`. No config file was added, because the harness has no general config file convention for tool settings.
- Script runs via `AddScript` on a fresh `CreateDefault2` runspace with no host (prompts fail fast), `BeginInvoke` plus host polling, `Stop` at the deadline, and disposal in `finally`. Code is parsed before approval.
- Explicit results are serialized to JSON inside the helper at write time (snapshot semantics). The envelope is built in the host and reduced to stay valid JSON within the limit.
- Pre-execution failures use `ERROR: <CODE>: message` (existing dispatcher convention). Runtime outcomes use the JSON envelope. Helper failures map to `SERIALIZATION_FAILED` / `BUDGET_EXCEEDED`, and script throws map to `SCRIPT_FAILED` (added to the stable list).
- The system prompt is unchanged so Off is byte-identical. Guidance lives in the tool description. Sub-agents do not inherit CodeMode.

Acceptance mapping (all automated in `Tests/AgentHarness.CodeMode.Tests.ps1`): Off exposure identical; On adds only `codemode`; shell/write/NoBuiltinTools/NoShellTool omission; denied policies and rejected approval leave no side-effect file; syntax error not executed; arithmetic/loop/pipeline/structured result; scalar, array (no enumeration), null, nested, Unicode; empty output; nonterminating vs terminating errors; cycle serialization failure; Read-Host does not hang; oversize envelope valid and bounded; result budget; cooperative timeout; timeout clamp; runspace count unchanged; no variable sharing; host location and module variables unchanged; end-to-end mocked provider uses exactly two requests (no extra provider call).

Test results (local run, PowerShell 7.6.9):
- `Tests/Invoke-AgentHarness.Tests.ps1 -CodeModeOnly`: exit 0, 218 checks passed.
- `Tests/Invoke-ModuleIntegration.Tests.ps1`: exit 0, 21 checks.
- `Tests/Invoke-AgentHarness.Tests.ps1` (full, now includes CodeMode): exit 0, 2429 checks.
- `Tests/Invoke-DecisionModel.Tests.ps1`: exit 0, 545 checks.
- `git diff --check`: clean.
- Not tested: PowerShell 7.0 itself, and live models.

Limitations:
- Not a sandbox: FullLanguage with host privileges. Process-wide state (environment variables, `[Environment]::CurrentDirectory`, static .NET state) can still be changed by scripts.
- Blocking .NET/native calls cannot be forcibly stopped. The runspace is abandoned after a 2s grace and may linger until the call returns (Phase 05).
- On PowerShell 7.0, `ConvertTo-Json` may not warn on depth overflow, so silent truncation is possible there. It is detected on 7.1+.
- Host Ctrl+C during execution disposes the pipeline in `finally`. A stuck native call may delay that.
- No tool bridge, discovery, state or decisions yet (Phases 02-04).

Manual verification: run `Invoke-AgentHarness 'Use codemode to sum 1..10' -CodeMode On` with a model, approve the prompt, and confirm one tool result envelope.
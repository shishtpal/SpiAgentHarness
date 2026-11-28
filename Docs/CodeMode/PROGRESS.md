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
| 02 | Implemented | `-CodeModeOnly`: 243 checks passed (25 new bridge checks); full suites pass (21 / 2454 / 549) | See Phase 02 notes |
| 03 | Implemented | Focused 273; full suites 21 / 2484 / 552 | See Phase 03 notes |
| 04 | Implemented | Focused 371; full suites 21 / 2582 / 556 | See Phase 04 notes |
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
- No discovery, state or decisions yet (Phases 03-04). The tool bridge was added in Phase 02.

Manual verification: run `Invoke-AgentHarness 'Use codemode to sum 1..10' -CodeMode On` with a model, approve the prompt, and confirm one tool result envelope.

## Phase 02 notes

Changed files:
- New: `Private/AgentHarness/CodeMode/Invoke-AgentHarnessCodeModeBridge.ps1` (host-thread queue pump), `Complete-AgentHarnessCodeModeRequest.ps1` (single completion), `Invoke-AgentHarnessCodeModeNestedCall.ps1` (policy, budget, schema, dispatcher reuse, envelope mapping), `Test-AgentHarnessCodeModeArguments.ps1` (schema validation); `Tests/AgentHarness.CodeModeBridge.Tests.ps1` (dot-sourced from `AgentHarness.CodeMode.Tests.ps1`).
- Modified: `Invoke-AgentHarnessCodeModeTool.ps1` (bridge state, `WaitAny` on completion/wake handles, pump, shutdown cancellation), `Get-AgentHarnessCodeModeHelpers.ps1` (`Invoke-AgentTool`), `Format-AgentHarnessCodeModeResult.ps1` (`tool_calls` only when > 0, so Phase 01 envelopes are unchanged), `Get-AgentHarnessCodeModeTools.ps1` (description, `CodeModeTool` marker), `Public/Invoke-AgentHarness.ps1` (`$ctx.CodeModeToolTable` only when On; help), `Docs/Invoke-AgentHarness.md`, `Docs/CodeMode/README.md`, this file.

API: runspace helper `Invoke-AgentTool [-Name] <string> [[-Arguments] <hashtable>]` -> `{ok, tool, call_id, data, error:{code,message,retryable}, truncated[, media_omitted]}`.

Decisions:
- Registry: no new registry. The bridge resolves names in the same `$toolTable` object (built-ins, `-Tools`, and MCP tools added after construction) via `$ctx.CodeModeToolTable`. Names are matched case-sensitively, although the table itself is case-insensitive.
- Dispatch: the existing `Invoke-AgentHarnessToolCall` with a synthetic `codemode_<id>` call id. Its message is never added to the conversation, so there are no orphan provider tool messages. Tool scripts keep their own `Confirm-AgentHarnessAction`/YOLO, MCP redaction and `ERROR:` conventions. The per-result transport limit is max(65536, 4 x MaxToolOutputChars); the outer envelope applies the model-facing limit.
- Threading: the worker serializes arguments to JSON and enqueues a synchronized hashtable of plain data plus a `ManualResetEventSlim`, then signals an `AutoResetEvent`. The host waits on `WaitAny(completion, wake)` and drains the `ConcurrentQueue` on its own thread. Only strings cross the boundary; no scriptblocks are executed cross-runspace. Completion is under a `Monitor` lock with `Done`/`Abandoned` flags, which prevents double completion and rejects late responses. The worker waits in 100 ms slices, giving up at deadline+1s or on shutdown (`Closed`). Its `finally` marks the request abandoned even when the pipeline is stopped. At shutdown the host cancels queued requests without dispatching them.
- Validation: `Test-Json` against the tool's `Parameters` schema (nested types, required, `additionalProperties`). Nested mismatches can return `$false` without an error record, and both cases are treated as invalid. Uncompilable schemas (for example unresolved `$ref`) fall back to required/unknown-key checks rather than blocking MCP tools.
- Recursion policy: `codemode` (and any tool flagged `CodeModeTool`) returns `RECURSION_DENIED`. Child agents are structurally excluded, because sub-agents never receive CodeMode. `spawn_agent` remains callable with its own approval.
- Budget: 100 attempts per execution (fixed constant, matching the provisional config). Every bridge attempt counts, including denied, invalid, unknown and recursive ones. Argument types the helper rejects locally (non-hashtable or unserializable) never reach the host and are not counted.
- Approval guidance typed at a nested prompt sets `Redirected`. Remaining nested calls return `APPROVAL_DENIED`, and `$ctx.ApprovalFeedback` is preserved, so the existing outer loop injects the guidance after the single codemode result.
- Envelope mapping: an `ERROR:` result maps to `TOOL_FAILED`, unless it is `Denied:` (MCP) or begins with `the user denied`, which map to `APPROVAL_DENIED`. Content that is a JSON object or array is parsed into `data`; other content is a string. Nested multimodal media is not staged (`_PendingToolMedia` is restored), and `media_omitted: true` is returned with the placeholder text.

Acceptance mapping (`Tests/AgentHarness.CodeModeBridge.Tests.ps1`):
- Fake tool gets validated arguments and returns exact structured data. Three dependent calls happen in one execution, and the handlers run on the host thread.
- Unknown, case-mismatched, missing/extra/wrong-type/nested-wrong-type arguments, non-hashtable arguments and recursion are rejected with zero handler executions. Tool `ERROR:` results and exceptions map to `TOOL_FAILED`.
- The budget stops at 100 attempts, with a denied attempt counted.
- Nested approval prompts separately after outer approval; denial leaves no side-effect file. Guidance skips the remaining nested calls and reaches the outer loop.
- Nested media is omitted.
- In-flight nested call past the deadline: no deadlock, a later queued call is never dispatched, and no runspace leaks.
- Unit tests cover single completion, late-response rejection and shutdown cancellation. A worker throw after nested calls keeps partial results.
- End to end with the mocked provider and the fixture MCP server: `read_file`, two MCP `echo` calls (same server pid, sequential call counter), MCP `isError` -> `TOOL_FAILED`, and an MCP unsupported-content and structuredContent text all run through one outer call. The run makes exactly two provider requests, one tool message with the matching id, and one MCP `initialize`.
- Provider compatibility: nested calls never produce provider messages, and the outer result is the unchanged `codemode` tool message, so provider serialization is untouched. It was verified on the OpenAI-compatible mock path only.

Test results (local run, PowerShell 7.6.9):
- `Tests/Invoke-AgentHarness.Tests.ps1 -CodeModeOnly`: exit 0, 243 checks passed.
- `Tests/Invoke-ModuleIntegration.Tests.ps1`: exit 0, 21 checks. `Tests/Invoke-AgentHarness.Tests.ps1` (full): exit 0, 2454 checks. `Tests/Invoke-DecisionModel.Tests.ps1`: exit 0, 549 checks.
- `git diff --check`: clean.

Limitations:
- Nested calls are sequential (parallelism is Phase 05). Time spent at a nested approval prompt counts against the script deadline, and a nested tool that is already running on the host thread cannot be interrupted. The deadline is enforced before dispatch and after return, and the late response is discarded.
- Nested media cannot be returned to the model (`Write-AgentImage` is not implemented).
- Interactive tools (`ask_user`, `show_interactive_menu`) run on the host console like normal calls. They do not deadlock, but they block the script while waiting.
- JSON-looking text output is parsed into structured `data`. Use `$r.data | ConvertTo-Json` if the raw text is needed.
- `Test-Json` behavior on PowerShell 7.0 (NJsonSchema) was not tested; only 7.6.9 was.

## Phase 03 — Deferred discovery and exposure modes

Source audit: `Invoke-AgentHarness` owns the per-invocation tool table and MCP connection lifetime; `Get-AgentHarnessMcpTools` registers authorized exports with live connection bindings. `ConvertTo-AgentHarnessToolSpec` feeds the common provider turn code, while `Invoke-AgentHarnessToolCall` uses the table passed to it for dispatch. CodeMode's owner-thread queue is available for on-demand discovery without copying the registry into the runspace. `New-AgentHarnessMessages` rebuilds the system prompt on resume, and `Invoke-AgentHarnessCompaction` retains the system message. Existing settings are feature-specific CLI parameters and explicitly selected JSON paths; there is no general harness settings file. The module recursively loads private functions; no public export changes are needed. The workspace already had staged Phase 02 changes; no staging commands were used.

Implementation:
- `Resolve-AgentHarnessCodeMode` validates an explicitly named feature-specific config (`{"Mode":"Only"}`), resolved against `WorkingDirectory`; explicit CLI mode overrides the valid config, with `Off` the default. `Only` fails before provider or MCP work if shell, writes or built-ins are denied. `On` retains the previous omission behavior when raw execution is restricted.
- `Get-AgentHarnessCodeModeExposure` filters the existing live registry for provider schemas and direct dispatch. `Only` retains `codemode`, `ask_user`, `show_interactive_menu`, `stop_powershell`, `stop_agent` and `abort_file_write` only if the built-in entry exists. Guessed direct calls cannot use the host inventory. `Off` passes the registry through unchanged. Active CodeMode filters disabled/sensitive custom entries, closed MCP bindings and known connection secrets in MCP metadata.
- `Get-AgentHarnessCodeModeDiscovery` serves lexical search, bounded pagination and exact schemas through the same owner-thread request queue as `Invoke-AgentTool`. Search is case-normalized with ordinal name tie breaks. No tool handlers or connection objects enter the runspace. Discovery sees registry updates on the next request, shares the 100-request budget, and does not grant authorization or approval. The bridge rechecks live entries at execution.
- The shared system prompt advertises only implemented helpers and the available interaction/control exceptions. Continuations and skill-driven rebuilds reuse it; resume regenerates from current options and compaction retains it. Provider adapters and MCP connection lifecycle are unchanged.
- `-PassThru` reports last-request `ToolSchemaTokenEstimate` (compressed JSON length / 4, rounded up) separately from provider `PromptTokens`. Built-ins-only snapshot: Off 27 tools/~4,946 tokens; On 28/~5,300; Only 6/~1,615. No actual provider requests were used for the comparison.

Acceptance coverage: `Tests/AgentHarness.CodeModeDiscovery.Tests.ps1` covers mode exposure/config validation, policy conflicts, authorization at discovery and dispatch, search and paging, exact tool/schema lookup, live registry changes, metadata redaction policy, synthetic MCP selection and reuse, provider payload deferral, resume/compaction, and token reporting. Existing CodeMode tests cover approval, runspace lifecycle and bridge errors.

Verification (PowerShell 7.6.9): `Tests/Invoke-AgentHarness.Tests.ps1 -CodeModeOnly`: 273 checks; `Tests/Invoke-ModuleIntegration.Tests.ps1`: 21 checks; `Tests/Invoke-DecisionModel.Tests.ps1`: 552 checks. The full `Tests/Invoke-AgentHarness.Tests.ps1` run passed 2,484 checks with a 900-second deadline; the initial 360-second run timed out late in the suite. `git diff --check` and `git diff --cached --check` passed. The compact-resume fixture intentionally sends best-effort under a very small budget and emits the existing compaction warnings. Providers were mocked; PowerShell 7.0 and live providers were not tested.

Limitations: FullLanguage is not a sandbox. Paging is over the live registry, so offsets may shift across changes. The harness still registers MCP tools at connect time; Phase 03 does not add live MCP list-change subscriptions or reconnect logic. Discovery cannot identify arbitrary secrets mislabeled in custom or server metadata; never embed them there. Token counts are estimates, and historical context can contain already retrieved tool metadata. No later-phase helpers or new runtime dependencies were added.

## Phase 04 — Session state and typed decisions

Audit (base `ac5a417`): `Public/Invoke-AgentHarness.ps1` owns the invocation context, creates a new `ContextSessionId` on each start and records `ParentContextSessionId` on resume. `Read-AgentHarnessContext` validates the saved envelope; `New-AgentHarnessContext` builds raw, pruned, summary and recovery snapshots and `Write-AgentHarnessContext` flushes a temporary file and atomically replaces the destination. No shared live session database exists. `New-AgentHarnessDecisionState` registers opt-in tool packages with fixed active profiles and host handlers. The `questions` handler already uses the provider registry, `Invoke-DecisionModel`, the OpenRouter/OpenAI Decisions/Systemone adapters and response validators. Direct decision tools previously returned usage but did not add it to chat totals.

Implementation decisions:
- `Invoke-AgentHarnessCodeModeState.ps1` adds a session-owned committed store, private per-script transaction, read-your-writes, defensive JSON copies, revision-checked commit, and versioned export/import. `ConvertTo-AgentHarnessCodeModeStateJson.ps1` validates an explicit type set, depth, cycles and Unicode, and serializes with ordinal object keys. Fixed quotas: 256 keys, 128 ASCII characters per key, 64 KiB per value, 1 MiB total (UTF-8 keys + JSON bytes). Invalid changes keep the prior value. Only the owner thread holds the transaction; helper requests use the existing bridge and request budget.
- Successful bounded script results commit staged changes as one map swap. Failed scripts, timeouts, cancellation, guidance and nonterminating PowerShell errors while mutating state do not commit. Conflicting in-flight updates return `STATE_CONFLICT` and are not retried. External effects and billed requests are not rolled back. Successful context saves atomically include the committed map outside `messages`; summaries do not implicitly transmit it. A resume forks by value. No new files are written solely for state; Off preserves inherited state in subsequent exports but exposes no state helpers.
- `Invoke-AgentHarnessCodeModeDecision.ps1` selects only an exact, authorized built-in `questions` tool and its configured active profile. Helper/prompt exposure requires a configured credential. It shares schema validation, profile options, prepared payload/response validation, auth and transport with the existing service. After validating and building the request it prompts separately with the destination and submitted evidence (including attachment paths); YOLO retains its normal behavior. Nested `Invoke-AgentTool` to the same question tool cannot bypass this gate. No implicit context, raw provider responses, model overrides or fallback. Existing direct tools and screen/custom handlers retain their policies.
- `Invoke-DecisionModelPreparedRequest.ps1` centralizes submission and result normalization without a public API change. Bounded transport caps connection/read timeouts (read timeout where available) and normal retry delays by remaining script time. CodeMode normalizes errors and records one `CodeModeDecisionUsage` entry per valid reply, even when the script later fails; no double-counting in chat token totals. The usage record is available via `-PassThru`, not persisted in the context store.

Acceptance coverage:
- `Tests/AgentHarness.CodeModeState.Tests.ps1`: fresh runspaces, read/save/remove, null/missing and array distinctions, defensive copies, deterministic ordering, key/value/total UTF-8 quotas, invalid input and cycles, rollback (throw, nonterminating error, oversized result and timeout), external effects retained, and simulated interleaved commits.
- `Tests/AgentHarness.CodeModeStateContext.Tests.ps1`: raw/pruned/summary export, resume, session and sibling isolation, Off/absence, no automatic payload injection, corrupt snapshots, and synthetic replacement failure after the temporary write leaves the old file intact.
- `Tests/AgentHarness.CodeModeDecision.Tests.ps1`: mocked transport for all three protocols and question types, attachment and approval data, exact routing and usage, malformed/unavailable/failed/timed-out requests, revoked policy, nested budget, denial/redirection, and conditional exposure.

Verification on PowerShell 7.6.9 (all exit 0):
- `pwsh -NoProfile -File Tests/Invoke-AgentHarness.Tests.ps1 -CodeModeOnly`: 371 checks.
- `pwsh -NoProfile -File Tests/Invoke-AgentHarness.Tests.ps1`: 2,582 checks.
- `pwsh -NoProfile -File Tests/Invoke-ModuleIntegration.Tests.ps1`: 21 checks.
- `pwsh -NoProfile -File Tests/Invoke-DecisionModel.Tests.ps1`: 556 checks.
- Focused `-PythonOnly`: 268 checks. Python followed by CodeMode in the same fixture passed 444 checks. The documented classify/filter script saved the expected match in a mocked run. PowerShell parsing, CRLF formatting, and staged/unstaged `git diff --check` passed.

An earlier full run mixed an old module copy and a revised test; the next run found the Python fixture leaking its `Get-Command` mock. `Tests/AgentHarness.Python.Tests.ps1` and the CodeMode decision test now remove their scoped mocks correctly. The final full harness run passed, with expected warnings from synthetic compaction and recovery fixtures. No live providers or real credentials used.

Limits: PowerShell 7.0 itself was not exercised. The synchronous HTTP transport and approval UI can still return after the script deadline; a late response is not delivered and already-sent work cannot be canceled reliably. Context exports are plaintext; do not store secrets. Different resume branches have independent state, but users explicitly overwriting the same export path retain the existing replace behavior. Compaction archives are not snapshots. No Phase 05 parallelism or generalized cancellation added.
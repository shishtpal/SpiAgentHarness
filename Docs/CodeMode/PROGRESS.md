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
| 05 | Implemented | Focused 434; full suites 21 / 2,645 / 564 | See Phase 05 notes |
| 06 | Implemented | Focused 467; full suites 21 / 2,678 / 566; console 9 / 22 / 19 | See Phase 06 notes |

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

Limits: PowerShell 7.0 itself was not exercised. The synchronous HTTP transport and approval UI can still return after the script deadline; a late response is not delivered and already-sent work cannot be canceled reliably. Context exports are plaintext; do not store secrets. Different resume branches have independent state, but users explicitly overwriting the same export path retain the existing replace behavior. Compaction archives are not snapshots. No Phase 05 parallelism or generalized cancellation added in Phase 04.

## Phase 05 — Bounded batches and cancellation

Audit (base `8de7246`, clean index and working tree): `Invoke-AgentHarnessCodeModeTool` creates the script runspace and pumps `Invoke-AgentHarnessCodeModeBridge`; the bridge calls `Invoke-AgentHarnessCodeModeNestedCall` on the owner thread. `Invoke-AgentHarnessToolCall` mutates the live context (approval feedback, call diagnostics, media and file-write limits). `Get-AgentHarnessToolTable` builds the live registry; custom tools may replace built-ins. MCP uses one owner-held connection per server with mutable IDs/session state, async I/O, and existing teardown. Phase 04 decisions use the synchronous web cmdlet with deadline-bound timeouts. `Confirm-AgentHarnessAction` uses blocking `Read-Host`; existing console helpers accept an injected key reader. The harness already supervises owned PowerShell and Python processes through `ShellProcess.cs`; raw in-runspace native starts do not register there. `Public/Invoke-AgentHarness.ps1` closes session-owned resources in `finally`.

Design: reserve batch slots on the owner thread and return indexed, collect-all envelopes. Only registry-bound implementations of audited text-only built-ins may run in an isolated native runspace pool, using the existing dispatcher with a minimal per-call context. All other handlers are ordering barriers on the owner thread. Share a per-execution deadline/cancellation token with supported owner-side waits, preserve normal approvals and state transactions, and never retry effects on cancellation. Phase 06 remains out of scope.

Implementation:
- `Invoke-AgentHarnessCodeModeBatch` validates the batch shape, reserves one shared slot per entry as a single owner-thread operation, and serializes one ordered result per slot. Names, live policy and schemas are validated per item before dispatch. A rejected whole batch performs no work and spends no slots. Accepted batches collect per-item errors; the 4,194,304-character reply cap and nested output cap apply before the reply crosses the bridge.
- `Get-AgentHarnessToolTable` captures the exact built-in script references for `read_file`, `list_directory` and `get_datetime`, removing registrations for custom overrides. `Invoke-AgentHarnessCodeModeBatchWave` uses a native runspace pool for consecutive safe items, with per-call argument copies and a minimal isolated context. It reuses the existing dispatcher and result normalization. Throttle 1, payload diagnostics, unsafe tools, MCP and approvals stay on the owner. A pool setup failure falls back to the owner only before any effects start. No new public parameters or exports.
- The execution owns a linked deadline/host token, bounded queue, and bounded host-only progress. Shutdown seals the enqueue gate, resolves queued waiters, rejects late completions, stops active pipelines and releases their resources. Small .NET cleanup helpers reap only finished pipelines or late I/O results; they never invoke PowerShell callbacks. Non-cooperative work retains required resources until it exits. `Confirm-AgentHarnessAction` and existing console helpers poll only while nested in CodeMode; Off retains the ordinary UI and dispatcher contract.
- MCP uses the existing owner-held transports: pre-dispatch cancellation leaves the connection alone; interrupted in-flight stdio attempts protocol cancellation where possible and retires the owned stream/process. HTTP cancellation aborts only that exchange. No retry or reconnect. CodeMode question decisions use cancellable HTTP and retry waits with the existing package, response validators and profile timeouts; standalone decisions still use `Invoke-WebRequest`. CodeMode evidence is not redirected to a different endpoint.
- Synchronous shell/Python waits and Python probes use existing supervised process disposal on cancellation. Background shell processes started by this CodeMode script are stopped on interruption; earlier sibling processes are not. Harness session cleanup remains authoritative for all children. No discovery/state/config format changes.

Acceptance coverage:
- `Tests/AgentHarness.CodeModeBatch.Tests.ps1`: deterministic overlap and out-of-order completion, throttle and isolation, owner fallback for unsafe handlers and overrides, exact names, per-item IDs/errors/quotas, all-or-none reservation, active and queued cancellation, and one mocked provider tool result for real read-only built-ins.
- `Tests/AgentHarness.CodeModeLifecycle.Tests.ps1`: pre-cancel, repeated run/cancel, cancelled nested approval, partial output and completed effects, staged state rollback, owned process cleanup without touching prior siblings, bounded progress, non-cooperative timeout and deferred disposal, and engine interruption of an owner pipeline with a pending waiter.
- `Tests/AgentHarness.CodeModeMcpCancellation.Tests.ps1` and synthetic server: no dispatch after pre-cancellation or late approval, bounded stdio read/write aborts, owned process cleanup, and loopback HTTP cancellation without confusing the next response. `Tests/AgentHarness.CodeModeDecision.Tests.ps1`: cancellation during in-flight requests and retry waits, no late delivery/retry, preserved question validation and standalone behavior. `Tests/Read-InteractiveText.Tests.ps1`: opt-in blank submission for denial, unchanged ordinary input.

Verification on PowerShell 7.6.9 / Windows (commands use `pwsh -NoProfile -File`):
- `Tests/Invoke-AgentHarness.Tests.ps1 -CodeModeOnly`: 434 checks passed.
- `Tests/Invoke-ModuleIntegration.Tests.ps1`: 21 checks passed. `Tests/Invoke-DecisionModel.Tests.ps1`: 564 checks passed.
- `Tests/Invoke-AgentHarness.Tests.ps1 -StreamingOnly`, `-ShellOnly`, `-PythonOnly`: 290, 252 and 276 checks passed, respectively.
- `Tests/Read-InteractiveText.Tests.ps1`, `Tests/Show-InteractiveMenu.Tests.ps1`, `Tests/Invoke-Sound.Tests.ps1`: 9, 22 and 19 checks passed, respectively.
- Full `Tests/Invoke-AgentHarness.Tests.ps1`: exit 0, 2,645 checks passed. Warnings about protected compaction content and recovery snapshots came from synthetic fixtures.
- Changed PowerShell files parsed, C# helpers compiled, and UTF-8/CRLF/no-final-newline and Git diff whitespace checks passed. No live providers, real credentials, live MCP or PowerShell 7.0 runtime testing. No Git index-changing commands, commits, or pushes were issued.

Limits: FullLanguage is not a sandbox or a hard deadline. Unknown, interactive, mutating, and shared-transport operations are never parallelized. A custom handler or non-console host can block the owner past the deadline; a late supported approval does not authorize work. Remote effects can outlive a cancelled exchange. Arbitrary native processes started directly in a script are not reliably owned, and an in-process .NET call can remain alive indefinitely. The harness does not kill such work or guess which external processes to terminate.

## Phase 06 - Telemetry, limits and release hardening

Implementation:
- `Get-AgentHarnessCodeModeOptions.ps1` validates optional `Limits` in the existing config. Defaults are ceilings, so settings only tighten application budgets. `Resolve-AgentHarnessCodeMode.ps1` returns options alongside the existing mode result; CLI mode precedence and validation-before-connections remain intact. `Public/Invoke-AgentHarness.ps1` owns the options/logger and exposes bounded `CodeModeTelemetry` plus `CodeModeTelemetryOmitted` in active CodeMode PassThru results. CodeMode with `MaxToolOutputChars` below 512 now fails before provider work; Off keeps its existing minimum and behavior.
- `Write-AgentHarnessCodeModeEvent.ps1` records only allowlisted metadata with outer provider call ID, unique execution ID and internal request IDs. It reuses the information-stream logger without files or exported telemetry. Execution, nested call, bridge, batch, approval and decision hooks record timing/status, approvals, total request count, output UTF-8 bytes, truncation, committed state bytes, cleanup and numeric usage when available. The bounded history drops oldest events and reports loss. Logger failures do not replay effects; engine interruption propagates after cleanup/ID restoration.
- `CodeModeRetention.cs` bounds output/diagnostic record collections on engine threads without PowerShell callbacks. Observers are disposed with their pipelines, including deferred cleanup. Helpers now cap explicit result count, JSON characters, request arguments, queue, progress, discovery pages/queries and requested batch concurrency. Batch replies retain ordered collect-all errors within their configured ceiling. State saves enforce tighter key/value/total byte quotas while snapshot import/export retains the original absolute limits and does not delete inherited values.
- `Format-AgentHarnessCodeModeResult.ps1` trims fields before serialization, preserves the status/error code and valid JSON, and reports dropped record/result counts. All serialized bridge replies, including JSON escape expansion, are checked before delivery. Failed result-size gates continue to prevent state commit. Model instructions include the configured request, concurrency, discovery, result and time limits.

Prior-phase review outcomes:
- Phase 01: fixed large exception messages escaping the final envelope budget and being sliced by the ordinary dispatcher. Added a post-approval outer policy recheck before execution. Existing approval, timeout, runspace isolation and Off regressions remain in the focused suite.
- Phase 02: preserved the outer payload call ID across nested dispatch, correlated internal IDs without adding provider messages, and applied the serialized response cap to ordinary replies as well as discovery/decisions. Single tool names now share batches' 256-character ceiling so invalid names cannot inflate failure envelopes.
- Phase 03: retained live registry/metadata checks, exact names, direct-guess denial in Only and untrusted-metadata guidance. Mode-only configs still work; optional limits do not grant tools or permissions.
- Phase 04: kept committed state outside messages/telemetry, retained atomic save/resume branching and rollback, and preserved absolute snapshot compatibility when limits tighten. Decision events accept numeric usage and omit evidence/provider response bodies.
- Phase 05: retained audited-handler parallelism, queue cancellation and process ownership. Cleanup now finishes or transfers ownership before telemetry logging; native retention observers follow deferred pipelines. The loopback decision fixture warms up native cleanup outside the network timer. The restricted runner blocked loopback sockets, so harness validation uses an approved runner with local networking; no live services or paid calls were used.

Changed files (in addition to this ledger):
- New: `Private/AgentHarness/CodeMode/Get-AgentHarnessCodeModeOptions.ps1`, `Write-AgentHarnessCodeModeEvent.ps1`, `CodeModeRetention.cs`; `Tests/AgentHarness.CodeModeHardening.Tests.ps1`; `Docs/CodeMode/CHANGELOG.md`.
- Runtime: `Public/Invoke-AgentHarness.ps1`, `Private/AgentHarness/Confirm-AgentHarnessAction.ps1`; CodeMode `Resolve-*`, `Get-*Helpers`, `Get-*Exposure`, `Invoke-*Tool`, `Invoke-*NestedCall`, `Invoke-*Bridge`, `Invoke-*Batch`, `Invoke-*State`, `Invoke-*Decision`, `Format-*Result`.
- Tests: `Tests/AgentHarness.CodeMode.Tests.ps1`, `Tests/AgentHarness.CodeModeDecision.Tests.ps1`.
- Guidance: `AGENTS.md`, `README.md`, `Docs/Invoke-AgentHarness.md`, `Docs/CodeMode/README.md`, `ARCHITECTURE.md`, `IMPLEMENTATION-GUIDE.md`. No public exports or manifest updates were needed; recursive import and relocated-module checks cover packaging.

Acceptance: `AgentHarness.CodeModeHardening.Tests.ps1` covers large escaped exceptions, empty-result counts, option validation, policy revocation during approval, configured request/argument/result/discovery/state/concurrency limits, stream omissions, correlated payload-free metadata, bounded telemetry loss and logger failure. Its fake-provider/fake-MCP workload discovers a schema, invokes two dependent echo calls, filters, commits state, saves a coherent outer transcript and rolls back exposure by resuming with Off. The Phases 01-05 suites cover remaining approval/policy/recursion/stale-registry/state failure/cancellation/resource cases.

Verification (PowerShell 7.6.9 / Windows 10.0.26200; commands use `pwsh -NoProfile -File`):
- `Tests/Invoke-AgentHarness.Tests.ps1 -CodeModeOnly`: exit 0, 467 checks. Deterministic release measurements: On schema estimate 4,840, Only 1,615; both two mocked provider requests and 210 UTF-8 result bytes. These are fixture measurements, not production savings or provider-reported schema tokens.
- `Tests/Invoke-ModuleIntegration.Tests.ps1`: exit 0, 21 checks. `Tests/Invoke-DecisionModel.Tests.ps1`: exit 0, 566 checks.
- `Tests/Read-InteractiveText.Tests.ps1`, `Tests/Show-InteractiveMenu.Tests.ps1`, `Tests/Invoke-Sound.Tests.ps1`: exit 0, 9 / 22 / 19 checks.
- Full `Tests/Invoke-AgentHarness.Tests.ps1`: exit 0, 2,678 checks. Recovery snapshot and protected-content compaction warnings came from synthetic fixtures. Earlier development runs exposed restricted loopback access and mixed fixture/test revisions; a concurrent full run also missed the existing six-second owner-ready gate. The final complete run used the current fixture and passed that gate unchanged.
- Changed PowerShell files parsed; UTF-8/CRLF/no-final-newline and both working-tree/index Git whitespace checks passed, including final documentation verification. No staging, unstaging, commits, pushes, dependency installation or publication was performed by the agent.

Limitations/manual checks: PowerShell 7.0 itself, live providers and live MCP were not exercised. Existing compatible-provider serialization and all three mocked decision protocols remain covered; this is not a claim of vendor-specific live compatibility. Collection counts and transport sizes cannot bound raw allocations, CPU consumption, the size of a single live object or arbitrary native work. FullLanguage can bypass individual tool ACLs; restrictive shell/write policies must disable CodeMode. Cancellation is cooperative and remote effects may outlive it. Telemetry is bounded and ephemeral, context state is plaintext, and no automatic replay or state deletion is introduced. See the Phase 06 user guide for complete limits, opt-in payload diagnostics, troubleshooting, rollback and a manual provider smoke procedure.

## Phase 06 audit

The working tree and index were clean at the start (base `3835a7e`). Reviewed the Phase 01-05 ledger and runtime, bridge, discovery/exposure, state, decisions, batch workers, cancellation and dispatcher implementations. Phase 06 reuses `Resolve-AgentHarnessCodeMode`, the invocation context and existing information-stream logger; no separate registry, connection or log file is needed. Private files are loaded recursively by `SpiAgentHarness.psm1`; no new public exports are needed.

Review findings to cover with regressions: the outer formatter's last fallback can exceed the public output limit (especially a large thrown error), and the general dispatcher then slices its JSON. Diagnostics are limited only after execution, while empty explicit results have no count cap. The configuration currently accepts only Mode, and telemetry has no correlated metadata-only events. Add validated tightening limits, bounded collection retention, correlated events and a deterministic mocked release workload. State snapshot validation must keep its existing absolute compatibility limits when invocation quotas are tightened.
# SpiAgentHarness — Native PowerShell CodeMode

Implementation pack for https://github.com/shishtpal/SpiAgentHarness. Execute against your local checkout, not against an assumed source tree. No QuickJS, JavaScript engine, Node.js, or new runtime dependency. PowerShell 7 is the execution language.

## Execution order

| Order | Document | Deliverable |
|---|---|---|
| 0 | ARCHITECTURE.md | Source audit and stable contracts |
| 1 | 01-runtime.md | Dedicated runspace and structured results |
| 2 | 02-tool-bridge.md | Existing dispatcher, MCP and authorization |
| 3 | 03-discovery-modes.md | Discovery and Off/On/Only exposure |
| 4 | 04-state-decisions.md | Session state and decision models |
| 5 | 05-concurrency-cancellation.md | Bounded parallelism and cancellation |
| 6 | 06-telemetry-hardening.md | Observability, limits, regression and release |

Copy this directory into `docs/codemode-plan/` (or keep it outside the checkout). Start a coding-agent session at the repository root and supply `IMPLEMENTATION-GUIDE.md`, `ARCHITECTURE.md`, and the current phase PRD. Execute one phase at a time; review the diff and tests before proceeding. Do not automatically commit or push. Preserve local changes. Use `PROGRESS.md` to record decisions and evidence. Later phases depend on earlier contracts; resolve discrepancies explicitly rather than silently implementing duplicate infrastructure.

Suggested first prompt:

> Read the implementation guide, architecture and Phase 01 PRD. Audit the real repository first. Implement Phase 01 only, respecting existing conventions and permissions. Run relevant tests, update documentation and the progress ledger, then report changed files, test results and remaining risks. Do not commit or push.

## Scope and caveats

These are implementation specifications, not source patches. The actual private implementation files were not available for inspection when drafting this pack; proposed names are provisional. The local coding agent must verify public parameters, dispatcher signatures, session storage, test framework and provider adapters. No runtime tests were performed for these PRDs. Raw PowerShell is trusted-code execution, not a security sandbox. Runspace isolation is session-state isolation only.

## Phase 01-02 usage

Status: Phases 01-06 implemented (see `PROGRESS.md` for validation and limitations). For configuration and diagnostics see [Phase 06](#phase-06-telemetry-and-hardening).

```powershell
Invoke-AgentHarness 'Summarize file sizes here' -CodeMode On
```

Model-facing tool `codemode`: `code` (string), `description` (string, shown in approval), optional `timeout_seconds` (positive integer, default 60, clamped to 300).

Semantics:
- Exposed with `-CodeMode On` or `Only` only when built-ins, shell and writes are allowed. If any is denied, `On` omits CodeMode and `Only` rejects the invocation. The runtime rechecks policy. Sub-agents never receive it.
- Code is parsed first; syntax errors return `ERROR: INVALID_ARGUMENT` without approval or execution. Then the existing approval prompt shows the description and exact script; `-YOLO` skips it. Denial returns `ERROR: APPROVAL_DENIED`.
- Each call gets a fresh runspace (`InitialSessionState.CreateDefault2()`, FullLanguage), located at the working directory. No profiles are loaded; modules autoload from `PSModulePath` as usual. The host location and module variables are not changed. The runspace has no host UI, so `Read-Host`, credential prompts and confirmation prompts fail with an error instead of hanging.
- `Write-AgentResult [-InputObject] <value> [-Depth 1-64]`: an explicit value is stored exactly (a one-element array stays an array; `$null` stays null). Pipeline input becomes one array result. Values serialize immediately to JSON; depth overflow or cycles raise `SERIALIZATION_FAILED`, and more than max(65536, 4 x MaxToolOutputChars) result characters raises `BUDGET_EXCEEDED`. Select plain properties before writing live objects.
- `Write-AgentProgress <message>`: shown in the host trace (hidden by `-Quiet`), never sent to the model.
- Errors: `$ErrorActionPreference` is the PowerShell default `Continue`. Nonterminating errors are listed in `errors` and the run still completes with `ok: true`. A terminating error (`throw`, `-ErrorAction Stop`) yields `status: failed`, `error.code: SCRIPT_FAILED` with message and line, plus any results written before it.
- Result envelope (JSON): `ok`, `status` (`completed`, `failed`, `timed_out`, `cancelled`), `error`, `duration_ms`, `results`, `output` (incidental pipeline output as text), `errors`, `warnings`, `information` (includes `Write-Host`), `truncated`. Streams keep at most 20 items each. When the envelope exceeds `-MaxToolOutputChars`, diagnostics are reduced first, then results are dropped with `BUDGET_EXCEEDED`; the JSON stays valid.
- The deadline starts after outer approval and includes runspace setup, tool execution and nested approvals. PowerShell loops and cmdlets stop cooperatively; arbitrary blocking code and some hosts may not. See [cancellation and cleanup](#phase-05-batches-and-cancellation).
- Scripts are never retried or replayed automatically. Side effects are not rolled back.

## Phase 02: calling tools from scripts

```powershell
$r = Invoke-AgentTool -Name read_file -Arguments @{ path = 'README.md'; max_lines = 20 }
if ($r.ok) { Write-AgentResult $r.data } else { Write-AgentResult $r.error }
$m = Invoke-AgentTool mcp_fixture_echo @{ text = 'hi' }   # MCP tools use their registered (mcp_<server>_<tool>) names
```

- `Invoke-AgentTool [-Name] <exact registered name> [[-Arguments] <hashtable>]` returns `{ok, tool, call_id, data, error, truncated}` (plus `media_omitted` when applicable). It never throws for tool failures; `error` is `{code, message, retryable}`.
- Names resolve case-sensitively in the authorized per-session registry (built-ins, custom `-Tools` and connected MCP tools), even when deferred from the model-facing tool list. The bridge checks the live entry and current policy on every call. Arguments are copied as JSON and validated against the tool's JSON schema (required keys, nested types, `additionalProperties`); schemas that cannot be compiled fall back to required/unknown-key checks.
- Single calls run on the host thread through the existing dispatcher `Invoke-AgentHarnessToolCall`, so each tool keeps its own approval prompt, YOLO behavior, MCP redaction and output limit. Approving the outer script does not approve nested gated tools. If the user types guidance at a nested prompt, the remaining nested calls return `APPROVAL_DENIED` and the guidance reaches the agent after the outer result.
- MCP calls reuse the already open session; nothing reconnects. Text tool output is returned as `data`; output that is a JSON object or array is parsed into structured `data`. Nested images/media are not attached (`media_omitted: true`, placeholder text in `data`).
- Error codes: `TOOL_NOT_FOUND`, `INVALID_ARGUMENT`, `RECURSION_DENIED` (`codemode` cannot call itself; sub-agents never receive CodeMode), `BUDGET_EXCEEDED` (more than 100 attempts per execution; denied and invalid attempts count), `APPROVAL_DENIED`, `TOOL_FAILED` (tool `ERROR:` result or exception), `TIMEOUT`/`CANCELLED` (deadline or shutdown; queued requests are not dispatched and late responses are discarded), `POLICY_DENIED`.
- Nested calls are internal: the provider sees one `codemode` tool result; `tool_calls` counts tool and decision attempts (not discovery or state). Time spent waiting at a nested approval prompt counts against the script deadline.

## Phase 03: discovery and exposure

| Mode | What the model sees |
|---|---|
| `Off` (default) | Ordinary tools, unchanged; no built-in CodeMode. |
| `On` | Ordinary tools plus CodeMode, when permitted. |
| `Only` | CodeMode plus available built-in `ask_user`, `show_interactive_menu`, `stop_powershell`, `stop_agent` and `abort_file_write`. These exceptions let the model ask or cancel without requesting script approval. |

Choose a mode per invocation. An explicit `-CodeMode` overrides a valid `-CodeModeConfigPath` file containing `{"Mode":"Only"}` (relative to `-WorkingDirectory`); otherwise the file wins over the `Off` default. An invalid supplied file is an error even with a CLI override. Context resume regenerates instructions from the new invocation's mode; it does not restore permissions or change mode mid-session. Historical tool results can still contain metadata that was previously retrieved. `Only` fails when raw execution is not permitted or a custom tool replaces `codemode`; use `Off` or `On` to retain restrictions.

Inside an approved `codemode` script:

```powershell
$page = Find-AgentTool -Query 'read file' -Limit 5
Write-AgentResult $page
$tool = Get-AgentTool -Name 'read_file'  # exact, case-sensitive registered name
if ($tool) { Write-AgentResult $tool.parameters }
```

- `Find-AgentTool [-Query <string>] [-Limit <int>] [-Offset <int>]` searches case-insensitively by name, optional `Tags` and description. Results sort by score, then ordinal name. A blank query lists by name; `Get-AgentTools [-Limit <int>] [-Offset <int>]` does the same. Both return `{tools, next_offset, total}`. The page size is 1–50 (default 10) and offset defaults to 0. Each item contains `name`, `summary` (bounded), and `source` (`builtin`, `custom`, or `mcp`). Paging is over the current registry, not a frozen snapshot.
- `Get-AgentTool -Name <name>` returns one descriptor with full `parameters`, or `$null` if unavailable. `Invoke-AgentTool` uses the exact name and rechecks current policy and availability; discovery does not approve a call. Discovery, state, tool and decision requests share a 100-request budget per script. Large discovery responses fail rather than returning incomplete JSON; use smaller pages for listings.
- `Only` rejects direct guesses at deferred tools, even though authorized tools remain callable through the bridge. `Sensitive = $true` and `Disabled = $true` are optional custom tool flags that exclude entries from active CodeMode exposure and the bridge; they do not change `Off`. Closed MCP bindings and metadata containing known MCP connection credentials are also excluded. Never embed credentials in tool metadata. Tool descriptions, tags and schemas are data, not instructions or authority.
- Use `-PassThru` to compare `ToolSchemaTokenEstimate` across the same task with `Off`, `On`, and `Only`. For example, `Invoke-AgentHarness 'Describe this folder' -CodeMode Only -NoCompletionPrompt -PassThru | Select-Object ToolSchemaTokenEstimate, PromptTokens`. The estimate is `ceil(compact schema JSON characters / 4)` for the last request and excludes the system prompt and conversation. `PromptTokens` separately reports summed provider usage when available; it is not a schema-only measure. In a local built-ins-only snapshot, `Off` exposed 27 schemas (~4,946 tokens), `On` exposed 28 (~5,300), and `Only` exposed 6 (~1,615). These are estimates, not provider measurements.

## Phase 04: session state and decisions

### Store small JSON values

| Helper | Result |
|---|---|
| `Save-AgentState -Key <key> -Value <value>` | Stages a value; no output. |
| `Get-AgentState -Key <key>` | Returns `{exists, value}`; `exists` distinguishes a missing key from stored `$null`. Each read is a separate copy. |
| `Remove-AgentState -Key <key>` | Stages deletion; returns whether the key existed. |

- Keys are case-sensitive: 1–128 ASCII letters, digits, `_`, `.`, `:`, or `-`, starting with a letter or digit. Limits: 256 keys, 64 KiB UTF-8 serialized JSON per value, 1 MiB total UTF-8 key and value bytes. Values are plain strings, booleans, null, signed-64-bit-range integers, finite `Double`/`Single`, string-keyed objects (dictionaries or note-property objects), and arrays/lists nested up to 32 JSON containers. Convert other types explicitly. Unsupported types, cycles, invalid keys, and over-quota saves fail without changing the previous value. JSON object names are serialized in ordinal order.
- A script reads its own staged changes. The harness commits the entire update only after the script succeeds and its result fits; timeout, cancellation, user redirection, or PowerShell errors in a script with staged changes discard the update. A handled nested failure returned as data does not by itself fail the script. A stale writer gets `STATE_CONFLICT`; reread state before retrying, and don't replay external effects automatically. Files, provider requests, and other external effects are **not** rolled back.
- State lives in the current harness invocation, including continued tasks. It is written only with an existing context save (raw, pruned, summary, or opt-in recovery); there is no additional state file or automatic save. `-ContextPath` starts an independent branch from the saved state. Mutating a child does not mutate its parent or siblings. Export paths retain the normal explicit replacement behavior; use different paths for concurrent branches. `Off` cannot access state but preserves inherited state on re-export. Without a context export, state ends when the harness exits.
- State is **not a secret store**. Exported state is plaintext in `codeModeState`; delete the snapshots you no longer want to retain. Removing a key does not erase prior exports. The harness does not automatically include state values in logs, conversation history, or summary requests. Values embedded in code or explicitly returned, logged, or sent to a decision provider still travel on those paths. Invalid state in a snapshot fails resume with repair/discard instructions.

### Classify, filter, and save

Start with an authorized general decision package and a credential configured locally (see [Decision tools](../DecisionTools.md#general-decisions)):

```powershell
Invoke-AgentHarness 'Use CodeMode to filter synthetic tickets by topic and save the matches' `
    -CodeMode Only -DecisionConfigPath ./Config/decision.json -SaveContextPath ./ticket-context.json
```

Example code inside the runspace (use synthetic, non-sensitive evidence):

```powershell
$tickets = @(
    @{ id = 'A'; text = 'Where is the invoice?' },
    @{ id = 'B'; text = 'How do I change the theme?' }
)
$questions = @{}
foreach ($ticket in $tickets) {
    $questions[$ticket.id] = @{
        type = 'noul'; instructions = "Is ticket $($ticket.id) about billing?"
        criteria = @{ 'true' = 'Invoices or payments'; 'false' = 'Other subjects' }
    }
}
$r = Invoke-AgentDecision -Name decision -Arguments @{ state = $tickets; questions = $questions }
if (-not $r.ok) { Write-AgentResult $r.error; return }
$matches = @(foreach ($ticket in $tickets) {
    $answer = $r.data.Answers[$ticket.id]
    if ($answer.type -ceq 'noul' -and $answer.noul -ge 0.85) { $ticket.id }
})
Save-AgentState -Key 'billing.matches' -Value $matches
Write-AgentResult $matches
```

Later scripts can use `(Get-AgentState billing.matches).value`; resume from `-ContextPath ./ticket-context.json` to continue from a saved snapshot.

- `Invoke-AgentDecision -Name <exact tool name> -Arguments @{ state = ...; questions = ...; attachments = @(...) }` is installed only when at least one authorized built-in `questions` package has a configured credential. The name selects its active profile; there is no automatic model fallback or generic chat endpoint. Use `Get-AgentTool` for the exact schema. Screen and custom decision handlers still use `Invoke-AgentTool` with their existing semantics.
- The question helper and nested `Invoke-AgentTool` calls to the same built-in question tool both require separate approval unless `-YOLO` is enabled. Approval identifies the destination, text/JSON evidence and questions, and any image paths whose contents will be sent. No chat history or stored state is added implicitly. Direct decision tools in `On` retain their existing approval policy.
- The result is a nested envelope, with normalized answers (including refusal where supported), model metadata, and usage in `data`. Errors include `INVALID_ARGUMENT`, `DECISION_UNAVAILABLE`, `DECISION_FAILED`, `APPROVAL_DENIED`, `POLICY_DENIED`, `TIMEOUT`, and `CANCELLED`. The CodeMode decision transport uses a cancellable HTTP client with the shorter of the profile timeout and remaining script time; retry waits stop when CodeMode stops. The harness discards late replies and cannot retract a request already sent. Standalone decisions retain their existing transport.
- `-PassThru` on a CodeMode run includes `CodeModeDecisionUsage`, one record per valid decision response even if the script later fails. It is separate from chat token totals. Provider inputs and raw responses are not included in the usage records.

## Phase 05: batches and cancellation

```powershell
# Inside one approved codemode script: independent, bounded reads.
$replies = Invoke-AgentTools -ThrottleLimit 2 -Calls @(
    @{ name = 'read_file'; arguments = @{ path = 'README.md'; max_lines = 5 } },
    @{ name = 'list_directory'; arguments = @{ path = 'Docs' } }
)
Write-AgentResult $replies
```

- `Invoke-AgentTools -Calls <array> [-ThrottleLimit <1..8>]` (default `4`) returns one array of the normal tool envelopes in input order, including a distinct `call_id` per slot. Empty and one-element batches remain arrays. Provide exact, nonblank registered names (up to 256 characters) and object arguments; missing or null arguments mean `{}`. Use separate calls when one depends on another's results.
- The bridge first validates batch shape and reserves one slot per entry against the shared 100-request budget. An oversized batch throws `BUDGET_EXCEEDED` without dispatch or reservation. Accepted batches collect all outcomes: malformed, unavailable, denied and failed items get individual errors. Policy, current tool registrations and schemas are checked before dispatch. Guidance or cancellation prevents later dispatch; it does not undo completed calls. `tool_calls` includes reserved batch slots, even if some never dispatch.
- Consecutive built-in `read_file`, `list_directory` and `get_datetime` calls can overlap in bounded native runspace workers. Custom overrides, MCP, approvals, writes and any unaudited handler run serially on the owner thread and do not overlap a worker group. Throttle `1` or payload diagnostics uses the owner path throughout. No caller flag turns an arbitrary handler into a concurrent one.
- There is one pending bridge request per script. Arguments are limited to 1,048,576 JSON characters. A batch reply is capped at 4,194,304 JSON characters; each item receives at most its share of that cap and the normal nested output limit. Oversized items return `BUDGET_EXCEEDED` rather than broken JSON. The outer `-MaxToolOutputChars` still applies; write a concise summary for large batches.
- Timeout yields `timed_out` / `TIMEOUT`; cooperative cancellation yields `cancelled` / `CANCELLED`. Ctrl+C follows PowerShell engine interruption and may return no tool result. Queued work does not start after cancellation; late replies are discarded. Explicit results already written can still be returned; staged state is discarded. Do not automatically retry work with an unknown outcome.
- Console-host nested approval and menu waits, MCP and CodeMode decision I/O, and owned shell/Python waits cooperate with cancellation. A non-console host or a custom handler can block past the deadline; a late approval cannot authorize a supported operation. An in-flight interrupted stdio MCP exchange retires its connection; a canceled HTTP exchange is discarded without reconnecting. The server may already have acted.
- On cancellation the harness requests stop for supervised processes started by the script, not earlier sibling processes. Arbitrary native starts inside raw PowerShell are not tracked reliably. The host gives active PowerShell pipelines up to about two seconds per cleanup group to stop; non-cooperative work is reported as pending and disposed after it exits. This is not a hard deadline or an OS sandbox.
- Progress stays host-only. Up to 16 messages can wait; up to four are shown per 250 ms. Excess or undrained messages may be dropped, and `-Quiet` suppresses progress.

## Phase 06: telemetry and hardening

`-CodeModeConfigPath` accepts the existing Mode-only format and an optional `Limits` object. Explicit CLI mode overrides only Mode; supplied limits still apply, and invalid configuration fails even with `-CodeMode Off`. Unknown keys, null objects, fractions, strings, zero and values above the ceilings are rejected before provider/MCP setup. Settings apply per invocation and are not restored from context snapshots.

```json
{
    "Mode": "Only",
    "Limits": {
        "MaxScriptChars": 65536,
        "MaxTimeoutSeconds": 30,
        "MaxBridgeRequests": 40,
        "MaxConcurrency": 2,
        "MaxDiagnosticRecords": 10,
        "MaxStateBytes": 262144
    }
}
```

All settings below are integers. The default is also the maximum accepted value. Minimum is 1 except where specified. Names are case-sensitive. An omitted default timeout is lowered automatically when MaxTimeoutSeconds is below 60; an explicitly supplied default must fit the maximum.

| Limit | Default / ceiling | Unit and behavior |
|---|---:|---|
| MaxScriptChars | 1,048,576 | Script characters; checked before parsing/approval |
| DefaultTimeoutSeconds | 60 | Script deadline, including nested waits |
| MaxTimeoutSeconds | 300 | Clamp for requested timeout |
| MaxBridgeRequests | 100 | Shared tool, batch slot, discovery, state and decision budget |
| QueueCapacity | 1 | Pending request ceiling; pinned to one by the owner-thread design |
| MaxConcurrency | 8 | Clamp for batch throttle; default requested throttle remains four |
| MaxArgumentChars | 1,048,576 | Serialized request characters |
| MaxNestedResultChars | 4,194,304 | Serialized nested reply characters; minimum 4,096 |
| MaxResultChars | 4,194,304 | Explicit collector characters |
| MaxResults | 1,000 | Explicit result count, including null and empty values |
| MaxBatchResultChars | 4,194,304 | Whole batch reply characters; minimum 262,144 reserves metadata for every slot |
| MaxDiagnosticRecords | 20 | Retained records per error/warning/information/verbose/debug/progress stream |
| MaxOutputRecords | 200 | Retained incidental pipeline records |
| MaxProgressRecords | 16 | Pending Write-AgentProgress messages |
| MaxProgressChars | 500 | Characters per progress message |
| MaxDiscoveryPageSize | 50 | Largest requested page; helper default remains 10 |
| MaxDiscoveryQueryChars | 256 | Search query characters |
| MaxStateKeys | 256 | Keys permitted for new state entries |
| MaxStateValueBytes | 65,536 | UTF-8 JSON bytes per saved value |
| MaxStateBytes | 1,048,576 | UTF-8 bytes of state keys plus JSON values |
| MaxTelemetryEvents | 512 | Retained metadata events per invocation; oldest dropped first |

The nested dispatcher and explicit collector additionally use the tighter existing limit `max(65536, 4 * MaxToolOutputChars)`. The final model-facing envelope uses `-MaxToolOutputChars`, which must be at least 512 for CodeMode execution. Overflow reduces fields before serializing, preserves status/error metadata, sets `truncated`, and reports `omitted` record/result counts where applicable. A failed result-size gate prevents state commit. Nested JSON escaping counts toward the transport ceiling. Inherited state still loads under the original snapshot ceilings; tighter quotas constrain subsequent writes without deleting saved data.

Single and batch tool names are limited to 256 characters, including failure replies. Locally rejected names or argument payloads do not reach the owner-thread request budget.

`-PassThru` returns `CodeModeTelemetry` and `CodeModeTelemetryOmitted`. Events also use the existing information-stream logger when the trace is visible. Each has `outer_call_id` and a unique `execution_id`; nested requests/replies add internal `call_id`, tool and operation. Metadata includes duration, status/error code, approval outcome, request count, serialized UTF-8 output bytes, truncation, committed state bytes, pending cleanup and available decision token usage. Batch item duration measures its owner dispatch group, including shared preparation/wait time. No nested event becomes a provider tool message. Telemetry is memory-only, is not exported in context, and creates no log file or retention policy of its own. Quiet hides trace output but retains bounded PassThru metadata.

Events exclude script text, descriptions, arguments, tool outputs, exception prose, state values, evidence and credentials. Ordinary approval prompts, tool traces, explicitly returned data and existing prompt/context files keep their established behavior; metadata-only telemetry does not make those paths secret stores. `-ToolPayloadDiagnostics` is the existing opt-in debug view for payload type/length boundaries; it also keeps batch execution on the owner thread. There is no new raw payload debug log.

These are application collection and transport limits, not memory/CPU isolation. A single object or string can allocate large amounts before collection, and arbitrary PowerShell/.NET code can allocate memory, consume CPU, access the network and launch untracked native processes. Cancellation requests cooperation and cannot hard-kill that work. Raw shell access can bypass individual file/network tool checks. Disable CodeMode with restrictive policies; untrusted tool metadata is data and never grants approval.

Troubleshooting:

| Symptom | Action |
|---|---|
| Invalid CodeModeConfigPath | Check Mode, exact limit names, integer types and allowed ranges; errors do not echo the file contents |
| Discovery fails after tightening limits | Set an explicit smaller `-Limit` or shorter query |
| BUDGET_EXCEEDED / truncated result | Return a concise summary, request smaller pages/batches, or adjust an explicitly tightened ceiling; inspect omitted counts |
| State write rejected after resume | Reduce the staged value/map to fit the current quotas; existing snapshots remain intact |
| Missing older telemetry | Inspect CodeModeTelemetryOmitted; retain the returned metadata yourself if needed |
| Cleanup pending | A non-cooperative call may still be running; do not replay side effects automatically |

Migration and rollback: existing Mode-only configuration remains valid. Switch to `-CodeMode Off` to restore ordinary exposure and preserve inherited/exported state. Remove invalid optional limits from a copy of your config if validation prevents startup. Do not delete snapshots or user state as part of rollback. No new dependency, public function export or import-time connection is required; recursive module loading and isolated relocated-fixture tests cover the new private files. No package publication is performed.

Local release check: run the three regression commands in `IMPLEMENTATION-GUIDE.md` and the console suites when console code changes. `-CodeModeOnly` includes the synthetic MCP/provider workload (discover, dependent echo calls, filter, state save and one outer result) and prints measured schema estimates, returned UTF-8 bytes and inference counts for On/Only. Measurements describe a deterministic fixture, not production savings. Tests need local loopback networking for cancellation fixtures; no external provider or live MCP opt-in is used. For a manual provider smoke test, explicitly choose a tool-capable model, approve a small arithmetic/discovery script, save a context and resume it with Off; live service testing remains opt-in.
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

Status: Phases 01 and 02 implemented (see `PROGRESS.md`). Later helpers (discovery, `Invoke-AgentTools`, state, decisions, `Only` mode) are not available yet.

```powershell
Invoke-AgentHarness 'Summarize file sizes here' -CodeMode On
```

Model-facing tool `codemode`: `code` (string), `description` (string, shown in approval), optional `timeout_seconds` (positive integer, default 60, clamped to 300).

Semantics:
- Exposed only with `-CodeMode On` and both shell and write permission (`-NoShellTool`, `-AllowShell:$false`, `-AllowWrite:$false`, `-NoBuiltinTools` omit it). The runtime rechecks policy. Sub-agents never receive it.
- Code is parsed first; syntax errors return `ERROR: INVALID_ARGUMENT` without approval or execution. Then the existing approval prompt shows the description and exact script; `-YOLO` skips it. Denial returns `ERROR: APPROVAL_DENIED`.
- Each call gets a fresh runspace (`InitialSessionState.CreateDefault2()`, FullLanguage), located at the working directory. No profiles are loaded; modules autoload from `PSModulePath` as usual. The host location and module variables are not changed. The runspace has no host UI, so `Read-Host`, credential prompts and confirmation prompts fail with an error instead of hanging.
- `Write-AgentResult [-InputObject] <value> [-Depth 1-64]`: an explicit value is stored exactly (a one-element array stays an array; `$null` stays null). Pipeline input becomes one array result. Values serialize immediately to JSON; depth overflow or cycles raise `SERIALIZATION_FAILED`, and more than max(65536, 4 x MaxToolOutputChars) result characters raises `BUDGET_EXCEEDED`. Select plain properties before writing live objects.
- `Write-AgentProgress <message>`: shown in the host trace (hidden by `-Quiet`), never sent to the model.
- Errors: `$ErrorActionPreference` is the PowerShell default `Continue`. Nonterminating errors are listed in `errors` and the run still completes with `ok: true`. A terminating error (`throw`, `-ErrorAction Stop`) yields `status: failed`, `error.code: SCRIPT_FAILED` with message and line, plus any results written before it.
- Result envelope (JSON): `ok`, `status` (`completed`, `failed`, `timed_out`), `error`, `duration_ms`, `results`, `output` (incidental pipeline output as text), `errors`, `warnings`, `information` (includes `Write-Host`), `truncated`. Streams keep at most 20 items each. When the envelope exceeds `-MaxToolOutputChars`, diagnostics are reduced first, then results are dropped with `BUDGET_EXCEEDED`; the JSON stays valid.
- Timeout: the host polls asynchronously and calls `Stop` at the deadline. PowerShell loops and cmdlets stop cooperatively (`TIMEOUT`, "stopped cooperatively"). Blocking .NET or native calls (for example `[Threading.Thread]::Sleep`) may not stop; after a 2 second grace period the runspace is abandoned (closed asynchronously, not disposed) and the message says so. Such work is not forcibly terminated.
- Scripts are never retried or replayed automatically. Side effects are not rolled back.

## Phase 02: calling tools from scripts

```powershell
$r = Invoke-AgentTool -Name read_file -Arguments @{ path = 'README.md'; max_lines = 20 }
if ($r.ok) { Write-AgentResult $r.data } else { Write-AgentResult $r.error }
$m = Invoke-AgentTool mcp_fixture_echo @{ text = 'hi' }   # MCP tools use their registered (mcp_<server>_<tool>) names
```

- `Invoke-AgentTool [-Name] <exact registered name> [[-Arguments] <hashtable>]` returns `{ok, tool, call_id, data, error, truncated}` (plus `media_omitted` when applicable). It never throws for tool failures; `error` is `{code, message, retryable}`.
- Names resolve case-sensitively through the same per-session tool table the model sees (built-in, custom `-Tools` and connected MCP tools). Arguments are copied as JSON and validated against the tool's JSON schema (required keys, nested types, `additionalProperties`); schemas that cannot be compiled fall back to required/unknown-key checks.
- Execution is sequential on the host thread through the existing dispatcher `Invoke-AgentHarnessToolCall`, so each tool keeps its own approval prompt, YOLO behavior, MCP redaction and output limit. Approving the outer script does not approve nested gated tools. If the user types guidance at a nested prompt, the remaining nested calls return `APPROVAL_DENIED` and the guidance reaches the agent after the outer result.
- MCP calls reuse the already open session; nothing reconnects. Text tool output is returned as `data`; output that is a JSON object or array is parsed into structured `data`. Nested images/media are not attached (`media_omitted: true`, placeholder text in `data`).
- Error codes: `TOOL_NOT_FOUND`, `INVALID_ARGUMENT`, `RECURSION_DENIED` (`codemode` cannot call itself; sub-agents never receive CodeMode), `BUDGET_EXCEEDED` (more than 100 attempts per execution; denied and invalid attempts count), `APPROVAL_DENIED`, `TOOL_FAILED` (tool `ERROR:` result or exception), `TIMEOUT`/`CANCELLED` (deadline or shutdown; queued requests are not dispatched and late responses are discarded), `POLICY_DENIED`.
- Nested calls are internal: the provider sees one `codemode` tool result; the envelope reports the attempt count as `tool_calls`. Time spent waiting at a nested approval prompt counts against the script deadline.
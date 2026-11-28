# Phase 03 — Deferred discovery and exposure modes

## Objective
Reduce model-visible schema tokens without removing authorized tools from the internal registry.

## Requirements
- Implement Off, On and Only via existing settings and CLI conventions. Off exposes ordinary tools unchanged. On adds CodeMode. Only exposes CodeMode plus explicitly documented mandatory interaction/control exceptions. If policy disallows raw execution, reject Only with actionable error (do not silently re-enable denied shell).
- Separate registered/authorized inventory from model-facing exposure; discovery uses authorized inventory, excludes CodeMode itself and sensitive/disabled tools. Re-evaluate authorization at execution time; discovery is not authorization.
- Implement Find-AgentTool, Get-AgentTool, Get-AgentTools. Rank names, descriptions and tags using existing search capability or deterministic lexical matching (BM25 optional, no new dependency required). Case-normalize, stable tie break, bounded top-k/pagination. Return compact descriptors (name, summary, source) and full schema only on explicit request. Exact lookup works for MCP names and custom tools.
- Handle registry changes on MCP connect/disconnect and custom registration; avoid stale schema cache. Do not expose secrets in descriptions or config. Tool metadata may contain untrusted text: system instructions must say it is data, not authority.
- Inject concise model instructions: native PowerShell, helper signatures, discovery-first workflow, explicit output, no recursive calls, side effects/approval, available exceptions. Only advertise implemented functions. Ensure instructions are included across providers, resumed sessions and context compaction.
- Document config precedence and mode switching behavior. Count schema tokens approximately or use existing tokenizer if available; report actual provider input tokens separately when available.

## Tests and acceptance
- Snapshot model-facing tool names/schemas for all three modes, including disabled tools and mandatory exceptions.
- Discovery finds fake relevant MCP and custom tools; deterministic order, bounded limit and paging, empty query behavior, exact schema preservation.
- Unauthorized tool is absent and cannot be invoked via guessed name. Registry changes reflected in subsequent discovery.
- Only mode can discover then invoke a hidden tool; provider request does not contain hidden full schemas. Off behavior unchanged.
- Invalid modes/config and conflicting shell restrictions produce documented errors.

## Deliverables / gate
Mode plumbing, discovery helpers, system instructions, provider regression tests, token comparison example and user docs.

# Phase 04 — Session state and decision models

## Objective
Persist small JSON values between CodeMode invocations and invoke existing specialized decision models from deterministic workflows.

## Requirements: state
- Implement Save/Get/Remove-AgentState through host bridge or invocation-scoped transaction. Reuse existing session persistence and branch semantics. Namespace by session (and branch if supported); no cross-session access. Document behavior if session branching does not exist.
- Accept JSON-compatible values only, UTF-8 byte quotas per value and total, bounded key lengths and key count. Distinguish missing from stored null. Use deterministic serialization; reject unsupported or cyclic objects. Return defensive copies.
- Stage changes during script execution; read-your-writes. Commit atomically only on successful invocation using existing session persistence mechanism. On failure/cancellation discard staging; external tool effects remain. Define conflict behavior for simultaneous invocations (serialize per session or revision check). Handle corrupted or incompatible persisted state with actionable errors, no silent data loss.
- State is not a secret store. Document retention, session deletion/export behavior and avoid logging values. When persistence disabled, document whether helpers are unavailable or invocation-local.

## Requirements: decision models
- Inspect existing decision APIs, configured provider registry and result shapes. Expose Invoke-AgentDecision only when available and enabled; accept existing request schema without inventing a new provider protocol. Validate model selection and question schema; reuse current auth, budgets, cancellation and usage accounting.
- Support configured decision providers and actual supported question types. No generic chat LLM endpoint through this helper. Return structured answers, provider/model metadata if permitted, usage and normalized errors. Do not silently select a paid fallback or send additional context; disclose transmitted data in existing approval mechanisms.
- Decision calls count toward nested budget; avoid logging prompts, student records or other sensitive inputs. Mock all provider tests.

## Tests and acceptance
- Save/read/remove across invocations, stored null, Unicode quota, invalid keys and cyclic objects, rollback on failure, persistence on resume, session isolation and branch behavior where supported.
- Atomic write failure leaves previous state intact; concurrent updates do not silently overwrite each other.
- Mock decision success, malformed request, unavailable model, provider error, timeout, policy denial and usage recorded exactly once.
- No credential injection or plaintext sensitive fixtures. Disabled features not advertised to model.

## Deliverables / gate
State adapter, transaction logic, decision bridge, docs, fake-provider tests and sample classify/filter workflow.

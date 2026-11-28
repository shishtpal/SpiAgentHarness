# Instructions for the implementing coding agent

1. Inspect `git status --short`, repository instructions, module manifest, public entry point, private functions, provider adapters, registry, MCP client, approval rules, session lifecycle, shell runner, decision service and tests. Never reset, stash, overwrite or delete unrelated user work. Record actual paths and symbols in PROGRESS.md before coding.
2. Reuse existing dispatcher, provider serialization, tool schemas, approval UI, logging, cancellation and configuration. Prefer small modular private functions. Do not introduce a competing registry or duplicate MCP connections. Adapt proposed API names only where necessary; document deviations.
3. Start each phase with failing tests where feasible. Use existing test framework (Pester if already present), mocks for tools/providers, and temporary directories. No real credentials, production MCP calls or paid AI calls in automated tests. Do not install dependencies without user permission. If tests cannot run, document exact command and reason; never claim success.
4. Keep default behavior Off and backward compatible. Development-only capability gates are allowed until all dependencies are ready. Do not advertise incomplete features. Check help, config precedence, session resume and provider compatibility.
5. At each phase gate: run focused tests and existing regression suite, inspect diff, update user documentation and PROGRESS.md, report test outcomes and known limitations. Stop if a safety-critical gate fails. No commits or pushes unless separately requested.
6. Add examples that actually match implementation. Update existing AGENTS.md only with concise relevant instructions, never replace its content. Keep docs in existing docs conventions.
7. Keep CodeMode telemetry metadata-only and bounded. New invocation limits must not widen permissions, silently remove inherited state or change snapshot compatibility ceilings. Include JSON-escaping/large-error overflow regressions and warm up native helpers outside timed network assertions.

## Definition of done for every phase

- Requirements mapped to tests or explicitly documented manual checks.
- No new secrets in output, logs, fixtures or configuration.
- Errors actionable; cancellation and cleanup not swallowed.
- Existing workflows work with CodeMode Off.
- Actual files, test commands, results and unresolved risks recorded.
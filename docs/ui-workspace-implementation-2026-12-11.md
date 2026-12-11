## UI/UX implementation baseline — 2026-12-11

- Source: `cpn565-stack/record-to-text@cc51ca8c53bfe756958e3938581600cc2459730f` (0.2.1, build 31).
- The implementation branch starts from the verified GitHub tree. The earlier design proposal is now recorded in `docs/ui-workspace-spec-2026-12-11.md`.
- The previous Codex transcript only establishes an HTML proposal; unpushed work on the original Mac is not accessible in this environment. No changes on that Mac have been overwritten.
- Implement UXR-01 through UXR-18 for stages A, B and C. The explicitly deferred reader/search/gcloud identity-refresh projects remain outside this change.
- Preserve macOS 14, manual start, single queue runner, credentials/privacy, recovery, output and persistence contracts.
- Validate with the existing macOS CI and targeted presentation/probe tests. Native accessibility and performance evidence must be reported separately from code/build results.

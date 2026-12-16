# Semantic remediation Phase 5 handoff

Updated 2026-10-03. **Remediation Phase 5 is complete.** Cast and Identity review repairs are committed locally at `3f30970`, following initial implementation `e64ca05`. Phases 6–8 remain open. This is the current semantic-import continuation record; older Run Phase 06 and stability documents describe earlier work.

The full architecture/checklist, original critique and focused follow-up are in `../brainstorms/nshkrdotcom/docs/20261002/fount_pipeline_architecture/`. Start with `PHASE_05_IMPLEMENTATION_STATUS.md`, `PHASE_05_FIX_VERIFICATION.md`, `GENUINE_SEMANTIC_PIPELINE_REMEDIATION_PLAN.md` and `NEXT_STEPS_IMPLEMENTATION_CHECKLIST.md`. The focused Codex follow-up found no remaining Phase 5 blockers and confirmed all six initial findings closed.

## Implemented behavior

- Cast preserves one provisional entity per accepted occurrence. Similarity, role labels, numbers and co-occurrence only propose identity questions; accepted compatible model decisions authorize grouping.
- Identity remaps entity references without rewriting occurrence IDs. A merged character retains the IDs of every distinct source occurrence.
- Temporal relationships retain canonical endpoint IDs, including equal labels, and cannot collapse through transitive identity edges. Their direction stays explicitly unresolved because the current model question does not establish direction; coverage remains incomplete.
- Contradictory accepted sameness/relationship answers retain both decisions, report conflicts and prevent direct or indirect merging. Deterministic graph conflicts preserve the affected provisional component.
- `coverage.identity` retains exact total, selected, assessed, resolved, unresolved and deferred counts, explicit deferral reason, and a reproducible versioned inventory. At most 32 deferred IDs are retained as labeled examples. `Fount.Intelligence.Pipelines.Identity.deferred_pair_ids/1` lazily reconstructs every deferred ID from the inventory, including after SQL persistence.
- Observe requests bind to a selected screenplay/revision and validate exact element evidence. Missing source binding is an error. Identity and PrintedText requests use their actual candidate/evidence shapes; normalized CRLF spans and span structs are supported.
- Jaro-Winkler uses its prefix bonus for candidate discovery; it supplies no identity authority.

## Verified repair checkpoint

The final source changes passed root/workspace formatting, workspace compilation with warnings as errors, all 639 workspace checks, architecture with zero violations, strict Credo and Dialyzer with zero errors. Counts: Fount 88, Observe 66, Intelligence 299, Workshop 89, Run 24, Web 73. The eight targeted regressions run production parsing/gating/assembly/validation, with only external answers supplied offline. Real PostgreSQL sandbox round-trip verifies all 45 pair obligations, 44 deferred, survive in both stored coverage and result. Tests rolled back their database work.

Logs are `/tmp/fount-phase5-final-{root-format,format,compile,test,architecture,credo,dialyzer}.log`. Required phase commands from the workspace root are:

```bash
mix format --check-formatted
mix blitz.workspace format --check-formatted
mix blitz.workspace compile --warnings-as-errors
mix test
mix fount.architecture
mix blitz.workspace credo --strict
mix blitz.workspace dialyzer
```

These are implementation checks, not independent model accuracy or full product acceptance. The private-script benchmarks are offline mechanics checks and explicitly partial. No live screenplay model calls, database reset, server restart or remote push occurred in this continuation.

## Development launch correction

The normal `scripts/dev.sh` launch now uses System One (`SYSTEM_ONE_MODEL` defaults to `jev-latest`) and locally authenticated Codex assessment. It checks authentication and required credentials before setup instead of forcing Sandbox while claiming Codex is enabled. Import preview selects assessment by default and honors a saved opt-out. Explicit offline mode remains `FOUNT_OBSERVE_MODE=sandbox ./scripts/dev.sh --semantic-assessment disabled`; bare Mix/test defaults are unchanged.

The launcher probes actual loopback socket availability, advances to the next available port, checks again after compilation, and prints the selected URL. It never kills a listener automatically. The stale Fount listener on port 4000 (PID 606133, started October 2) was explicitly stopped at the owner’s request. Verification: 16 launcher checks (including a real occupied socket), all 75 host tests (including actual upload preview and persisted opt-out), formatting, shell syntax and diff checks passed. The corrected real-provider development launch served `/login` with HTTP 200; that smoke server was then stopped, leaving port 4000 free. No live screenplay assessment was dispatched.

## Live import failure and presentation repair — 2026-10-03

**Final verified outcome:** both developer imports completed all durable stages and persisted immutable partial assessments. `just-the-engineer` Run `3eb53578-bde3-4ede-8e75-c8107a62861f` completed 180 provider requests, persisted 495 entities and rendered 462 Cast suggestion cards. `imported-screenplay` Run `3ad8a381-b957-4385-bd8d-4bbcfd7e7ea0` completed 190 provider requests, persisted 498 entities and rendered 431 cards. All requests succeeded; both Runs are `completed_nonmutating`. Real authenticated browser verification observed `Partial suggestions`, nonzero Cast cards, HTTP-200 review exports, and the correct latest Run IDs. PostgreSQL confirms both source revisions and source hashes match the earlier attempts. Fount is serving on `http://127.0.0.1:4000`; verify the live listener before relying on that operational fact.

Coverage remains partial across Cast, PrintedText and identity, with 1599/1531 unresolved records respectively; Locations is complete. Budget and proposal limits remain bounded. Card counts are source-bound suggestions, not independent semantic accuracy certification or proof of distinct people. Phases 6–8 remain open. The chronological notes below document intermediate failures and are superseded by this final outcome.

The first real imports of `just-the-engineer` and `imported-screenplay` exposed three execution defects: dense Cast packs exceeded Observe's combined 100,000-byte semantic input/measurement specification cap; targeted completion validation rejected the schema-supported `delivery: unknown`; and durable PrintedText dispatch tried to JSON-encode native source-span structs. Cast now uses provider-free Observe preflight to recursively split oversized packs while preserving candidates and evidence. Completion validation accepts unknown delivery, and dispatch uses Core's recursive plain representation for lossless span serialization. Regressions reproduce each boundary failure with actual parsed sources; no private screenplay text is committed.

Import preview now offers an assessment dropdown and remembers the choice automatically, with no consent checkboxes. Submission shows a pending indicator, and Reading/Cast show an animated, accessible status while queued/running; Reading polls until terminal status. Cast shows all source groups by default, with optional 20-group pagination. Browser verification confirmed all source cue groups visible on the two imported projects, and the import controls fit 1440px and 390px widths without horizontal overflow. Old failed attempts remain in history; retries use fresh source-bound commands.

Verification: all 302 Intelligence tests and all 77 host tests passed, including dense pack sizing, schema-valid unknown delivery, actual PrintedText span dispatch, upload defaults/saved opt-out, group pagination, and queued-to-failed Reading refresh. Architecture reports zero violations; strict host Credo passes. Reading refresh preserves the selected source. Independent semantic accuracy certification remains open.

Live retries have not yet produced a successful persisted Cast assessment. Both projects passed all Cast System One requests (155/165 respectively) after the sizing repair, but newer attempts failed in Codex targeted completion with `unknown` runtime diagnostics. Minimal calls, eight concurrent contract probes, and the failed request's schema and prompt in isolation succeeded; these do not prove the full assessment works. Runtime error capture is in progress. Old failed/unknown attempts remain untouched; no blind replay or database reset is authorized. The developer host has been restarted during diagnosis; verify its current listener before use.

Further live tracing established an independent runner failure: a normal assessment ended 44.9 seconds after targeted dispatch, with no provider error event and four unfinished requests. The generic task runner ignored the resource timeout and killed Codex tasks at a hardcoded 45 seconds (System One tasks at 30 seconds). Both lanes now consume `Context.resource_limits/1`; the master import declares a bounded 660-second task deadline around the provider's 600-second timeout. Timeout normalization also now preserves the input item and exit reason in the actual `Task.async_stream` tuple order. A blocked-task regression verifies deadline enforcement and correct timeout attribution in both lanes in milliseconds. All 303 Intelligence tests and strict Credo pass. Fresh real imports are running with this correction; persistence and final UI outcomes remain to be verified.

Those attempts completed every provider request successfully (180/190), then failed final canonical validation: PrintedText unresolved records emitted `unresolved_printed_entity`, outside the accepted issue vocabulary. They now use the canonical `insufficient_evidence` code while retaining their printed-material explanation. A parsed-source regression exercises uncertain PrintedText through the public runner and canonical validator; all 304 Intelligence tests pass. Provider-free revalidation of both real sources with their exact retained successful responses now passes (502/493 entities, incomplete coverage). Those counts are not independent accuracy evidence. Terminal assessment rows are database-immutable; the attempted transactional recovery rolled back without changes. Final verification uses fresh source-bound attempts, preserving every failed attempt.

The next durable boundary exposed atom values inside partial coverage records: canonical assembly converted keys but left values native, so the next Run checkpoint failed its strict JSON check (`invalid_step`). Canonical conversion now turns atom values into strings while preserving booleans/null. The public partial-result regression requires a lossless JSON round trip. Revalidation with both complete saved response sets now also passes strict `ClosedMap`, `Step.validate` and `PipelineRequest.validate` checks for the actual next checkpoint; all 304 Intelligence tests pass. Live persistence remains pending until fresh attempts finish.

## Next work

Resume remediation Phase 6 with independent source-judged multi-scene evaluation outside the private benchmark: unfamiliar roles, unrelated same-name people, aliases, temporal portrayals, remote speech, prose characters, printed entities, exact spans, presence, false merges, precision/recall and coverage. Carry forward the recovery report's unverified cross-phase concerns about PrintedText span fallback/label grouping, runner limit enforcement and inventory membership accounting; do not silently credit them as closed.

Phase 7 must verify the durable full private-script import through Run, PostgreSQL, UI and human review. Phase 8 must run final static/Python/browser/renderer/export checks and independent certification. Each phase follows QC → local commit → critique → justified fixes → QC → repair commit. Explicit authorization is required before any remote push.

Preserve retained assessments, provider ledgers, owned databases and private evidence at `~/fount-pipeline-completion-evidence/`. Never blindly replay unknown dispatches or commit private screenplay/request data. Historical database ports 55432 (task-owned) and 5433 (developer) and old server PIDs must be checked before use. This continuation made no runtime-readiness claim for the development server.

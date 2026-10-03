# Semantic remediation Phase 5 handoff

Updated 2026-10-03. **Remediation Phase 5 is complete.** Cast and Identity review repairs are committed locally at `3f30970`, following initial implementation `e64ca05`. Phases 6–8 remain open. This is the current semantic-import continuation record; older Run Phase 06 and stability documents describe earlier work.

The full architecture/checklist, original critique and focused follow-up are in `/home/home/jb/docs/20261002/fount_pipeline_architecture/`. Start with `PHASE_05_IMPLEMENTATION_STATUS.md`, `PHASE_05_FIX_VERIFICATION.md`, `GENUINE_SEMANTIC_PIPELINE_REMEDIATION_PLAN.md` and `NEXT_STEPS_IMPLEMENTATION_CHECKLIST.md`. The focused Codex follow-up found no remaining Phase 5 blockers and confirmed all six initial findings closed.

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

## Next work

Resume remediation Phase 6 with independent source-judged multi-scene evaluation outside the private benchmark: unfamiliar roles, unrelated same-name people, aliases, temporal portrayals, remote speech, prose characters, printed entities, exact spans, presence, false merges, precision/recall and coverage. Carry forward the recovery report's unverified cross-phase concerns about PrintedText span fallback/label grouping, runner limit enforcement and inventory membership accounting; do not silently credit them as closed.

Phase 7 must verify the durable full private-script import through Run, PostgreSQL, UI and human review. Phase 8 must run final static/Python/browser/renderer/export checks and independent certification. Each phase follows QC → local commit → critique → justified fixes → QC → repair commit. Explicit authorization is required before any remote push.

Preserve retained assessments, provider ledgers, owned databases and private evidence at `/home/home/fount-pipeline-completion-evidence/`. Never blindly replay unknown dispatches or commit private screenplay/request data. Historical database ports 55432 (task-owned) and 5433 (developer) and old server PIDs must be checked before use. This continuation made no runtime-readiness claim for the development server.

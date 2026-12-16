> **Handoff checkpoint, 2026-10-03: NOT SEMANTICALLY CERTIFIED.** Implementation is stopped at the user's request. Package/workspace QC passes do not establish import accuracy. The saved-response private-script host run reaches `semantic_persist` but fails with `duplicate_identity_support`. Word-based final classifications and the fixed generic-role identity list remain significant design defects. Read `../brainstorms/nshkrdotcom/docs/20261002/fount_pipeline_architecture/HANDOFF.md` and `HEURISTIC_DESIGN_AUDIT_AND_REMEDIATION_codex.md` before continuing. No new provider calls are needed to reproduce this persistence failure.

# Semantic import workflow

Import preserves the selected Fountain/FDX artifact and revision. Manual import and ordinary reading, writing, notes and table reads do not dispatch semantic providers. Assessment is an explicit nonmutating operation; reviewed promotion creates a candidate, and only the existing typed Core acceptance changes the screenplay.

```mermaid
flowchart TD
    A[Exact selected import artifact] --> B[Core syntax parse and source inventory]
    B --> C[Manual import: no semantic Run]
    C --> D{Explicit assessment}
    D -->|Service unavailable| E[Actionable error; no assessment Run]
    D -->|Configured service| F[One durable Run and assessment identity]
    F --> G[semantic_intake: bind owner, project, revision, artifact and hashes]
    G --> H[semantic_execute]
    H --> I[Candidate inventory and scene packs]
    I --> J[Concurrent System One classification through Observe]
    J --> K{Candidate role settled?}
    K -->|No| L[Targeted structured Inference: gpt-6.1-sol / low]
    K -->|Yes| M[Deterministic cast assembly]
    L --> M
    H --> N[Deterministic headings, locations and printed-text candidates]
    M --> O[Concurrent System One identity verification]
    O --> P[Constrained identity assembly and occurrence ID remap]
    N --> Q[Canonical assessment]
    P --> Q
    Q --> R[Trusted exact-source, evidence, literal ownership and schema validation]
    R --> S[semantic_persist: immutable result, coverage, usage and history]
    S --> T[Cast / Locations suggestions and human review]
    T --> U[Reviewed candidate promotion]
    U --> V[Existing typed Core acceptance]
```

## Implementation boundaries

- Core owns syntax, source bytes, screenplay/revision IDs and import artifacts. Every domain uses the selected screenplay, avoiding independently reparsed literal IDs.
- Intelligence owns declarative pipeline definitions, bounded candidate contexts, answer gating and pure assembly. `ScreenplayImport.run/2` preserves caller options and budgets and validates its final canonical result.
- Observe owns System One SDK integration and distribution validation. Intelligence uses Observe questions and measurements; it does not import SDK-native types.
- Workshop adapts targeted completions to the existing native JSON Schema/JSON-text lane and trusted validator. Each completion has at most one decode repair. Missing or mismatched returned models fail; absence never silently selects a mock.
- Run owns the existing step, lease/fencing, cancellation, provider request and usage ledgers. Concurrent calls run inside one durable step; there is no second scheduler or per-cue database queue.
- The host owns assessment/history and source-revision human review. Two-tab stale review returns a recoverable conflict, and review precedence survives reassessment.

## Configuration and concurrency

The host's `:semantic_assessment` configuration has `:concurrency` (default 4). It controls cast and identity pack dispatch and is bounded to half the repository's configured connection pool, leaving capacity for heartbeat/UI work. Targeted inference additionally caps concurrency at four. The generic definition exposes `cast_pack_size` (default 20), concurrency and inference concurrency for standalone callers. Pack size is a maximum candidate count per scene pack, not a fixed screenplay chunk count.

`deterministic_fixture` is explicit and test-only. It verifies host plumbing without network or paid calls. Production requires the semantic inference service and the System One Observe provider; the demo inference client and Observe sandbox do not satisfy that configuration.

The budget ledger reserves estimated exposure before dispatch and stops later batches after exhaustion. Usage and provider-reported costs are retained when available. The default $0.15 estimate is **not** a guaranteed billed-cost ceiling. Finite Run call/measurement limits remain authoritative.

## Debugging from structured records

`fount_runs`, `fount_run_steps`, attempts and events describe execution and recovery. `fount_run_provider_requests` retains each request fingerprint, typed question/state or completion prompt/schema, dispatch status, saved response and immutable validation outcome. `fount_run_usage` retains reservations and settlement. Host assessment/entity/occurrence/history and review-event records link interpretation to its exact source revision.

Start with an assessment's `run_id`, then query its dispatches:

```sql
SELECT id, status, request_fingerprint, request_snapshot, response, validation_result
FROM fount_run_provider_requests
WHERE run_id = '<assessment run UUID>'
ORDER BY intended_at, id;
```

Compare candidate IDs and exact evidence bytes to the source descriptor, then inspect role/presence/delivery and identity decisions. High confidence alone does not mean “yes”: a confident negative presence or same-person answer must remain negative. Missing decisions remain unresolved. An unknown dispatch acknowledgement blocks successful completion and automatic replay; a saved successful response is reused and validated after worker recovery.

## Coverage and verification limits

Cue classification uses the syntax inventory. Action prose supplies bounded uppercase name candidates; this is a heuristic expansion, not proof of exhaustive person discovery. Name similarity proposes alias pairs and cannot substitute for provider verification. Generic same-label people remain separate without verified identity evidence. Printed cue extraction is filtered against cast decisions when available, but action inserts and organization/document subtype classification still use deterministic word rules. This does not establish semantic correctness or prevent all overlapping interpretations; the remaining bypasses require repair.

Coverage reports completion of the configured candidate/domain decisions. It does not establish near-zero false positives/negatives over every possible prose reference. Offline fixtures and exact byte/provenance checks cannot establish live provider accuracy, latency or billed cost. That requires a separately authorized, labeled independent evaluation.

Fountain/FDX download and PDF rendering always use the selected Core screenplay/artifact. Assessment overlays never rebuild the import under a different identity or become PDF source.

## Current live verification authorization

As of 2026-10-03, the user authorizes real System One/JEV and Inference calls for acceptance. Start with small representative contract checks, then assess a private screenplay once through the host. Retain structured responses and audit results against the actual screenplay; repair using saved responses and targeted reruns rather than repeatedly submitting the whole source. Offline fixtures and layout screenshots are insufficient to establish semantic correctness.

## Live verification checkpoint: 2026-10-03

Live calls are authorized, bounded and retained as evidence. The first real private-script host run returned partial and exposed false-person role choices, missing surrounding prose context, an all-or-nothing escalation reservation and skipped identity checks. It does not certify semantic quality. Repairs add an explicit non-person role, preserve uncertainty through assembly, and batch targeted completions with exact ID validation. The host `:semantic_assessment` configuration exposes `inference_batch_size` (default 8, maximum 32); fixtures use their explicit single-item contract. Presence uncertainty remains visible and does not by itself trigger repeated character classification. Prose delivery is not applicable. An audited failed dispatch halts further work; unknown acknowledgements require reconciliation, never automatic replay.

Measured live findings and private evidence paths are documented in `../brainstorms/nshkrdotcom/docs/20261002/fount_pipeline_architecture/PHASE_11_LIVE_RUNTIME_FINDINGS_codex.md`. Final semantic certification and push remain pending.

## Remaining heuristic defects

`printed_text.ex` still includes broad prefixes (`ON THE`, `COUNT`), substring checks (`CHARGE`, `OFFICE:`, slash separators), and word-based organization categorization. The script-specific `ON EVAN'S` literal was removed; the general page-marker regex remains a candidate heuristic, not verified meaning. `cast.ex` and `identity.ex` use a fixed generic-role vocabulary to determine identity grouping. `source_inventory.ex` uses document-word suspicion flags, which are diagnostic only. Honorific/temporal patterns propose identity pairs; provider decisions must still authorize merges. Uppercase prose discovery is incomplete by construction. These rules require a full semantic-boundary audit; the whole codebase has not yet been exhaustively searched.

The prior assurance that no script-specific hardcoding existed was false. The removed literal existed in commit `6ff9e385`; this review failed to catch it before making that assurance. Neither fixtures nor a schema-valid partial result is semantic certification.

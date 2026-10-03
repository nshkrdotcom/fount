# Screenplay import, source review and debugging

Import has two separate outcomes: exact source preservation and proposed semantic identities. Parsing Fountain syntax does not establish that an uppercase cue is a person. Repeated cue spelling does not establish that occurrences are the same person. An import can succeed structurally while its identities remain **unverified**.

## Complete workflow

```mermaid
flowchart TD
    A[Upload Fountain or FDX] --> B[Provider-free preview]
    B --> C[Fountain syntax parse or FDX decode]
    C --> D[Exact original artifact and canonical revision]
    C --> E[Parser audit: types, rules, source ranges, repeated cues, suspect printed text]
    D --> F{Explicit assessment consent and configured Codex service?}
    F -->|No| G[Literal inventory; semantic confidence unknown]
    F -->|Yes| H[One durable non-mutating Run]
    H --> I[Scene-aware raw source chunks]
    I --> J[Inference extraction for each chunk]
    J --> K[Trusted schema, reference and evidence validation]
    K --> L[Inference self-review rereads ALL raw payload]
    L --> M[Trusted validation of corrected replacement]
    M --> N[Inference reconciliation across reviewed chunks]
    N --> O[Local aggregate validation; ready or explicit partial coverage]
    O --> P[Immutable assessment and provenance]
    G --> G2[Grouped unverified syntax candidates; no manufactured people]
    G2 --> Q[Human source review]
    P --> Q
    Q --> R[Optional Core candidate]
    R --> S[Existing typed acceptance may advance head]
```

The original Fountain/FDX artifact is preserved byte-for-byte, with its SHA-256 and revision binding. Parser audit is stored in the manual assessment's `result.import_audit`, even without inference. It records parser version, every element's type/rule/line/byte ranges, cue occurrence counts versus distinct spellings, and suspect printed-text cues. Suspect cues are **diagnostic hints**, not exclusions: colon/long/document-like cues can still be real speakers. Ranges identify the visible Fountain revision, with a separate visible-source hash; FDX ranges refer to the decoded revision, while the source hash identifies the exact original FDX artifact. The parser is deliberately not changed into an English keyword blacklist. Raw source remains available for semantic review, including action/prose that the parser did not classify as a speaker.

Cast shows unassessed/unresolved cues in a separate source-cue section, with at most 20 spelling groups per page and 20 expandable occurrences per group page. Suggested or human-confirmed people appear separately, at most 20 identity cards per page. This prevents a full-length script from generating a card and large merge picker for every cue simultaneously. A spelling group is not an automatic identity merge. Generic roles, age variants and unresolved aliases remain separate until evidence or deliberate human review supports grouping. The parser audit and full source-review JSON are accessible from Cast.

## Calls and self-review

```mermaid
sequenceDiagram
    participant UI as Import or Cast
    participant Host as FountWeb
    participant DB as PostgreSQL
    participant Run as FountRun / Workshop
    participant Model as Inference / Codex
    UI->>Host: Preview upload
    Host-->>UI: Syntax result and unverified-identity disclosure
    UI->>Host: Open import with optional assessment consent
    Host->>DB: Artifact, revision, project, literal inventory and parser audit
    opt Explicit assessment and service available
        Host->>DB: Atomic assessment + durable Run
        Host->>DB: Persist launched marker before starting supervised worker
        loop Each raw-source chunk
            Run->>DB: Persist extraction intent and exact request snapshot
            Run->>Model: semantic_import_chunk
            Model-->>Run: Proposed entities and evidence
            Run->>DB: Response, usage, model, request ID and timestamps
            Run->>Run: Validate schema, cue dispositions, IDs and exact source evidence
            Run->>DB: Claim-fenced local validation outcome
            Run->>DB: Persist separate self-review intent and request snapshot
            Run->>Model: semantic_import_review: reread raw source, correct misses/false speakers
            Model-->>Run: Corrected complete replacement or explicit omissions/ambiguity
            Run->>DB: Reviewed response and usage
            Run->>Run: Validate reviewed extraction
        end
        Run->>Model: semantic_import_reconcile: evidence-backed identity grouping
        Run->>DB: Final validated result/history without screenplay edits
    end
```

All model calls use explicit `gpt-6.1-sol` / `low`; no silent model fallback. Extraction and self-review each get at most one bounded decode/schema repair. Reconciliation also gets at most one repair. For `N` chunks, successful ordinary execution uses **2N + 1** calls; the bounded ceiling including repairs is **4N + 2**, at most 258 for 64 chunks. Native JSON Schema and JSON-text fallback use the same trusted validator. The review sees the original chunk spans, context/exclusion boundaries and literal IDs, plus a bounded proposal summary (at most 200 entries / 8 KB); it must reread the source rather than treat that summary as exhaustive.

Self-review is a second completion using the same model, not an independent ground-truth oracle. It targets missed prose people, printed-text false speakers, role/presence mistakes and unsupported alias merges. Schema validation proves source grounding and reference integrity, **not semantic truth**. We do not manufacture a numerical confidence or claim zero errors. Unresolved identity/role ambiguity or omitted spans remain explicit; human decisions retain precedence and promotion remains candidate-only. Quantified precision/recall requires a human-labeled evaluation set. Repeated agreement from one model is not calibrated confidence.

**System One/Observe is not called by this import assessment workflow.** It serves separate analytical measurements. Adding System One transport logging would not explain these parser failures, so this change does not add another global logging framework.

## Queryable audit

Run `mix fount_web.import.audit PROJECT_KEY [--cue ELEMENT_ID] [--json] [--evidence]` from `apps/fount_web` with the same `FOUNT_DATABASE_URL` as the server. This reads the owned project's parser counts/anomalies, assessment state and call summaries; it dispatches no inference. Raw prompts are deliberately omitted from the command's default output. The command uses the configured owner identity.

From the authenticated project, **Export source review JSON** includes the full `import_audit`, immutable assessment histories and review events. To inspect exact request bodies, query the database locally:

```sql
-- Substitute the project key. Keep raw prompts private: they contain screenplay text.
SELECT pr.id AS durable_request_id, pr.run_id, r.status AS run_status,
       s.stage, pr.status,
       pr.request_snapshot->>'purpose' AS purpose,
       pr.request_snapshot->>'model' AS requested_model,
       pr.response->>'model' AS returned_model,
       pr.request_snapshot->>'reasoning_effort' AS reasoning_effort,
       pr.request_snapshot->>'prompt' AS exact_prompt,
       pr.request_snapshot->'schema' AS schema,
       pr.response, pr.error_category, pr.validation_result, pr.usage,
       pr.malformed_repair, pr.transport_retry,
       pr.dispatched_at, pr.responded_at
FROM fount_run_provider_requests pr
JOIN fount_run_steps s ON s.id = pr.step_id
JOIN fount_runs r ON r.id = pr.run_id
JOIN fount_web_runs wr ON wr.run_id = pr.run_id
JOIN fount_web_projects p ON p.id = wr.project_id
WHERE p.owner_id = 'local-owner' AND p.key = 'YOUR_PROJECT_KEY'
ORDER BY pr.intended_at, pr.id;

SELECT sa.origin, sa.status, sa.source_sha256, sa.revision_id,
       sa.result->'import_audit' AS parser_audit, sa.coverage, sa.error
FROM fount_web_semantic_assessments sa
JOIN fount_web_projects p ON p.id = sa.project_id
WHERE p.owner_id = 'local-owner' AND p.key = 'YOUR_PROJECT_KEY'
ORDER BY sa.inserted_at;
```

The existing call ledger records intent before dispatch, normalized response after dispatch, retries/repairs, request/response hashes, usage, backend request ID, errors and timestamps. `request_snapshot` adds purpose, exact prompt/schema and a whitelist of model/provider/reasoning settings; it never copies client credentials or arbitrary adapter options. Source-revision ownership is joined through the existing Run/project records. Unknown dispatch acknowledgement remains ambiguous and is not automatically replayed. Saved responses can be reused after worker restart. Local failures are also recorded in `fount_run_steps`, `fount_run_attempts` and `fount_run_events`; transport success alone does not mean schema/semantic validation passed.

## Reimport and service configuration

Apply Core -> Run -> host migrations with `mix fount_web.migrate`. The Run migrations `20261002030000_provider_request_audit.exs` and `20261002031000_provider_validation_audit.exs` provide request snapshots and separate local validation outcomes. Host migration `20261002032000_semantic_import_v2.exs` admits v2 results while retaining immutable historical assessments. Assessment refuses missing audit columns before creating its Run. No existing import backfill or legacy migration path is introduced.

Preview/import/manual review make **zero provider calls**. With assessment disabled, an import stays unverified and self-review does not run. To use real assessment in your dev server, start it with `./scripts/dev.sh start --semantic-assessment codex` after local Codex authentication; the launcher checks login and enables the assessment controls. Set `CODEX_PATH` if needed. The equivalent direct Phoenix environment is `FOUNT_SEMANTIC_ASSESSMENT_MODE=codex FOUNT_CODEX_AUTH_ASSERTED=true`. This enables availability, not automatic consent: select **Assess cast & locations after import**, or use **Assess this draft** in Cast. These actions send source text to Codex and use the call budget described above. Automated checks use `MIX_ENV=test FOUNT_SEMANTIC_ASSESSMENT_MODE=deterministic_fixture`; fixture results are labeled and do not prove live model quality.

For a reported bad character, locate its cue/evidence range, inspect the parser decision and surrounding source, then compare extraction and review responses. A suspicious literal cue before any calls is a parsing ambiguity; disappearance/addition between the two responses is a semantic review correction; duplicated occurrence cards with identical spelling are presentation/grouping rather than proof of multiple people. This separates source preservation, syntax classification, model interpretation, identity reconciliation and human acceptance when diagnosing a failure.

## v2 interpretation and offline quality checks

`source_inventory_v2` describes grammar decisions and adjacent element ranges, with FDX paragraph type/ordinal where available. A cue is a `speaker_candidate` with unknown semantic role. `semantic_import_v2` requires one `cue_decisions` row per processed owned cue: character, non_character or unresolved, with exact cue-correlated evidence and a closed reason code. Omissions remain unassessed. Negative decisions survive partial projection. Printed material can be represented as document text without becoming a person. Prose presence is anchored to its containing source scene; speaking and physical-presence scene counts are separate.

Reconciliation retains same/possible/separate relations, requires equal member kinds and supplied evidence for each member, and receives bounded source context, absolute evidence and role/scene summaries. Context is descriptive input, not admissible new evidence. Its prompt remains capped at 240 KB inside a 256 KB completion budget; exceeding that cap produces partial reconciliation instead of silently discarding decisive input. Identity handles derive from sorted, deduplicated absolute occurrence support, project and revision, independent of model labels and output order. Changed groupings that overlap human-reviewed handles are suppressed as explicit review conflicts; the reviewed identity remains in force.

Self-review persists bounded cue examples and grouping, alias, role and entity change counts. A disposition flip without additional distinguishing evidence becomes unresolved. `validation_result` records the validator version, passed/failed outcome, closed error code, related IDs/ranges and bounded diagnostic facts separately from transport success. Null means validation is pending; a restarted claimed worker reuses the saved response and validates it before continuing. Conflicting validation writes fail, and failed audit persistence cannot be treated as success.

Source-review JSON includes `assessment_result`, the immutable aggregate with span bindings, for private offline evaluation. Extract that object into AGGREGATE.json and run from `packages/fount_intelligence`:

```bash
mix fount.import.evaluate --source VISIBLE.fountain --gold GOLD.json --result AGGREGATE.json
```

The evaluator verifies the visible-source SHA and exact occurrence quotes before scoring independently annotated ranges. It reports person/occurrence precision and recall, separate role scores, false people, missing people, false merges/splits, extra duplicate claims, unresolved counts and coverage. It uses one-to-one occurrence matching so repeated claims cannot inflate recall. Public synthetic gold tests verify scoring and known failure detection; they do not measure real-provider accuracy. Annotate private source independently and supply captured real results before making a semantic-quality claim. No provider or database is contacted by this evaluator.

## Real-provider integration checks

The source byte cap alone is insufficient: chunk planning measures the serialized extraction prompt, cue metadata and native schema, and reserves room for the bounded review summary and repair diagnostics. Dense dialogue can require smaller chunks than prose of the same byte length. Cue and heading descriptors carry machine-computed span-relative evidence so the model can copy exact UTF-8 ranges. Native schema enum/constant nodes declare explicit types. CLI names resolve to executable paths before subprocess dispatch; structured completions have a bounded ten-minute stream and transport timeout.

Transport failures retain bounded identifiers, HTTP status and local failure classification in `fount_run_provider_requests.response.diagnostics`, separately from `validation_result`. The audit command exposes these as `transport_error`; free-form provider messages, stderr and arbitrary error metadata are excluded. Non-retryable request/configuration failures do not consume transport retries. Synthetic fixtures verify contracts; they do not establish correctness on an actual imported screenplay.


### Compact completions and acknowledgement safety

The provider wire schema `semantic_import_completion_v1` requires a fixed `cue_classifications` map keyed by every owned character element ID. Each value is an emitted character identity or a closed rejection/ambiguity code. It omits repetitive speaker occurrence/evidence rows; trusted code materializes those from exact owned source ranges before the common `semantic_import_v2` validator runs. Identity remains an explicit model claim. Omitted payload cues must abstain and remain unassessed. Independent review returns a replacement compact classification against the same source, followed by bounded identity reconciliation.

For prose evidence, an incorrect byte range can be corrected only when the unchanged quote occurs exactly once in its unchanged payload span and passes protected-material/UTF-8 checks. Ambiguous, absent, context-only or hidden evidence is rejected. Transport responses remain immutable; validation records the decoded and normalized hashes in `evidence_normalization`. This corrects byte arithmetic without manufacturing semantic evidence.

Semantic timeouts, adapter exceptions and provider errors without a known rejection/no-dispatch cause have an uncertain acknowledgement: the request status is `unknown`, its bounded diagnostics remain queryable, usage stays reserved, and automatic replay is fenced. A late known response may settle that same request. A fresh user-requested assessment is a separate attempt with history; timeout does not imply the provider performed no work.

The current Inference ASM adapter populates `Response.model` from the requested model before considering any provider result. Consequently the stored model confirms the explicit CLI policy, not independent provider attestation. Missing/mismatched response-field checks are tested, but real returned-model attestation remains a dependency limitation and must not be claimed from this echoed field.


Reconciliation has a separate finite context budget: 240 KB of input plus 16 KB reserved for schema/repair inside a 256 KB completion ceiling. Repeated speaking cues collapse to unique role/scene descriptors for this prompt; all entity references, evidence anchors, absolute evidence, aliases and source-context text remain supplied. Empty protected-range lists are omitted; nonempty lists remain. The immutable aggregate retains every exact cue occurrence. Exceeding the stage budget still produces explicit partial reconciliation. This does not add calls or relax source/evidence validation.


Negative classifications may retain explicit printed-text/message occurrences referencing the owned cue. Their validated context evidence is attached to that decision, so an independent review can correct a false person claim using additional source proof. Compact materialization forbids model-supplied speaker duplicates; it does not suppress non-speaking document evidence. A bare classification flip without additional evidence still abstains.


**Build Fountain** uses Core's archival export path. An unchanged Fountain import returns its exact original bytes, including indentation, CRLF, Unicode, outline sections and protected source material. PDF continues to render the selected screenplay through its existing spec rendering path; semantic overlays do not alter that screenplay. These are separate artifact formats with explicit revision/render/checksum metadata.


Validation diagnostics also identify up to four invalid entities by local ID, invalid field names and one claimed evidence range, with a truncation count. Quotes and labels are excluded. This distinguishes a cue ownership failure from an entity evidence/alias/shape failure in a queryable record. The same bounded details are supplied to the single permitted repair; immutable older validation records are not rewritten to backfill new diagnostics.


Printed occurrences can refer to an existing character: a script within a screenplay may print a real character's cue without that character speaking in the enclosing scene. The `printed_text` role is distinct from `speaker` and `physical_presence`, and contributes neither a speaking nor a presence count. A printed document heading can instead be a `document_text`, `organization` or `prop` entity. Semantic classification decides the distinction; uppercase syntax alone does not.

Occurrence diagnostics use the same predicates as trusted validation. They identify up to four invalid rows by bounded occurrence/entity IDs, invalid field names and claimed evidence ranges, including incompatible entity roles, duplicate occurrence IDs and conflicting literal ownership. Source quotes and labels are excluded. The single repair receives these bounded facts; failed historical validations remain immutable.

Suggested character entities supported only by printed-text occurrences do not produce Cast cards. Their interpretation remains in source-review JSON. An identity with speaking or other non-printed source support retains its printed occurrences without increasing speaking/presence counts; deliberate human confirmation retains precedence.


### Worker launch and interrupted-call recovery

Starting an assessment worker first persists the host Run's `launched_at` marker. Host startup discovers these launched Runs and restores their supervised workers; importing without assessment still creates no Run. A worker dying before dispatch can be fenced and resumed. A saved response can be validated after restart without another call.

A dispatched call without a durable response has an unknown acknowledgement. Recovery records that request/attempt as unknown and the Run as partial, and closes the host assessment as failed with `ambiguous_provider_outcome`. These writes share one short database transaction through the host's semantic-store callback. If the host status write fails, the transaction rolls back and recovery remains retryable; it does not dispatch the provider again. Completed chunk coverage and historical requests remain available. Cast offers an explicit retry, which creates a separate assessment attempt; it never claims that the uncertain provider performed no work or released its reserved usage.


### Reading source selection

The initial server-rendered source picker uses ordinary links, so it works without JavaScript and while the main LiveView join is pending. Once the Reading view has joined, the picker uses its existing LiveView patch route to preserve connected comparison controls. The Current URL's omitted source parameter resolves to current. Browser checks hold the main join at the websocket boundary to verify native fallback, and check joined selection, Current return, Back/Forward and immediate mirrored scroll without fixed delays.

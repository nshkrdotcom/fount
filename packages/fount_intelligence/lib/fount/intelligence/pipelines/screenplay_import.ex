defmodule Fount.Intelligence.Pipelines.ScreenplayImport do
  @moduledoc """
  Unified Master Screenplay Semantic Import Pipeline (semantic_import_v2).

  Composes all domain pipelines (Cast, Locations, Printed Text / Non-Characters,
  and Cross-Scene Identity) into a single, fully-observable, topologically-ordered
  execution graph.

  Produces a complete semantic assessment artifact conforming to schema version 2
  with strict occurrence remapping, evidence preservation, and explicit domain coverage.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Artifact, Budget, Context, Definition, Runner, Stage}
  alias Fount.Intelligence.Pipelines.{Cast, Identity, Locations, PrintedText, Questions}

  @doc """
  Runs the full screenplay import pipeline end-to-end on the given source.

  Returns `{:ok, canonical_assessment}` conforming to the canonical assessment contract
  matching `FountWeb.SemanticStore` and `ImportAssessment`, or `{:error, reason}`.
  """
  @spec run(String.t() | map(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def run(source, opts \\ []) do
    with {:ok, valid_source} <- validate_source(source),
         {:ok, budget} <- resolve_budget(opts) do
      execute_pipeline(valid_source, budget, opts)
    end
  end

  @doc "Builds the master screenplay import pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :screenplay_import_pipeline,
      version: 2,
      name: "Unified Master Screenplay Semantic Import Pipeline (v2)",
      stages: [
        # --- Domain 1: Cast & Characters ---
        Stage.new!(
          id: :extract_candidates,
          type: :deterministic,
          handler: &Cast.extract_candidates/3
        ),
        Stage.new!(
          id: :pack_candidates,
          type: :deterministic,
          depends_on: [:extract_candidates],
          handler: &Cast.pack_candidates/3,
          config: %{target_pack_size: Keyword.get(opts, :cast_pack_size, 20)}
        ),
        Stage.new!(
          id: :classify_candidates,
          type: :system_one_pack,
          depends_on: [:pack_candidates],
          handler: Cast,
          config: %{
            questions: Questions.Cast.prepared(),
            concurrency: Keyword.get(opts, :concurrency, 16),
            gating: %{act_threshold: 0.90, review_threshold: 0.72, margin: 0.25}
          }
        ),
        Stage.new!(
          id: :resolve_candidates,
          type: :inference_targeted,
          depends_on: [:classify_candidates],
          handler: Cast,
          config: %{concurrency: Keyword.get(opts, :inference_concurrency, 4)}
        ),
        Stage.new!(
          id: :assemble_cast,
          type: :assembly,
          depends_on: [:extract_candidates, :classify_candidates, :resolve_candidates],
          handler: &Cast.assemble_cast/3
        ),

        # --- Domain 2: Locations & Scene Headings ---
        Stage.new!(
          id: :extract_headings,
          type: :deterministic,
          handler: &Locations.extract_headings/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :canonicalize_locations,
          type: :deterministic,
          depends_on: [:extract_headings],
          handler: &Locations.canonicalize_locations/3
        ),
        Stage.new!(
          id: :assemble_locations,
          type: :assembly,
          depends_on: [:extract_headings, :canonicalize_locations],
          handler: &Locations.assemble_locations/3
        ),

        # --- Domain 3: Printed Text, Documents & Organizations ---
        Stage.new!(
          id: :extract_non_characters,
          type: :deterministic,
          handler: &PrintedText.extract_non_characters/3
        ),
        Stage.new!(
          id: :classify_entities,
          type: :deterministic,
          depends_on: [:extract_non_characters],
          handler: &PrintedText.classify_entities/3
        ),
        Stage.new!(
          id: :assemble_entities,
          type: :assembly,
          depends_on: [:extract_non_characters, :classify_entities],
          handler: &PrintedText.assemble_entities/3
        ),

        # --- Domain 4: Cross-Scene Identity & Alias Matching ---
        Stage.new!(
          id: :generate_pairs,
          type: :deterministic,
          depends_on: [:assemble_cast],
          handler: &Identity.generate_pairs/3
        ),
        Stage.new!(
          id: :verify_pairs,
          type: :system_one_pack,
          depends_on: [:generate_pairs],
          handler: Identity,
          config: %{
            questions: Questions.Identity.prepared(),
            concurrency: Keyword.get(opts, :identity_concurrency, 8),
            gating: %{act_threshold: 0.85, review_threshold: 0.65, margin: 0.20}
          }
        ),
        Stage.new!(
          id: :assemble_identities,
          type: :assembly,
          depends_on: [:generate_pairs, :verify_pairs],
          handler: &Identity.assemble_identities/3
        ),

        # --- Master Import Assembly ---
        Stage.new!(
          id: :assemble_master_import,
          type: :assembly,
          depends_on: [
            :assemble_cast,
            :assemble_locations,
            :assemble_entities,
            :assemble_identities
          ],
          handler: &__MODULE__.assemble_master_import/3,
          config: %{schema: "semantic_import_v2"}
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Master Assessment Assembly
  # ============================================================================

  @doc "Assembles all domain outputs into the final semantic_import_v2 assessment structure."
  def assemble_master_import(context, inputs, _config) do
    cast_data = inputs[:assemble_cast] || %{}
    locations_data = inputs[:assemble_locations] || %{}
    non_char_data = inputs[:assemble_entities] || %{}
    identity_data = inputs[:assemble_identities] || %{}

    # 1. Canonical characters unified by Identity clustering
    canonical_characters =
      Map.get(identity_data, :canonical_characters, Map.get(cast_data, :characters, []))

    id_remap = Map.get(identity_data, :id_remap, %{})

    # 2. Remap speaker occurrences to canonical entity IDs after alias merging
    raw_speaker_occurrences = Map.get(cast_data, :occurrences, [])
    remapped_speaker_occurrences = remap_speaker_occurrences(raw_speaker_occurrences, id_remap)

    # 3. Heading occurrences
    raw_headings = Map.get(locations_data, :headings, [])
    heading_occurrences = build_heading_occurrences(raw_headings)

    # 4. Printed text & non-character occurrences
    non_char_occurrences = Map.get(non_char_data, :occurrences, [])

    # 5. Locations, documents, organizations
    locations = Map.get(locations_data, :locations, [])
    documents = Map.get(non_char_data, :documents, [])
    organizations = Map.get(non_char_data, :organizations, [])
    temporal_links = Map.get(identity_data, :temporal_version_links, [])
    family_links = Map.get(identity_data, :family_relative_links, [])

    all_entities = build_all_entities(canonical_characters, locations, documents, organizations)
    all_occurrences = remapped_speaker_occurrences ++ heading_occurrences ++ non_char_occurrences

    # Master summary
    summary = %{
      character_count: length(canonical_characters),
      speaker_turn_count: length(remapped_speaker_occurrences),
      location_count: length(locations),
      scene_heading_count: length(raw_headings),
      document_count: length(documents),
      organization_count: length(organizations),
      temporal_version_count: length(temporal_links),
      family_relationship_count: length(family_links),
      total_entities: length(all_entities),
      total_occurrences: length(all_occurrences)
    }

    coverage = build_domain_coverage(cast_data, locations_data, identity_data, non_char_data)

    assessment = %{
      schema_version: "semantic_import_v2",
      pipeline_id: :screenplay_import_pipeline,
      generated_at_ms: System.system_time(:millisecond),
      summary: summary,
      entities: all_entities,
      occurrences: all_occurrences,
      characters: canonical_characters,
      speaker_occurrences: remapped_speaker_occurrences,
      locations: locations,
      scene_headings: raw_headings,
      documents: documents,
      organizations: organizations,
      temporal_versions: temporal_links,
      family_relationships: family_links,
      budget_settlement: if(context.budget, do: Map.from_struct(context.budget), else: nil),
      coverage: coverage
    }

    {:ok, assessment}
  end

  defp remap_speaker_occurrences(raw_occurrences, id_remap) do
    Enum.map(raw_occurrences, fn occ ->
      canonical_id = Map.get(id_remap, occ.entity_id, occ.entity_id)

      occ
      |> Map.put(:entity_id, canonical_id)
      |> Map.put(:occurrence_id, "#{canonical_id}:occ:#{occ.element_id}")
    end)
  end

  defp build_heading_occurrences(raw_headings) do
    Enum.map(raw_headings, fn h ->
      %{
        occurrence_id: h.occurrence_id,
        entity_id: h.place_entity_id,
        element_id: h.element_id,
        kind: :heading,
        scene_ordinal: h.scene_ordinal,
        text: h.full_text,
        setting: h.setting,
        time_of_day: h.time_of_day,
        evidence: %{
          element_id: h.element_id,
          source_span: h.source_span,
          content_span: h.content_span
        }
      }
    end)
  end

  defp build_all_entities(canonical_characters, locations, documents, organizations) do
    character_entities =
      Enum.map(canonical_characters, fn char ->
        %{
          entity_id: char.entity_id,
          kind: :character,
          display_name: char.display_name,
          canonical_key: String.upcase(char.display_name),
          occurrence_count: char.occurrence_count,
          occurrence_ids: char.occurrence_ids,
          aliases: char.aliases,
          evidence: char.evidence
        }
      end)

    location_entities =
      Enum.map(locations, fn loc ->
        %{
          entity_id: loc.entity_id,
          kind: :location,
          display_name: loc.name,
          canonical_key: loc.canonical_key,
          occurrence_count: loc.scene_count,
          occurrence_ids: Enum.map(loc.heading_element_ids, &"#{loc.entity_id}:occ:#{&1}"),
          settings: loc.settings,
          sub_locations: loc.sub_locations,
          times_of_day: loc.times_of_day
        }
      end)

    character_entities ++ location_entities ++ documents ++ organizations
  end

  defp build_domain_coverage(cast_data, locations_data, identity_data, non_char_data) do
    cast_complete = get_in(cast_data, [:coverage, :complete]) == true
    locations_complete = get_in(locations_data, [:coverage, :complete]) == true
    identity_complete = get_in(identity_data, [:coverage, :complete]) == true
    entities_complete = map_size(non_char_data) > 0

    %{
      complete: cast_complete and locations_complete and identity_complete and entities_complete,
      domains: %{
        cast: cast_complete,
        locations: locations_complete,
        identity: identity_complete,
        entities: entities_complete
      },
      unassessed: %{
        cast: get_in(cast_data, [:coverage, :unassessed_cues]) || [],
        headings: get_in(locations_data, [:coverage, :unparsed_headings]) || [],
        identity: get_in(identity_data, [:coverage, :unresolved_pairs]) || []
      }
    }
  end

  # ============================================================================
  # Public run/2 and Canonical Assessment Construction
  # ============================================================================

  defp execute_pipeline(source, budget, opts) do
    opts_list = if is_map(opts), do: Map.to_list(opts), else: opts
    services = resolve_services(opts)
    metadata = resolve_metadata(opts, source)
    pipeline_defn = definition(opts_list)

    context =
      Context.new(
        pipeline_id: pipeline_defn.id,
        source: source,
        budget: budget,
        services: services,
        metadata: metadata
      )

    case Runner.run(pipeline_defn, context) do
      {:ok, result_ctx} ->
        canonical = build_canonical_assessment(result_ctx, source, metadata)
        {:ok, canonical}

      {:error, {:stage_failed, _stage_id, reason}, _ctx} ->
        {:error, reason}

      {:error, reason, _ctx} ->
        {:error, reason}
    end
  end

  defp validate_source(source) when is_binary(source) and byte_size(source) > 0, do: {:ok, source}
  defp validate_source(%{raw: raw}) when is_binary(raw) and byte_size(raw) > 0, do: {:ok, raw}
  defp validate_source(%{"raw" => raw}) when is_binary(raw) and byte_size(raw) > 0, do: {:ok, raw}
  defp validate_source(other), do: {:error, {:invalid_source, other}}

  defp resolve_budget(opts) do
    budget_opt =
      cond do
        is_list(opts) -> Keyword.get(opts, :budget)
        is_map(opts) -> Map.get(opts, :budget)
        true -> nil
      end

    case budget_opt do
      %Budget{} = b -> {:ok, b}
      nil -> {:ok, Budget.new(max_cost_dollars: 0.15)}
      other -> {:error, {:invalid_budget, other}}
    end
  end

  defp resolve_services(opts) when is_list(opts), do: Keyword.get(opts, :services, %{})
  defp resolve_services(opts) when is_map(opts), do: Map.get(opts, :services, %{})
  defp resolve_services(_), do: %{}

  defp resolve_metadata(opts, source) do
    base =
      cond do
        is_list(opts) -> Keyword.get(opts, :metadata, %{})
        is_map(opts) -> Map.get(opts, :metadata, %{})
        true -> %{}
      end

    sha256 = :crypto.hash(:sha256, source) |> Base.encode16(case: :lower)

    base
    |> ensure_string_keys()
    |> Map.put_new("source_bytes", byte_size(source))
    |> Map.put_new("source_sha256", sha256)
  end

  defp build_canonical_assessment(ctx, source, metadata) do
    artifacts = ctx.artifacts
    master = extract_master_artifact(artifacts)

    span_bindings = build_span_bindings(source, master)
    entities = build_canonical_entities(Map.get(master, :entities, []), span_bindings)
    occurrences = build_canonical_occurrences(Map.get(master, :occurrences, []), span_bindings)
    headings = build_canonical_headings(Map.get(master, :scene_headings, []), span_bindings)
    coverage = build_canonical_coverage(Map.get(master, :coverage, %{}), span_bindings)
    unresolved = build_canonical_unresolved(Map.get(master, :coverage, %{}))
    cue_decisions = build_canonical_cue_decisions(artifacts)
    usage_trace = build_canonical_usage_trace(ctx)
    summary = build_canonical_summary(Map.get(master, :summary, %{}))

    %{
      "schema_version" => "semantic_import_v2",
      "project_id" => Map.get(metadata, "project_id"),
      "screenplay_id" => Map.get(metadata, "screenplay_id"),
      "revision_id" => Map.get(metadata, "revision_id"),
      "entities" => entities,
      "occurrences" => occurrences,
      "headings" => headings,
      "span_bindings" => span_bindings,
      "coverage" => coverage,
      "unresolved" => unresolved,
      "cue_decisions" => cue_decisions,
      "usage_trace" => usage_trace,
      "summary" => summary,
      "raw" => master
    }
  end

  defp extract_master_artifact(artifacts) do
    case Map.get(artifacts, :assemble_master_import) do
      %Artifact{data: data} when is_map(data) -> data
      %{data: data} when is_map(data) -> data
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  defp build_span_bindings(source, master) do
    total_bytes = byte_size(source)
    base_spans = %{"source" => %{"byte_start" => 0, "byte_end" => total_bytes}}

    headings_spans =
      master
      |> Map.get(:scene_headings, [])
      |> Enum.reduce(%{}, fn h, acc ->
        elem_id = to_string(h[:element_id] || h["element_id"] || "")

        case extract_span_range(h[:evidence] || h["evidence"]) do
          {s, e} -> Map.put(acc, elem_id, %{"byte_start" => s, "byte_end" => e})
          nil -> acc
        end
      end)

    Map.merge(base_spans, headings_spans)
  end

  defp extract_span_range(%{source_span: %{byte_start: s, byte_end: e}}), do: {s, e}
  defp extract_span_range(%{byte_start: s, byte_end: e}), do: {s, e}
  defp extract_span_range(%{"byte_start" => s, "byte_end" => e}), do: {s, e}
  defp extract_span_range(_), do: nil

  defp field(map, keys, default \\ "") do
    Enum.find_value(keys, default, fn key ->
      case Map.fetch(map, key) do
        {:ok, val} when not is_nil(val) -> val
        _ -> nil
      end
    end)
  end

  defp build_canonical_entities(raw_entities, span_bindings) do
    Enum.map(raw_entities, &format_single_entity(&1, span_bindings))
  end

  defp format_single_entity(e, _span_bindings) do
    local_id = field(e, [:entity_id, "entity_id"])
    kind = to_string(field(e, [:kind, "kind"], "character"))
    label = field(e, [:display_name, "display_name", :name, "name"])
    evidence = canonical_evidence_map(field(e, [:evidence, "evidence"], nil), label)

    %{
      "local_id" => local_id,
      "kind" => kind,
      "label" => label,
      "aliases" => field(e, [:aliases, "aliases"], []),
      "occurrence_count" => field(e, [:occurrence_count, "occurrence_count"], 0),
      "occurrence_ids" => field(e, [:occurrence_ids, "occurrence_ids"], []),
      "evidence" => evidence
    }
  end

  defp build_canonical_occurrences(raw_occurrences, _span_bindings) do
    Enum.map(raw_occurrences, &format_single_occurrence/1)
  end

  defp format_single_occurrence(occ) do
    label = field(occ, [:character_name, "character_name"])
    occ_id = field(occ, [:occurrence_id, "occurrence_id"])
    ent_id = field(occ, [:entity_id, "entity_id"])
    role = to_string(field(occ, [:role, "role"], "speaker"))
    elem_id = to_string(field(occ, [:element_id, "element_id"]))
    ev_item = canonical_evidence_item(field(occ, [:evidence, "evidence"], nil), label)

    %{
      "local_id" => occ_id,
      "entity_id" => ent_id,
      "role" => role,
      "literal_element_id" => elem_id,
      "certainty" => "supported",
      "evidence" => [ev_item],
      "scene_id" => field(occ, [:scene_id, "scene_id"], nil),
      "scene_ordinal" => field(occ, [:scene_ordinal, "scene_ordinal"], nil)
    }
  end

  defp build_canonical_headings(raw_headings, _span_bindings) do
    Enum.map(raw_headings, &format_single_heading/1)
  end

  defp format_single_heading(h) do
    place_id = field(h, [:place_entity_id, "place_entity_id"])
    elem_id = to_string(field(h, [:element_id, "element_id"]))
    text = field(h, [:full_text, "full_text", :text, "text"])
    ev_item = canonical_evidence_item(field(h, [:evidence, "evidence"], nil), text)

    %{
      "heading_span_id" => elem_id,
      "place_entity_id" => place_id,
      "element_id" => elem_id,
      "text" => text,
      "full_text" => text,
      "scene_ordinal" => field(h, [:scene_ordinal, "scene_ordinal"], nil),
      "setting" => field(h, [:setting, "setting"], nil),
      "time_of_day" => field(h, [:time_of_day, "time_of_day"], nil),
      "evidence" => [ev_item]
    }
  end

  defp canonical_evidence_item(evidence, default_quote) do
    case evidence do
      %{source_span: %{byte_start: s, byte_end: e}} ->
        %{"span_id" => "source", "byte_start" => s, "byte_end" => e, "quote" => default_quote}

      %{byte_start: s, byte_end: e} ->
        %{"span_id" => "source", "byte_start" => s, "byte_end" => e, "quote" => default_quote}

      %{"byte_start" => s, "byte_end" => e} ->
        span_id = Map.get(evidence, "span_id", "source")
        quote_text = Map.get(evidence, "quote", default_quote)
        %{"span_id" => span_id, "byte_start" => s, "byte_end" => e, "quote" => quote_text}

      _ ->
        %{"span_id" => "source", "byte_start" => 0, "byte_end" => 0, "quote" => default_quote}
    end
  end

  defp canonical_evidence_map(evidence, default_quote) do
    canonical_evidence_item(evidence, default_quote)
  end

  defp build_canonical_summary(summary) do
    ensure_string_keys(summary)
  end

  defp build_canonical_coverage(raw_coverage, span_bindings) do
    %{
      "complete" => Map.get(raw_coverage, :complete) == true,
      "domains" => ensure_string_keys(Map.get(raw_coverage, :domains, %{})),
      "unassessed" => ensure_string_keys(Map.get(raw_coverage, :unassessed, %{})),
      "processed_span_ids" => Map.keys(span_bindings)
    }
  end

  defp build_canonical_unresolved(raw_coverage) do
    unassessed = Map.get(raw_coverage, :unassessed, %{})

    cast_items =
      unassessed
      |> Map.get(:cast, [])
      |> Enum.map(&format_unassessed_cue/1)

    identity_items =
      unassessed
      |> Map.get(:identity, [])
      |> Enum.map(&format_unresolved_pair/1)

    cast_items ++ identity_items
  end

  defp format_unassessed_cue(cue_id) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "ambiguous_role",
      "explanation" => "Character cue #{cue_id} role was unresolved"
    }
  end

  defp format_unresolved_pair(pair_id) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [to_string(pair_id)],
      "reason_code" => "ambiguous_identity",
      "explanation" => "Identity pair #{pair_id} verification unresolved"
    }
  end

  defp build_canonical_cue_decisions(artifacts) do
    classify_art = Map.get(artifacts, :classify_candidates)

    classify_data =
      case classify_art do
        %Artifact{data: d} when is_map(d) -> d
        %{data: d} when is_map(d) -> d
        map when is_map(map) -> map
        _ -> %{}
      end

    decisions = Map.get(classify_data, :decisions, %{})

    Map.new(decisions, fn {cand_id, cand_decs} ->
      {to_string(cand_id), format_cue_decision(cand_id, cand_decs)}
    end)
  end

  defp format_cue_decision(cand_id, cand_decs) do
    role_dec = Map.get(cand_decs, "role") || Map.get(cand_decs, :role)

    %{
      "literal_element_id" => to_string(cand_id),
      "disposition" => cue_disposition(role_dec),
      "entity_id" => nil,
      "reason_code" => "supported_speaker",
      "evidence" => [%{"span_id" => "source", "byte_start" => 0, "byte_end" => 0, "quote" => ""}]
    }
  end

  defp cue_disposition(%{outcome: :confident_yes, answer: %{choice: :speech}}), do: "character"

  defp cue_disposition(%{outcome: :confident_yes, answer: %{choice: c}})
       when c in [:printed, :direction],
       do: "non_character"

  defp cue_disposition(_), do: "unresolved"

  defp build_canonical_usage_trace(%{budget: %Budget{settled_cost: cost, exposure_state: exp}}) do
    [
      %{
        "provider" => "observe",
        "model" => "system_one_observation",
        "actual_cost" => cost,
        "currency" => "USD",
        "exposure_state" => to_string(exp),
        "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    ]
  end

  defp ensure_string_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), ensure_string_keys(v)} end)
  end

  defp ensure_string_keys(list) when is_list(list) do
    Enum.map(list, &ensure_string_keys/1)
  end

  defp ensure_string_keys(val), do: val
end

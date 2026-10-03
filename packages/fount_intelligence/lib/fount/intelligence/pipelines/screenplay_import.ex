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

  alias Fount.Intelligence.{ImportAssessment, ImportIdentity}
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
      resource_policy: %{timeout_ms: Keyword.get(opts, :timeout_ms, 660_000)},
      stages: [
        # --- Domain 1: Cast & Characters ---
        Stage.new!(
          id: :extract_candidates,
          type: :deterministic,
          handler: &Cast.extract_candidates/3,
          config: %{include_prose: Keyword.get(opts, :include_prose, false)}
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
          depends_on: [:extract_candidates, :classify_candidates],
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
          depends_on: [:assemble_cast],
          handler: &PrintedText.extract_non_characters/3
        ),
        Stage.new!(
          id: :classify_entities,
          type: :system_one_pack,
          depends_on: [:extract_non_characters],
          handler: PrintedText,
          config: %{
            questions: Questions.PrintedText.prepared(),
            concurrency: Keyword.get(opts, :printed_text_concurrency, 8),
            gating: %{act_threshold: 0.80, review_threshold: 0.60, margin: 0.15}
          }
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

    documents =
      Map.get(non_char_data, :documents, []) ++
        Enum.map(
          Map.get(non_char_data, :heading_inserts, []),
          &Map.put(&1, :kind, "document_text")
        )

    organizations = Map.get(non_char_data, :organizations, [])
    props = Map.get(non_char_data, :props, [])
    temporal_links = Map.get(identity_data, :temporal_version_links, [])
    family_links = Map.get(identity_data, :family_relative_links, [])

    all_entities =
      build_all_entities(canonical_characters, locations, documents, organizations, props)

    all_occurrences = remapped_speaker_occurrences ++ heading_occurrences ++ non_char_occurrences

    # Master summary
    summary = %{
      character_count: length(canonical_characters),
      speaker_turn_count: Enum.count(remapped_speaker_occurrences, &(&1.role == :speaker)),
      location_count: length(locations),
      scene_heading_count: length(raw_headings),
      document_count: length(documents),
      organization_count: length(organizations),
      prop_count: length(props),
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

      Map.put(occ, :entity_id, canonical_id)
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

  defp build_all_entities(canonical_characters, locations, documents, organizations, props) do
    character_entities =
      Enum.map(canonical_characters, fn char ->
        %{
          entity_id: char.entity_id,
          kind: :character,
          display_name: char.display_name,
          canonical_key: String.upcase(char.display_name),
          occurrence_count: char.occurrence_count,
          occurrence_ids: Map.get(char, :occurrence_ids, []),
          aliases: Map.get(char, :aliases, []),
          evidence: Map.get(char, :evidence)
        }
      end)

    location_entities =
      Enum.map(locations, fn loc ->
        %{
          entity_id: loc.entity_id,
          kind: :location,
          display_name: loc.name,
          canonical_key: Map.get(loc, :canonical_key) || String.upcase(loc.name),
          occurrence_count: Map.get(loc, :scene_count) || Map.get(loc, :occurrence_count, 1),
          occurrence_ids:
            Enum.map(Map.get(loc, :heading_element_ids, []), &"#{loc.entity_id}:occ:#{&1}"),
          settings: Map.get(loc, :settings, []),
          sub_locations: Map.get(loc, :sub_locations, []),
          times_of_day: Map.get(loc, :times_of_day, [])
        }
      end)

    character_entities ++ location_entities ++ documents ++ organizations ++ props
  end

  defp build_domain_coverage(cast_data, locations_data, identity_data, non_char_data) do
    cast_complete = get_in(cast_data, [:coverage, :complete]) == true
    locations_complete = get_in(locations_data, [:coverage, :complete]) == true
    identity_complete = get_in(identity_data, [:coverage, :complete]) == true

    entities_complete =
      map_size(non_char_data) > 0 and
        Map.get(non_char_data, :unresolved_count, 0) == 0

    %{
      complete: cast_complete and locations_complete and identity_complete and entities_complete,
      domains: %{
        cast: cast_complete,
        locations: locations_complete,
        identity: identity_complete,
        entities: entities_complete
      },
      identity: Map.get(identity_data, :coverage, %{}),
      unassessed: %{
        cast: get_in(cast_data, [:coverage, :unassessed_cues]) || [],
        headings: get_in(locations_data, [:coverage, :unparsed_headings]) || [],
        identity: unassessed_identity(identity_data),
        entities: get_in(non_char_data, [:unresolved]) || []
      }
    }
  end

  defp unassessed_identity(identity_data) do
    coverage = Map.get(identity_data, :coverage, %{})
    deferred_count = Map.get(coverage, :unassessed_pairs_count, 0)

    deferred =
      if deferred_count > 0,
        do: [%{reason: :pair_proposal_limit, count: deferred_count}],
        else: []

    temporal = Map.get(coverage, :temporal_direction_unresolved, [])

    Enum.map(Map.get(coverage, :unresolved_pairs, []), fn id ->
      if id in temporal, do: %{reason: :temporal_direction_unresolved, pair_id: id}, else: id
    end) ++
      deferred ++
      Enum.map(
        Map.get(identity_data, :conflicts, []),
        &Map.put(&1, :reason, :identity_conflict)
      )
  end

  # ============================================================================
  # Public run/2 and Canonical Assessment Construction
  # ============================================================================

  defp execute_pipeline(source, budget, opts) do
    opts_list = if is_map(opts), do: Map.to_list(opts), else: opts
    services = resolve_services(opts)
    metadata = resolve_metadata(opts, source)
    pipeline_defn = definition(Keyword.put_new(opts_list, :include_prose, true))

    screenplay =
      Keyword.get(opts_list, :screenplay) ||
        Fount.Screenplay.from_document(Fount.parse!(source), cast_resolution: :manual)

    {:ok, descriptor} = ImportAssessment.source_descriptor(screenplay)

    metadata =
      Map.merge(
        metadata,
        Map.take(
          descriptor,
          ~w(source_sha256 render_sha256 source_basis source_artifact_id literal_elements)
        )
      )

    context = %{
      Context.new(
        run_id: Keyword.get(opts_list, :run_id),
        source: source,
        services: services,
        opts: Keyword.merge(opts_list, screenplay: screenplay, metadata: metadata)
      )
      | budget: budget
    }

    case Runner.run(pipeline_defn, context) do
      {:ok, result_ctx} ->
        with {:ok, canonical} <- build_canonical_assessment(result_ctx, source, metadata),
             :ok <-
               ImportAssessment.validate_pipeline_result(
                 canonical,
                 source,
                 Context.screenplay(result_ctx)
               ) do
          {:ok, canonical}
        end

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
      nil -> {:ok, Budget.new(0.15)}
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
    |> Map.put("source_bytes", byte_size(source))
    |> Map.put("source_sha256", sha256)
  end

  defp build_canonical_assessment(ctx, source, metadata) do
    artifacts = ctx.artifacts
    master = extract_master_artifact(artifacts)

    span_bindings = build_span_bindings(source, master)
    literal_ids = MapSet.new(Enum.map(metadata["literal_elements"] || [], & &1["element_id"]))

    occurrences =
      build_canonical_occurrences(Map.get(master, :occurrences, []), source, literal_ids)

    headings = build_canonical_headings(Map.get(master, :scene_headings, []), source)
    raw_entities = Map.get(master, :entities, [])
    entities = build_canonical_entities(raw_entities, occurrences)

    with {:ok, {entities, occurrences, headings}} <-
           normalize_canonical_assembly(
             entities,
             occurrences,
             headings,
             span_bindings,
             metadata
           ) do
      coverage = build_canonical_coverage(Map.get(master, :coverage, %{}), span_bindings)
      unresolved = build_canonical_unresolved(Map.get(master, :coverage, %{}))
      cue_decisions = build_canonical_cue_decisions(artifacts, occurrences, source)
      unsettled_cues = Enum.filter(cue_decisions, &(&1["disposition"] == "unresolved"))
      coverage = Map.put(coverage, "complete", coverage["complete"] and unsettled_cues == [])
      usage_trace = build_canonical_usage_trace(ctx)
      summary = build_canonical_summary(Map.get(master, :summary, %{}), entities)

      {:ok,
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
         "usage_trace" => ensure_string_keys(usage_trace),
         "summary" => summary,
         "source_sha256" => metadata["source_sha256"],
         "source_basis" => metadata["source_basis"],
         "source_artifact_id" => metadata["source_artifact_id"],
         "render_sha256" => metadata["render_sha256"]
       }}
    end
  end

  @doc """
  Normalizes canonical assembly by validating unique non-empty identity support sets,
  consolidating true duplicate extraction records with full occurrence and heading remapping,
  and rejecting collisions between distinct semantic entities.
  """
  def normalize_canonical_assembly(entities, occurrences, span_bindings) do
    case normalize_canonical_assembly(entities, occurrences, [], span_bindings, %{}) do
      {:ok, {surv_entities, surv_occs, _headings}} -> {:ok, {surv_entities, surv_occs}}
      {:error, reason} -> {:error, reason}
    end
  end

  def normalize_canonical_assembly(entities, occurrences, span_bindings, metadata)
      when is_map(metadata) do
    case normalize_canonical_assembly(entities, occurrences, [], span_bindings, metadata) do
      {:ok, {surv_entities, surv_occs, _headings}} -> {:ok, {surv_entities, surv_occs}}
      {:error, reason} -> {:error, reason}
    end
  end

  def normalize_canonical_assembly(entities, occurrences, headings, span_bindings, metadata) do
    meta = %{
      "project_id" => metadata["project_id"] || "00000000-0000-0000-0000-000000000000",
      "revision_id" => metadata["revision_id"] || "00000000-0000-0000-0000-000000000000"
    }

    with :ok <- validate_entity_local_ids(entities),
         :ok <- validate_evidence_integrity(entities, occurrences, span_bindings) do
      entity_data = prepare_entity_support_data(entities, occurrences, span_bindings, meta)

      with :ok <- validate_non_empty_supports(entity_data),
           {:ok, remap_data} <- consolidate_support_groups(entity_data),
           {surviving_entities, surviving_occs, surviving_headings} <-
             apply_canonical_remap(entities, occurrences, headings, remap_data),
           :ok <- verify_unique_handles(surviving_entities, surviving_occs, span_bindings, meta) do
        {:ok, {surviving_entities, surviving_occs, surviving_headings}}
      end
    end
  end

  defp validate_entity_local_ids(entities) do
    by_id = Enum.group_by(entities, & &1["local_id"])

    conflicts =
      Enum.filter(by_id, fn {_id, group} ->
        group
        |> Enum.map(fn e -> {e["kind"], normalize_label(e["label"])} end)
        |> Enum.uniq()
        |> length() > 1
      end)

    if conflicts != [] do
      {:error, {:conflicting_local_ids, Enum.map(conflicts, &elem(&1, 0))}}
    else
      :ok
    end
  end

  defp validate_evidence_integrity(entities, occurrences, span_bindings) do
    all_evidence =
      Enum.flat_map(occurrences, fn occ ->
        case occ["evidence"] || occ[:evidence] do
          list when is_list(list) -> list
          _ -> []
        end
      end) ++
        Enum.flat_map(entities, fn ent ->
          case ent["evidence"] || ent[:evidence] do
            list when is_list(list) -> list
            _ -> []
          end
        end)

    invalid =
      Enum.find(all_evidence, fn ev ->
        match?(:error, ImportIdentity.valid_evidence_coords(ev, span_bindings))
      end)

    if invalid do
      {:error, {:malformed_evidence, invalid}}
    else
      :ok
    end
  end

  defp prepare_entity_support_data(entities, occurrences, span_bindings, meta) do
    Enum.map(entities, fn entity ->
      entity_occs = entity_occurrences(occurrences, entity)
      support = ImportIdentity.support_set(entity["kind"], entity_occs, span_bindings)
      handle = ImportIdentity.handle(meta, entity, entity_occs, span_bindings)

      %{
        entity: entity,
        occurrences: entity_occs,
        support: support,
        handle: handle
      }
    end)
  end

  defp entity_occurrences(occurrences, entity) do
    case Enum.filter(occurrences, &(&1["entity_id"] == entity["local_id"])) do
      [] -> [%{"role" => "unknown", "evidence" => entity["evidence"]}]
      occs -> occs
    end
  end

  defp validate_non_empty_supports(entity_data) do
    case Enum.filter(entity_data, &(&1.support == [])) do
      [] -> :ok
      empty -> {:error, {:empty_identity_support, Enum.map(empty, & &1.entity["label"])}}
    end
  end

  defp consolidate_support_groups(entity_data) do
    by_support = Enum.group_by(entity_data, fn d -> {d.entity["kind"], d.support} end)
    Enum.reduce_while(by_support, {:ok, {%{}, []}}, &consolidate_group/2)
  end

  defp consolidate_group({_key, [_single]}, acc), do: {:cont, acc}

  defp consolidate_group({{kind, support}, multiple}, {:ok, {id_remap, consolidated}}) do
    first = hd(multiple)
    first_label = normalize_label(first.entity["label"])

    all_same? =
      Enum.all?(multiple, fn item ->
        normalize_label(item.entity["label"]) == first_label
      end)

    if all_same? do
      canonical_id = first.entity["local_id"]

      duplicate_ids =
        tl(multiple)
        |> Enum.map(& &1.entity["local_id"])
        |> Enum.reject(&(&1 == canonical_id))
        |> Enum.uniq()

      new_remap = Enum.reduce(duplicate_ids, id_remap, &Map.put(&2, &1, canonical_id))
      merged_entity = merge_duplicate_records(first.entity, tl(multiple))

      {:cont, {:ok, {new_remap, [merged_entity | consolidated]}}}
    else
      colliding_labels = Enum.map(multiple, & &1.entity["label"])

      {:halt,
       {:error,
        {:duplicate_identity_support_collision,
         %{kind: kind, support: support, labels: colliding_labels}}}}
    end
  end

  defp normalize_label(label), do: String.downcase(String.trim(label || ""))

  defp merge_duplicate_records(canonical, duplicates) do
    Enum.reduce(duplicates, canonical, fn dup_item, acc_entity ->
      acc_aliases = acc_entity["aliases"] || []
      dup_aliases = dup_item.entity["aliases"] || []
      acc_evidence = acc_entity["evidence"] || []
      dup_evidence = dup_item.entity["evidence"] || []

      acc_entity
      |> Map.put("aliases", Enum.uniq(acc_aliases ++ dup_aliases))
      |> Map.put("evidence", Enum.uniq(acc_evidence ++ dup_evidence))
    end)
  end

  defp apply_canonical_remap(entities, occurrences, headings, {id_remap, consolidated_overrides}) do
    consolidated_by_id = Map.new(consolidated_overrides, &{&1["local_id"], &1})

    surviving_entities =
      entities
      |> Enum.uniq_by(& &1["local_id"])
      |> Enum.reject(&Map.has_key?(id_remap, &1["local_id"]))
      |> Enum.map(&Map.get(consolidated_by_id, &1["local_id"], &1))

    surviving_occurrences = remap_occurrences(occurrences, id_remap)
    surviving_headings = remap_headings(headings, id_remap)

    {surviving_entities, surviving_occurrences, surviving_headings}
  end

  defp remap_headings(headings, id_remap) when map_size(id_remap) == 0, do: headings

  defp remap_headings(headings, id_remap) do
    Enum.map(headings, fn heading ->
      case Map.fetch(id_remap, heading["place_entity_id"]) do
        {:ok, canonical_id} -> Map.put(heading, "place_entity_id", canonical_id)
        :error -> heading
      end
    end)
  end

  defp remap_occurrences(occurrences, id_remap) when map_size(id_remap) == 0, do: occurrences

  defp remap_occurrences(occurrences, id_remap) do
    occurrences
    |> Enum.map(&remap_occurrence_entity(&1, id_remap))
    |> Enum.uniq()
  end

  defp remap_occurrence_entity(occ, id_remap) do
    case Map.fetch(id_remap, occ["entity_id"]) do
      {:ok, canonical_id} -> Map.put(occ, "entity_id", canonical_id)
      :error -> occ
    end
  end

  defp verify_unique_handles(entities, occurrences, span_bindings, meta) do
    handles =
      Enum.map(entities, fn entity ->
        entity_occs = entity_occurrences(occurrences, entity)
        ImportIdentity.handle(meta, entity, entity_occs, span_bindings)
      end)

    if length(handles) != length(Enum.uniq(handles)) do
      {:error, :duplicate_identity_support}
    else
      :ok
    end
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

        case extract_span_range(h[:content_span] || h["content_span"]) do
          {s, e} -> Map.put(acc, elem_id, %{"byte_start" => s, "byte_end" => e})
          nil -> acc
        end
      end)

    Map.merge(base_spans, headings_spans)
  end

  defp extract_span_range(%{source_span: %{byte_start: s, byte_end: e}}), do: {s, e}
  defp extract_span_range(%{"source_span" => %{"byte_start" => s, "byte_end" => e}}), do: {s, e}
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

  defp build_canonical_entities(raw_entities, occurrences) do
    Enum.map(raw_entities, fn e ->
      id = field(e, [:entity_id, "entity_id"])

      evidence =
        occurrences
        |> Enum.filter(&(&1["entity_id"] == id))
        |> Enum.flat_map(& &1["evidence"])
        |> Enum.uniq()

      kind = to_string(field(e, [:kind, "kind"], "character"))

      %{
        "local_id" => id,
        "kind" => if(kind == "document", do: "document_text", else: kind),
        "label" => field(e, [:display_name, "display_name", :name, "name"]),
        "aliases" =>
          Enum.map(field(e, [:aliases, "aliases"], []), fn label ->
            %{
              "label" => label,
              "relation" => "alias",
              "evidence" =>
                Enum.filter(
                  evidence,
                  &String.contains?(&1["quote"], label)
                )
                |> Enum.take(32)
            }
          end),
        "certainty" => "supported",
        "confidence" => nil,
        "evidence" => Enum.take(evidence, 128)
      }
    end)
  end

  defp build_canonical_occurrences(rows, source, literal_ids) do
    Enum.map(rows, fn row ->
      heading? = row[:kind] == :heading
      element_id = row[:element_id] || get_in(row, [:evidence, :element_id])
      ev_item = canonical_evidence_item(row[:evidence], source)
      ev_list = if map_size(ev_item) == 0, do: [], else: [ev_item]

      %{
        "local_id" => "occ:" <> Fount.ID.hash(row[:occurrence_id]),
        "entity_id" => row[:entity_id],
        "role" =>
          if(heading?, do: "location_heading", else: to_string(row[:role] || "printed_text")),
        "literal_element_id" => if(MapSet.member?(literal_ids, element_id), do: element_id),
        "certainty" => "supported",
        "evidence" => ev_list,
        "physical_presence" => row[:presence],
        "delivery" => if(row[:delivery], do: to_string(row[:delivery]))
      }
    end)
  end

  defp build_canonical_headings(rows, source) do
    Enum.map(rows, fn h ->
      ev_item = canonical_evidence_item(h.content_span, source)
      ev_list = if map_size(ev_item) == 0, do: [], else: [ev_item]

      %{
        "heading_span_id" => to_string(h.element_id),
        "place_entity_id" => h.place_entity_id,
        "element_id" => to_string(h.element_id),
        "text" => h.full_text,
        "parent_place_label" => h.primary_place,
        "subplace_label" => h.sub_location,
        "geography_label" => nil,
        "time_of_day" => h.time_of_day,
        "date_or_era" => h.date_or_era,
        "relative_time" => h.temporal_modifier,
        "modifiers" => [],
        "certainty" => "supported",
        "evidence" => ev_list
      }
    end)
  end

  defp canonical_evidence_item(evidence, source) do
    case evidence_span_range(evidence) do
      {start, finish} when start >= 0 and finish > start and finish <= byte_size(source) ->
        %{
          "span_id" => "source",
          "byte_start" => start,
          "byte_end" => finish,
          "quote" => binary_part(source, start, finish - start)
        }

      _ ->
        %{}
    end
  end

  defp evidence_span_range(%{content_span: %{byte_start: _, byte_end: _} = span}),
    do: extract_span_range(span)

  defp evidence_span_range(%{"content_span" => %{"byte_start" => _, "byte_end" => _} = span}),
    do: extract_span_range(span)

  defp evidence_span_range(%{source_span: %{byte_start: _, byte_end: _} = span}),
    do: extract_span_range(span)

  defp evidence_span_range(%{"source_span" => %{"byte_start" => _, "byte_end" => _} = span}),
    do: extract_span_range(span)

  defp evidence_span_range(other), do: extract_span_range(other)

  defp build_canonical_summary(summary, entities) do
    base = ensure_string_keys(summary)
    chars = Enum.count(entities, &(&1["kind"] == "character"))
    locs = Enum.count(entities, &(&1["kind"] == "location"))

    base
    |> Map.put("total_entities", length(entities))
    |> Map.put("canonical_characters", chars)
    |> Map.put("canonical_locations", locs)
  end

  defp build_canonical_coverage(raw_coverage, span_bindings) do
    %{
      "complete" => Map.get(raw_coverage, :complete) == true,
      "domains" => ensure_string_keys(Map.get(raw_coverage, :domains, %{})),
      "unassessed" => ensure_string_keys(Map.get(raw_coverage, :unassessed, %{})),
      "identity" => ensure_string_keys(Map.get(raw_coverage, :identity, %{})),
      "processed_span_ids" => Map.keys(span_bindings)
    }
  end

  @doc "Transforms raw unassessed coverage items into canonical unresolved issue maps."
  def build_canonical_unresolved(raw_coverage) do
    unassessed = Map.get(raw_coverage, :unassessed, %{})

    cast_items =
      unassessed
      |> Map.get(:cast, [])
      |> Enum.map(&format_unassessed_cue/1)

    identity_items =
      unassessed
      |> Map.get(:identity, [])
      |> Enum.map(&format_unresolved_pair/1)

    entities_items =
      unassessed
      |> Map.get(:entities, [])
      |> Enum.map(&format_unresolved_entity/1)

    cast_items ++ identity_items ++ entities_items
  end

  defp format_unresolved_entity(%{candidate: cand, reason: reason}) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "insufficient_evidence",
      "explanation" =>
        "Printed entity candidate '#{Map.get(cand, :clean_text, "")}' unresolved: #{inspect(reason)}"
    }
  end

  defp format_unresolved_entity(other) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "insufficient_evidence",
      "explanation" => "Printed entity candidate unresolved: #{inspect(other)}"
    }
  end

  defp format_unassessed_cue(cue_id) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "ambiguous_role",
      "explanation" => "Character cue #{cue_id} role was unresolved"
    }
  end

  defp format_unresolved_pair(%{reason: :identity_conflict, member_ids: ids}) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => ids,
      "reason_code" => "conflicting_evidence",
      "explanation" => "Accepted identity decisions are incompatible."
    }
  end

  defp format_unresolved_pair(%{reason: :pair_proposal_limit, count: count}) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "unsupported_scope",
      "explanation" =>
        "#{count} identity obligations were deferred by the pair proposal limit; coverage.identity.proposal_inventory retains the full inventory."
    }
  end

  defp format_unresolved_pair(%{reason: :temporal_direction_unresolved, pair_id: id}) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "insufficient_evidence",
      "explanation" =>
        "Temporal relationship #{id} is accepted, but its direction has not been established."
    }
  end

  defp format_unresolved_pair(pair_id) do
    %{
      "span_ids" => ["source"],
      "entity_ids" => [],
      "reason_code" => "ambiguous_identity",
      "explanation" => "Identity pair #{pair_id} verification unresolved"
    }
  end

  defp build_canonical_cue_decisions(artifacts, occurrences, source) do
    candidates =
      artifacts[:extract_candidates].data.candidates
      |> Enum.reject(&(Map.get(&1, :kind) == :prose))

    printed = artifacts[:assemble_cast].data.printed_documents
    directions = artifacts[:assemble_cast].data.direction_cues

    Enum.map(candidates, fn c ->
      occurrence = Enum.find(occurrences, &(&1["literal_element_id"] == to_string(c.id)))

      disposition = canonical_disposition(c, occurrence, printed, directions)

      %{
        "literal_element_id" => to_string(c.id),
        "disposition" => disposition,
        "entity_id" => if(disposition == "character", do: occurrence["entity_id"]),
        "reason_code" =>
          case disposition do
            "character" -> "supported_speaker"
            "non_character" -> "printed_text"
            _ -> "ambiguous_role"
          end,
        "evidence" => [canonical_evidence_item(c.evidence, source)]
      }
    end)
  end

  defp canonical_disposition(_candidate, %{"role" => "speaker"}, _printed, _directions),
    do: "character"

  defp canonical_disposition(_candidate, %{"role" => "printed_text"}, _printed, _directions),
    do: "non_character"

  defp canonical_disposition(candidate, _occurrence, printed, directions) do
    if Enum.any?(
         printed,
         &(to_string(candidate.id) in List.wrap(&1[:element_ids] || &1[:element_id]))
       ) or
         Enum.any?(directions, &(&1.id == candidate.id)), do: "non_character", else: "unresolved"
  end

  defp build_canonical_usage_trace(ctx), do: Keyword.get(ctx.opts, :usage_trace, [])

  defp ensure_string_keys(%_{} = struct) do
    struct
    |> Map.from_struct()
    |> ensure_string_keys()
  end

  defp ensure_string_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), ensure_string_keys(v)} end)
  end

  defp ensure_string_keys(list) when is_list(list) do
    Enum.map(list, &ensure_string_keys/1)
  end

  defp ensure_string_keys(tuple) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> ensure_string_keys()
  end

  defp ensure_string_keys(val) when is_boolean(val) or is_nil(val), do: val
  defp ensure_string_keys(val) when is_atom(val), do: Atom.to_string(val)
  defp ensure_string_keys(val), do: val
end

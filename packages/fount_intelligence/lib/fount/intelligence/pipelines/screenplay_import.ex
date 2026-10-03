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

  alias Fount.Intelligence.Pipeline.{Definition, Stage}
  alias Fount.Intelligence.Pipelines.{Cast, Identity, Locations, PrintedText, Questions}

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
end

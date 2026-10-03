defmodule Fount.Intelligence.Pipelines.Cast do
  @moduledoc """
  Cast & Character classification pipeline.

  Extracts syntax cues losslessly from the screenplay AST, groups them into bounded
  scene packs, classifies them via System One frontline batching, targets ambiguous
  cues with Inference, and deterministically assembles canonical characters and speaker occurrences.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Definition, Stage}
  alias Fount.Intelligence.Pipelines.Questions

  @doc "Builds the Cast pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :cast_pipeline,
      version: 1,
      name: "Screenplay Cast & Cue Classification Pipeline",
      stages: [
        Stage.new!(
          id: :extract_candidates,
          type: :deterministic,
          handler: &__MODULE__.extract_candidates/3
        ),
        Stage.new!(
          id: :pack_candidates,
          type: :deterministic,
          depends_on: [:extract_candidates],
          handler: &__MODULE__.pack_candidates/3,
          config: %{target_pack_size: Keyword.get(opts, :target_pack_size, 20)}
        ),
        Stage.new!(
          id: :classify_candidates,
          type: :system_one_pack,
          depends_on: [:pack_candidates],
          handler: __MODULE__,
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
          handler: __MODULE__,
          config: %{
            concurrency: Keyword.get(opts, :inference_concurrency, 4)
          }
        ),
        Stage.new!(
          id: :assemble_cast,
          type: :assembly,
          depends_on: [:extract_candidates, :classify_candidates, :resolve_candidates],
          handler: &__MODULE__.assemble_cast/3
        )
      ]
    )
  end

  # ============================================================================
  # Stage 1: Candidate Extraction
  # ============================================================================

  @doc "Extracts all character cues and structural metadata deterministically from source."
  def extract_candidates(context, _inputs, _config) do
    source_text =
      case context.source do
        binary when is_binary(binary) -> binary
        %{raw: raw} when is_binary(raw) -> raw
        other -> raise ArgumentError, "Invalid screenplay source: #{inspect(other)}"
      end

    doc = Fount.parse!(source_text)
    screenplay = Fount.Screenplay.from_document(doc, cast_resolution: :manual)
    inventory = Fount.Semantics.SourceInventory.build(screenplay)

    candidates =
      inventory.character_cues
      |> Enum.map(fn cue ->
        %{
          id: cue.element_id,
          text: cue.literal,
          extension: cue.extension,
          dual: cue.dual,
          scene_id: cue.scene_id,
          scene_ordinal: cue.scene_ordinal,
          content_span: cue.content_span,
          source_span: cue.source_span,
          evidence: cue.evidence,
          context: cue.context,
          flagged_non_character?: String.contains?(cue.literal, ":") or byte_size(cue.literal) > 35
        }
      end)

    {:ok, %{candidates: candidates, screenplay: screenplay, total_cues: length(candidates)}}
  end

  # ============================================================================
  # Stage 2: Question Packing by Scene
  # ============================================================================

  @doc "Groups candidates into scene-bounded packs for efficient System One evaluation."
  def pack_candidates(_context, inputs, config) do
    target_size =
      cond do
        is_map(config) -> Map.get(config, :target_pack_size, 20)
        is_list(config) -> Keyword.get(config, :target_pack_size, 20)
        true -> 20
      end

    candidates = inputs[:extract_candidates][:candidates]

    # Group by scene
    by_scene = Enum.group_by(candidates, & &1.scene_ordinal)

    # Chunk into packs respecting scene boundaries where possible
    packs =
      by_scene
      |> Enum.sort_by(fn {scene_num, _} -> scene_num end)
      |> Enum.flat_map(fn {scene_num, scene_cues} ->
        # If a single scene is oversized, split into multiple packs of target_size
        scene_cues
        |> Enum.chunk_every(target_size)
        |> Enum.with_index(1)
        |> Enum.map(fn {chunk, sub_idx} ->
          pack_id = "pack-s#{scene_num}-p#{sub_idx}"

          %{
            id: pack_id,
            scene_ordinal: scene_num,
            candidates: chunk,
            state: %{
              scene: scene_num,
              candidates: Enum.map(chunk, fn c -> %{id: c.id, text: c.text, ext: c.extension} end)
            }
          }
        end)
      end)

    {:ok, %{packs: packs, total_packs: length(packs)}}
  end

  # ============================================================================
  # System One Pack Handler Callbacks
  # ============================================================================

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  @impl Fount.Intelligence.Pipeline.StageHandler
  def packs(_context, inputs) do
    get_in(inputs, [:pack_candidates, :packs]) || []
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def to_pack(pack, _context) do
    {pack.state, Questions.Cast.prepared()}
  end

  # ============================================================================
  # Stage 4: Inference Targeted Resolution Callbacks
  # ============================================================================

  @impl Fount.Intelligence.Pipeline.StageHandler
  def escalated_items(_context, inputs) do
    classify_result = inputs[:classify_candidates] || %{}
    # Forward individual escalated items or candidates from escalated packs
    case Map.get(classify_result, :escalated) do
      packs when is_list(packs) ->
        Enum.flat_map(packs, fn
          %{candidates: cands} when is_list(cands) -> cands
          item -> [item]
        end)

      _ ->
        []
    end
  end

  # ============================================================================
  # Stage 5: Deterministic Cast Assembly
  # ============================================================================

  @doc "Assembles accepted and resolved candidates into canonical character entities and occurrences."
  def assemble_cast(_context, inputs, _config) do
    all_candidates = inputs[:extract_candidates][:candidates] || []
    classify = inputs[:classify_candidates] || %{}
    resolve = inputs[:resolve_candidates] || %{}

    decisions_map = Map.get(classify, :decisions, %{})
    resolved_list = Map.get(resolve, :resolved, [])
    unresolvable_list = Map.get(resolve, :unresolvable, [])

    # Index resolved overrides by candidate item ID
    resolved_by_id =
      resolved_list
      |> Enum.map(fn %{item: item, output: output} ->
        id = if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
        {id, output}
      end)
      |> Enum.reject(fn {id, _} -> is_nil(id) end)
      |> Map.new()

    unresolvable_ids =
      unresolvable_list
      |> Enum.map(fn
        %{item: item} -> if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
        item -> if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
      end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    # Determine disposition for each candidate
    candidate_decisions =
      Enum.map(all_candidates, fn candidate ->
        disposition = resolve_candidate_disposition(candidate, decisions_map, resolved_by_id)
        {candidate.id, %{candidate: candidate, disposition: disposition}}
      end)
      |> Map.new()

    # Partition into speakers vs printed text
    {character_cues, printed_cues} =
      Enum.split_with(all_candidates, fn c ->
        decision = Map.get(candidate_decisions, c.id)
        decision == nil or decision.disposition == :speaker
      end)

    # Build canonical character entities with collision-resistant IDs
    canonical_characters =
      character_cues
      |> Enum.group_by(& &1.text)
      |> Enum.map(fn {name, occurrences} ->
        entity_id = "entity:character:" <> Fount.ID.hash(name)
        first_occ = hd(occurrences)

        occ_ids =
          Enum.map(occurrences, fn occ ->
            "#{entity_id}:occ:#{occ.id}"
          end)

        %{
          entity_id: entity_id,
          display_name: name,
          occurrence_count: length(occurrences),
          occurrence_ids: occ_ids,
          evidence: first_occ.evidence,
          aliases: []
        }
      end)
      |> Enum.sort_by(& &1.occurrence_count, :desc)

    # Index entity_id by character name for occurrence linking
    entity_id_by_name = Map.new(canonical_characters, &{&1.display_name, &1.entity_id})

    # Build speaker occurrences linked to canonical entity IDs
    occurrences =
      Enum.map(character_cues, fn c ->
        entity_id = Map.get(entity_id_by_name, c.text)

        %{
          occurrence_id: "#{entity_id}:occ:#{c.id}",
          entity_id: entity_id,
          element_id: c.id,
          character_name: c.text,
          role: :speaker,
          scene_id: c.scene_id,
          scene_ordinal: c.scene_ordinal,
          evidence: c.evidence,
          extension: c.extension,
          dual: c.dual
        }
      end)

    printed_documents =
      Enum.map(printed_cues, fn c ->
        doc_entity_id = "entity:document:" <> Fount.ID.hash(c.text)

        %{
          entity_id: doc_entity_id,
          element_id: c.id,
          text: c.text,
          role: :printed_text,
          scene_id: c.scene_id,
          scene_ordinal: c.scene_ordinal,
          evidence: c.evidence
        }
      end)

    coverage_complete = MapSet.size(unresolvable_ids) == 0 and Map.get(classify, :partial_reason) == nil

    result = %{
      characters: canonical_characters,
      character_count: length(canonical_characters),
      occurrences: occurrences,
      occurrence_count: length(occurrences),
      printed_documents: printed_documents,
      printed_count: length(printed_documents),
      total_cues_processed: length(all_candidates),
      coverage: %{
        complete: coverage_complete,
        unassessed_cues: MapSet.to_list(unresolvable_ids)
      }
    }

    {:ok, result}
  end

  defp resolve_candidate_disposition(candidate, decisions_map, resolved_by_id) do
    # 1. Targeted inference override wins if available
    cond do
      Map.has_key?(resolved_by_id, candidate.id) ->
        case Map.get(resolved_by_id, candidate.id) do
          %{"role" => "printed"} -> :printed_text
          %{"role" => "direction"} -> :printed_text
          "printed" -> :printed_text
          _ -> :speaker
        end

      # 2. System One decision
      Map.has_key?(decisions_map, candidate.id) ->
        candidate_decisions = Map.get(decisions_map, candidate.id, %{})
        role_decision = Map.get(candidate_decisions, "role") || Map.get(candidate_decisions, :role)

        case role_decision do
          %{answer: %{choice: choice}} when choice in [:printed, "printed", :direction, "direction"] ->
            :printed_text

          %{answer: %{choice: choice}} when choice in [:speech, "speech"] ->
            :speaker

          _ ->
            if candidate.flagged_non_character?, do: :printed_text, else: :speaker
        end

      # 3. Fallback to syntax heuristics
      candidate.flagged_non_character? ->
        :printed_text

      true ->
        :speaker
    end
  end
end

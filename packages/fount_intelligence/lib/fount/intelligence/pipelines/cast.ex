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
  alias Fount.Screenplay
  alias Fount.Semantics.SourceInventory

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
    screenplay = Screenplay.from_document(doc, cast_resolution: :manual)
    inventory = SourceInventory.build(screenplay)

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
          flagged_non_character?:
            String.contains?(cue.literal, ":") or byte_size(cue.literal) > 35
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
              candidates:
                Enum.map(chunk, fn c ->
                  %{
                    id: c.id,
                    text: c.text,
                    ext: c.extension,
                    scene_id: c.scene_id,
                    scene_ordinal: c.scene_ordinal,
                    context: c.context,
                    evidence: c.evidence,
                    dual: c.dual
                  }
                end)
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
    questions = Questions.Cast.pack_questions(pack.candidates)
    {pack.state, questions}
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
    resolved_by_id = index_resolved_overrides(Map.get(resolve, :resolved, []))
    unresolvable_ids = collect_unresolvable_ids(Map.get(resolve, :unresolvable, []))

    grouped = partition_candidates(all_candidates, decisions_map, resolved_by_id)

    canonical_characters = build_canonical_characters(grouped.speaker)
    occurrences = build_speaker_occurrences(grouped.speaker, canonical_characters, decisions_map)
    printed_documents = build_printed_documents(grouped.printed_text)
    coverage_complete = check_coverage_complete(grouped.unresolved, unresolvable_ids, classify)

    result = %{
      characters: canonical_characters,
      character_count: length(canonical_characters),
      occurrences: occurrences,
      occurrence_count: length(occurrences),
      printed_documents: printed_documents,
      printed_count: length(printed_documents),
      direction_cues: grouped.direction,
      unresolved: grouped.unresolved,
      unresolved_count: length(grouped.unresolved),
      total_cues_processed: length(all_candidates),
      coverage: %{
        complete: coverage_complete,
        unassessed_cues:
          MapSet.to_list(unresolvable_ids) ++ Enum.map(grouped.unresolved, & &1.candidate_id)
      }
    }

    {:ok, result}
  end

  defp partition_candidates(candidates, decisions_map, resolved_by_id) do
    init = %{speaker: [], printed_text: [], direction: [], unresolved: []}

    candidates
    |> Enum.reduce(init, fn candidate, acc ->
      case resolve_candidate_disposition(candidate, decisions_map, resolved_by_id) do
        :speaker ->
          %{acc | speaker: [candidate | acc.speaker]}

        :printed_text ->
          %{acc | printed_text: [candidate | acc.printed_text]}

        :direction ->
          %{acc | direction: [candidate | acc.direction]}

        {:unresolved, reason} ->
          unres = %{
            candidate_id: candidate.id,
            text: candidate.text,
            extension: candidate.extension,
            scene_ordinal: candidate.scene_ordinal,
            reason: reason
          }

          %{acc | unresolved: [unres | acc.unresolved]}
      end
    end)
    |> Map.new(fn {k, list} -> {k, Enum.reverse(list)} end)
  end

  defp check_coverage_complete(unresolved_items, unresolvable_ids, classify) do
    Enum.empty?(unresolved_items) and
      MapSet.size(unresolvable_ids) == 0 and
      Map.get(classify, :partial_reason) == nil
  end

  defp index_resolved_overrides(resolved_list) do
    resolved_list
    |> Enum.map(fn %{item: item, output: output} ->
      id = if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
      {id, output}
    end)
    |> Enum.reject(fn {id, _} -> is_nil(id) end)
    |> Map.new()
  end

  defp collect_unresolvable_ids(unresolvable_list) do
    unresolvable_list
    |> Enum.map(fn
      %{item: item} -> if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
      item -> if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
    end)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp build_canonical_characters(character_cues) do
    character_cues
    |> Enum.group_by(& &1.text)
    |> Enum.map(fn {name, occurrences} ->
      entity_id = "entity:character:" <> Fount.ID.hash(name)
      first_occ = hd(occurrences)
      occ_ids = Enum.map(occurrences, &"#{entity_id}:occ:#{&1.id}")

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
  end

  defp build_speaker_occurrences(character_cues, canonical_characters, decisions_map) do
    entity_id_by_name = Map.new(canonical_characters, &{&1.display_name, &1.entity_id})

    Enum.map(character_cues, fn c ->
      build_single_occurrence(c, Map.get(entity_id_by_name, c.text), decisions_map)
    end)
  end

  defp build_single_occurrence(c, entity_id, decisions_map) do
    cand_decisions = Map.get(decisions_map, c.id, %{})
    ext = c.extension || ""
    presence = resolve_presence(cand_decisions, ext)
    delivery = resolve_delivery(cand_decisions, ext)

    %{
      occurrence_id: "#{entity_id}:occ:#{c.id}",
      entity_id: entity_id,
      element_id: c.id,
      character_name: c.text,
      role: :speaker,
      presence: presence,
      delivery: delivery,
      scene_id: c.scene_id,
      scene_ordinal: c.scene_ordinal,
      evidence: c.evidence,
      extension: c.extension,
      dual: c.dual
    }
  end

  defp resolve_presence(cand_decisions, ext) do
    physical_dec = Map.get(cand_decisions, "physical") || Map.get(cand_decisions, :physical)
    is_os_or_vo = String.contains?(ext, "O.S.") or String.contains?(ext, "V.O.")

    cond do
      match?(%{outcome: :confident_no}, physical_dec) ->
        false

      low_physical_confidence?(physical_dec) ->
        false

      is_os_or_vo ->
        false

      true ->
        true
    end
  end

  defp low_physical_confidence?(%{answer: %{noul: noul}}) when is_number(noul) and noul <= 0.2, do: true
  defp low_physical_confidence?(_), do: false

  defp resolve_delivery(cand_decisions, ext) do
    delivery_dec = Map.get(cand_decisions, "delivery") || Map.get(cand_decisions, :delivery)

    case delivery_dec do
      %{answer: %{choice: choice}} when choice in [:direct, "direct"] -> :direct
      %{answer: %{choice: choice}} when choice in [:off_screen, "off_screen"] -> :off_screen
      %{answer: %{choice: choice}} when choice in [:voice_over, "voice_over"] -> :voice_over
      %{answer: %{choice: choice}} when choice in [:filtered, "filtered"] -> :filtered
      _ -> fallback_delivery(ext)
    end
  end

  defp fallback_delivery(ext) do
    cond do
      String.contains?(ext, "O.S.") -> :off_screen
      String.contains?(ext, "V.O.") -> :voice_over
      true -> :direct
    end
  end

  defp build_printed_documents(printed_cues) do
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
  end

  defp resolve_candidate_disposition(candidate, decisions_map, resolved_by_id) do
    cond do
      Map.has_key?(resolved_by_id, candidate.id) ->
        disposition_from_override(Map.get(resolved_by_id, candidate.id))

      Map.has_key?(decisions_map, candidate.id) ->
        candidate_decisions = Map.get(decisions_map, candidate.id, %{})

        role_decision =
          Map.get(candidate_decisions, "role") || Map.get(candidate_decisions, :role)

        disposition_from_decision(role_decision, candidate)

      candidate.flagged_non_character? ->
        :printed_text

      true ->
        {:unresolved, :unassessed_candidate}
    end
  end

  defp disposition_from_override(%{"role" => role}) when role in ["printed", :printed],
    do: :printed_text

  defp disposition_from_override(%{"role" => role}) when role in ["direction", :direction],
    do: :direction

  defp disposition_from_override(%{"role" => role}) when role in ["speech", :speech],
    do: :speaker

  defp disposition_from_override("printed"), do: :printed_text
  defp disposition_from_override("direction"), do: :direction
  defp disposition_from_override("speech"), do: :speaker

  defp disposition_from_override(%{role: role}) when role in [:printed, "printed"],
    do: :printed_text

  defp disposition_from_override(%{role: role}) when role in [:direction, "direction"],
    do: :direction

  defp disposition_from_override(%{role: role}) when role in [:speech, "speech"],
    do: :speaker

  defp disposition_from_override(_), do: :speaker

  defp disposition_from_decision(%{outcome: :act, answer: %{choice: c}}, _candidate)
       when c in [:printed, "printed"],
       do: :printed_text

  defp disposition_from_decision(%{outcome: :act, answer: %{choice: c}}, _candidate)
       when c in [:direction, "direction"],
       do: :direction

  defp disposition_from_decision(%{outcome: :act, answer: %{choice: c}}, _candidate)
       when c in [:speech, "speech"],
       do: :speaker

  defp disposition_from_decision(%{outcome: :confident_yes, answer: %{choice: c}}, _candidate)
       when c in [:speech, "speech"],
       do: :speaker

  defp disposition_from_decision(%{outcome: :ambiguous}, _candidate),
    do: {:unresolved, :ambiguous_role}

  defp disposition_from_decision(%{outcome: outcome}, _candidate)
       when outcome in [:review, :escalate],
       do: {:unresolved, :unresolved_role_decision}

  defp disposition_from_decision(%{answer: %{choice: c}}, _candidate)
       when c in [:printed, "printed"],
       do: :printed_text

  defp disposition_from_decision(%{answer: %{choice: c}}, _candidate)
       when c in [:speech, "speech"],
       do: :speaker

  defp disposition_from_decision(nil, %{flagged_non_character?: true}), do: :printed_text
  defp disposition_from_decision(nil, _candidate), do: {:unresolved, :unassessed_candidate}
  defp disposition_from_decision(_, _candidate), do: {:unresolved, :missing_decision}
end

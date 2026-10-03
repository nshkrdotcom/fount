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
    source_text = extract_source_text(context.source)
    doc = Fount.parse!(source_text)
    screenplay = Screenplay.from_document(doc, cast_resolution: :manual)
    inventory = SourceInventory.build(screenplay)
    elements_by_id = screenplay.index.by_id

    candidates =
      Enum.map(inventory.character_cues, &build_candidate(&1, screenplay, elements_by_id))

    {:ok, %{candidates: candidates, screenplay: screenplay, total_cues: length(candidates)}}
  end

  defp extract_source_text(binary) when is_binary(binary), do: binary
  defp extract_source_text(%{raw: raw}) when is_binary(raw), do: raw

  defp extract_source_text(other),
    do: raise(ArgumentError, "Invalid screenplay source: #{inspect(other)}")

  defp build_candidate(cue, screenplay, elements_by_id) do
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
      scene_heading: extract_scene_heading(screenplay, cue, elements_by_id),
      dialogue: extract_dialogue(screenplay, cue, elements_by_id),
      adjacent_action: extract_adjacent_action(cue, elements_by_id),
      flagged_non_character?:
        String.contains?(cue.literal, ":") or byte_size(cue.literal) > 35
    }
  end

  defp extract_scene_heading(screenplay, cue, elements_by_id) do
    with %{heading_id: heading_id} <- Fount.Query.scene_for(screenplay, cue.element_id),
         %{text: text} when is_binary(text) <- Map.get(elements_by_id, heading_id) do
      text
    else
      _ -> nil
    end
  end

  defp extract_dialogue(screenplay, cue, elements_by_id) do
    case Fount.Query.block_for(screenplay, cue.element_id) do
      %{body_ids: body_ids} when is_list(body_ids) ->
        body_ids
        |> Enum.map(&Map.get(elements_by_id, &1))
        |> Enum.filter(&(&1 && &1.type == :dialogue))
        |> Enum.map_join(" ", &(&1.text || ""))
        |> truncate_text()

      _ ->
        nil
    end
  end

  defp extract_adjacent_action(cue, elements_by_id) do
    Enum.find_value(cue.context, nil, fn
      %{type: "action", element_id: el_id} ->
        case Map.get(elements_by_id, el_id) do
          %{text: text} when is_binary(text) and text != "" -> truncate_text(text)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp truncate_text(""), do: nil
  defp truncate_text(text), do: String.slice(text, 0, 500)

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
                    dual: c.dual,
                    scene_heading: Map.get(c, :scene_heading),
                    dialogue: Map.get(c, :dialogue),
                    adjacent_action: Map.get(c, :adjacent_action)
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
    all_candidates = get_in(inputs, [:extract_candidates, :candidates]) || []
    classify_result = inputs[:classify_candidates] || %{}

    if Enum.empty?(all_candidates) do
      fallback_escalated_packs(classify_result)
    else
      filter_unsettled_candidates(all_candidates, classify_result)
    end
  end

  defp filter_unsettled_candidates(candidates, classify_result) do
    decisions = Map.get(classify_result, :decisions, %{})
    Enum.filter(candidates, &candidate_needs_inference?(&1, decisions))
  end

  defp candidate_needs_inference?(cand, decisions) do
    cand_id = to_string(cand.id)
    cand_decisions = Map.get(decisions, cand_id, %{})
    role_dec = Map.get(cand_decisions, "role") || Map.get(cand_decisions, :role)

    case role_dec do
      %{outcome: outcome} when outcome in [:act, :confident_yes, :confident_no] -> false
      _ -> true
    end
  end

  defp fallback_escalated_packs(classify_result) do
    case Map.get(classify_result, :escalated) do
      packs when is_list(packs) -> Enum.flat_map(packs, &extract_escalated_pack_items/1)
      _ -> []
    end
  end

  defp extract_escalated_pack_items(%{candidates: cands}) when is_list(cands), do: cands
  defp extract_escalated_pack_items(item), do: [item]

  # ============================================================================
  # Stage 5: Deterministic Cast Assembly
  # ============================================================================

  @doc "Assembles accepted and resolved candidates into canonical character entities and occurrences."
  def assemble_cast(_context, inputs, _config) do
    all_candidates = get_in(inputs, [:extract_candidates, :candidates]) || []
    classify = inputs[:classify_candidates] || %{}
    resolve = inputs[:resolve_candidates] || %{}

    decisions_map = Map.get(classify, :decisions, %{})
    resolved_by_id = index_resolved_overrides(Map.get(resolve, :resolved, []))
    unresolvable_ids = collect_unresolvable_ids(Map.get(resolve, :unresolvable, []))

    grouped = partition_candidates(all_candidates, decisions_map, resolved_by_id)

    canonical_characters = build_canonical_characters(grouped.speaker)

    occurrences =
      build_speaker_occurrences(
        grouped.speaker,
        canonical_characters,
        decisions_map,
        resolved_by_id
      )

    printed_documents = build_printed_documents(grouped.printed_text)

    coverage_complete =
      check_coverage_complete(grouped.unresolved, unresolvable_ids, occurrences, classify)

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
          Enum.uniq(
            MapSet.to_list(unresolvable_ids) ++ Enum.map(grouped.unresolved, & &1.candidate_id)
          )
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
            candidate_id: Map.get(candidate, :id) || Map.get(candidate, "id"),
            text: Map.get(candidate, :text) || Map.get(candidate, "text"),
            extension: Map.get(candidate, :extension),
            scene_ordinal: Map.get(candidate, :scene_ordinal),
            reason: reason
          }

          %{acc | unresolved: [unres | acc.unresolved]}
      end
    end)
    |> Map.new(fn {k, list} -> {k, Enum.reverse(list)} end)
  end

  defp check_coverage_complete(unresolved_items, unresolvable_ids, occurrences, classify) do
    Enum.empty?(unresolved_items) and
      MapSet.size(unresolvable_ids) == 0 and
      Map.get(classify, :partial_reason) == nil and
      Enum.all?(occurrences, fn occ ->
        occ.presence != nil and occ.delivery != nil
      end)
  end

  defp index_resolved_overrides(resolved_list) do
    resolved_list
    |> Enum.map(fn
      %{item: %{id: id}, output: out} -> {to_string(id), out}
      %{item: %{"id" => id}, output: out} -> {to_string(id), out}
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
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
    |> Enum.group_by(fn c -> Map.get(c, :text) || Map.get(c, "text") end)
    |> Enum.map(fn {name, occurrences} ->
      entity_id = "entity:character:" <> Fount.ID.hash(name)
      first_occ = hd(occurrences)

      occ_ids =
        Enum.map(
          occurrences,
          &"#{entity_id}:occ:#{Map.get(&1, :id) || Map.get(&1, "id")}"
        )

      %{
        entity_id: entity_id,
        display_name: name,
        occurrence_count: length(occurrences),
        occurrence_ids: occ_ids,
        evidence: Map.get(first_occ, :evidence),
        aliases: []
      }
    end)
    |> Enum.sort_by(& &1.occurrence_count, :desc)
  end

  defp build_speaker_occurrences(
         character_cues,
         canonical_characters,
         decisions_map,
         resolved_by_id
       ) do
    entity_id_by_name = Map.new(canonical_characters, &{&1.display_name, &1.entity_id})

    Enum.map(character_cues, fn c ->
      c_text = Map.get(c, :text) || Map.get(c, "text") || ""

      build_single_occurrence(
        c,
        Map.get(entity_id_by_name, c_text),
        decisions_map,
        resolved_by_id
      )
    end)
  end

  defp build_single_occurrence(c, entity_id, decisions_map, resolved_by_id) do
    c_id = Map.get(c, :id) || Map.get(c, "id")
    cand_decisions = Map.get(decisions_map, c_id, %{})
    override = Map.get(resolved_by_id, c_id, %{})
    ext = Map.get(c, :extension) || ""
    presence = resolve_presence(cand_decisions, ext, override)
    delivery = resolve_delivery(cand_decisions, ext, override, presence)

    %{
      occurrence_id: "#{entity_id}:occ:#{c_id}",
      entity_id: entity_id,
      element_id: c_id,
      character_name: Map.get(c, :text) || Map.get(c, "text") || "",
      role: :speaker,
      presence: presence,
      delivery: delivery,
      scene_id: Map.get(c, :scene_id),
      scene_ordinal: Map.get(c, :scene_ordinal),
      evidence: Map.get(c, :evidence),
      extension: Map.get(c, :extension),
      dual: Map.get(c, :dual)
    }
  end

  defp resolve_presence(cand_decisions, ext, override) do
    case extract_override_presence(override) do
      pres when is_boolean(pres) -> pres
      _ -> resolve_inferred_presence(cand_decisions, ext)
    end
  end

  defp extract_override_presence(override) when is_map(override) do
    cond do
      Map.has_key?(override, "presence") -> Map.get(override, "presence")
      Map.has_key?(override, :presence) -> Map.get(override, :presence)
      Map.has_key?(override, "physical_presence") -> Map.get(override, "physical_presence")
      Map.has_key?(override, :physical_presence) -> Map.get(override, :physical_presence)
      true -> nil
    end
  end

  defp extract_override_presence(_), do: nil

  defp resolve_inferred_presence(cand_decisions, ext) do
    physical_dec = Map.get(cand_decisions, "physical") || Map.get(cand_decisions, :physical)
    is_os_or_vo = String.contains?(ext, "O.S.") or String.contains?(ext, "V.O.")

    cond do
      affirmative_physical?(physical_dec) -> true
      match?(%{outcome: :confident_no}, physical_dec) -> false
      low_physical_confidence?(physical_dec) -> false
      is_os_or_vo -> false
      true -> nil
    end
  end

  defp affirmative_physical?(%{outcome: outcome, answer: %{choice: c}})
       when outcome in [:act, :confident_yes] and c in [true, "true", :yes, "yes"],
       do: true

  defp affirmative_physical?(%{outcome: outcome, answer: %{noul: noul}})
       when outcome in [:act, :confident_yes] and is_number(noul) and noul >= 0.8,
       do: true

  defp affirmative_physical?(%{outcome: outcome}) when outcome in [:act, :confident_yes],
       do: true

  defp affirmative_physical?(_), do: false

  defp low_physical_confidence?(%{answer: %{noul: noul}}) when is_number(noul) and noul <= 0.2,
    do: true

  defp low_physical_confidence?(_), do: false

  defp resolve_delivery(cand_decisions, ext, override, presence) do
    case normalize_override_delivery(override) do
      del when not is_nil(del) ->
        del

      nil ->
        delivery_dec = Map.get(cand_decisions, "delivery") || Map.get(cand_decisions, :delivery)
        resolve_decision_delivery(delivery_dec, ext, presence)
    end
  end

  defp normalize_override_delivery(override) when is_map(override) do
    case override["delivery"] || override[:delivery] do
      d when d in [:direct, "direct"] -> :direct
      d when d in [:off_screen, "off_screen"] -> :off_screen
      d when d in [:voice_over, "voice_over"] -> :voice_over
      d when d in [:filtered, "filtered"] -> :filtered
      _ -> nil
    end
  end

  defp normalize_override_delivery(_), do: nil

  defp resolve_decision_delivery(%{outcome: outcome, answer: %{choice: choice}}, _ext, _presence)
       when outcome in [:act, :confident_yes] do
    case choice do
      c when c in [:direct, "direct"] -> :direct
      c when c in [:off_screen, "off_screen"] -> :off_screen
      c when c in [:voice_over, "voice_over"] -> :voice_over
      c when c in [:filtered, "filtered"] -> :filtered
      _ -> nil
    end
  end

  defp resolve_decision_delivery(_dec, ext, presence), do: fallback_delivery(ext, presence)

  defp fallback_delivery(ext, presence) do
    cond do
      String.contains?(ext, "O.S.") -> :off_screen
      String.contains?(ext, "V.O.") -> :voice_over
      presence == true -> :direct
      presence == false -> :off_screen
      true -> nil
    end
  end

  defp build_printed_documents(printed_cues) do
    Enum.map(printed_cues, fn c ->
      c_text = Map.get(c, :text) || Map.get(c, "text") || ""
      c_id = Map.get(c, :id) || Map.get(c, "id")
      doc_entity_id = "entity:document:" <> Fount.ID.hash(c_text)

      %{
        entity_id: doc_entity_id,
        element_id: c_id,
        text: c_text,
        role: :printed_text,
        scene_id: Map.get(c, :scene_id),
        scene_ordinal: Map.get(c, :scene_ordinal),
        evidence: Map.get(c, :evidence)
      }
    end)
  end

  defp resolve_candidate_disposition(candidate, decisions_map, resolved_by_id) do
    c_id = Map.get(candidate, :id) || Map.get(candidate, "id")

    cond do
      Map.has_key?(resolved_by_id, c_id) ->
        disposition_from_override(Map.get(resolved_by_id, c_id))

      Map.has_key?(decisions_map, c_id) ->
        candidate_decisions = Map.get(decisions_map, c_id, %{})

        role_decision =
          Map.get(candidate_decisions, "role") || Map.get(candidate_decisions, :role)

        disposition_from_decision(role_decision, candidate)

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

  defp disposition_from_override(%{"role" => role}) when role in ["ambiguous", :ambiguous],
    do: {:unresolved, :ambiguous_role}

  defp disposition_from_override("printed"), do: :printed_text
  defp disposition_from_override("direction"), do: :direction
  defp disposition_from_override("speech"), do: :speaker

  defp disposition_from_override(%{role: role}) when role in [:printed, "printed"],
    do: :printed_text

  defp disposition_from_override(%{role: role}) when role in [:direction, "direction"],
    do: :direction

  defp disposition_from_override(%{role: role}) when role in [:speech, "speech"],
    do: :speaker

  defp disposition_from_override(%{role: role}) when role in [:ambiguous, "ambiguous"],
    do: {:unresolved, :ambiguous_role}

  defp disposition_from_override(_), do: {:unresolved, :unsupported_role_override}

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

  defp disposition_from_decision(nil, _candidate), do: {:unresolved, :unassessed_candidate}
  defp disposition_from_decision(_, _candidate), do: {:unresolved, :missing_decision}
end

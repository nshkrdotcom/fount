defmodule Fount.Intelligence.Pipelines.PrintedText do
  @moduledoc """
  Printed Text, Props & Non-Character Entities Pipeline.

  Extracts on-screen printed text (inserts, title cards, chyrons, legal documents,
  action inserts) and key props/organizations from screenplay elements,
  attaching exact source evidence and scene references.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Context, Definition, Stage}
  alias Fount.Intelligence.Pipelines.Questions

  @insert_regex ~r/^(TITLE\s+CARD|TITLE|INSERT(?:\s*-\s*|\s*:\s*)?|ON\s+SCREEN|CHYRON|SUPER|ON\s+THE\s+TRANSCRIPT|ON\s+[A-Z0-9\s']+\s+PAGE)(?:[:\s-]+|\s*:\s*|\s*-\s*)(.*)$/i

  @doc "Builds the PrintedText and non-character entities pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :printed_text_pipeline,
      version: 2,
      name: "Screenplay Printed Text & Non-Character Entities Pipeline",
      stages: [
        Stage.new!(
          id: :extract_non_characters,
          type: :deterministic,
          handler: &__MODULE__.extract_non_characters/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :classify_entities,
          type: :system_one_pack,
          depends_on: [:extract_non_characters],
          handler: __MODULE__,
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
          handler: &__MODULE__.assemble_entities/3
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Stage 1: Extract Non-Character Candidates
  # ============================================================================

  @doc "Extracts printed text cues, inserts, and entity candidates from screenplay elements."
  def extract_non_characters(context, inputs, _config) do
    screenplay = Context.screenplay(context)

    scenes_by_heading_id =
      screenplay.ir.scenes
      |> Enum.with_index(1)
      |> Map.new(fn {scene, idx} -> {scene.heading_id, {scene, idx}} end)

    elements = screenplay.ir.elements
    total_elements = length(elements)

    {candidates, _} =
      elements
      |> Enum.with_index()
      |> Enum.reduce({[], {nil, 0}}, fn item, acc_state ->
        process_element(
          item,
          acc_state,
          scenes_by_heading_id,
          screenplay,
          elements,
          total_elements
        )
      end)

    candidates = filter_reviewed_cues(candidates, inputs[:assemble_cast], screenplay)
    {:ok, %{candidates: Enum.reverse(candidates), total_candidates: length(candidates)}}
  end

  defp filter_reviewed_cues(candidates, nil, _screenplay), do: candidates

  defp filter_reviewed_cues(candidates, cast, screenplay) do
    cast_cues =
      Map.get(cast, :printed_documents, []) ++
        Map.get(cast, :non_person_cues, [])

    accepted = MapSet.new(Enum.map(cast_cues, & &1.element_id))

    candidates =
      Enum.filter(candidates, fn c ->
        c.type != :printed_cue or MapSet.member?(accepted, c.element_id)
      end)

    existing =
      MapSet.new(
        Enum.map(candidates, fn c ->
          span = c.content_span || c.source_span
          {c.element_id, span && span.byte_start, span && span.byte_end}
        end)
      )

    {additions, _} =
      cast_cues
      |> Enum.reduce({[], existing}, fn cue, {acc, seen_keys} ->
        c = reviewed_printed_candidate(cue, screenplay)
        span = c.content_span || c.source_span
        key = {c.element_id, span && span.byte_start, span && span.byte_end}

        if MapSet.member?(seen_keys, key) do
          {acc, seen_keys}
        else
          {[c | acc], MapSet.put(seen_keys, key)}
        end
      end)

    Enum.reverse(additions) ++ candidates
  end

  defp reviewed_printed_candidate(cue, screenplay) do
    elem = Map.fetch!(screenplay.index.by_id, cue.element_id)
    cue_text = resolve_cue_text(elem, cue)
    span = resolve_cue_span(cue, elem, screenplay)

    %{
      id: reviewed_candidate_id(elem.id, span, cue_text),
      type: reviewed_candidate_type(elem.type),
      text: cue_text,
      payload_text: reviewed_payload(elem, screenplay),
      clean_text: fallback_clean_text(cue_text),
      element_id: elem.id,
      scene_ordinal: Map.get(cue, :scene_ordinal) || Map.get(cue, "scene_ordinal", 1),
      scene_context: Map.get(cue, :scene_heading) || Map.get(cue, "scene_heading"),
      source_span: span,
      content_span: span
    }
  end

  defp reviewed_candidate_id(elem_id, span, cue_text) do
    s = (span && span.byte_start) || 0
    e = (span && span.byte_end) || 0
    "printed_cand:#{elem_id}:#{s}_#{e}:reviewed_#{Fount.ID.hash(cue_text)}"
  end

  defp reviewed_candidate_type(:character), do: :printed_cue
  defp reviewed_candidate_type(_), do: :action_insert

  defp reviewed_payload(%{type: :character, id: id}, screenplay) do
    elements = screenplay.ir.elements
    index = Enum.find_index(elements, &(&1.id == id))
    next_dialogue_payload(elements, index, length(elements))
  end

  defp reviewed_payload(_elem, _screenplay), do: nil

  defp fallback_clean_text(text) do
    clean = clean_marker_text(text)
    if clean != "", do: clean, else: text
  end

  defp resolve_cue_text(elem, cue) do
    get_in(cue, [:evidence, :quote]) || get_in(cue, ["evidence", "quote"]) || cue[:text] ||
      cue["text"] || elem.text
  end

  defp resolve_cue_span(cue, elem, screenplay) do
    elem_span = elem.content_span || elem.source_span

    case cue_byte_range(cue) do
      {s, e} ->
        if valid_cue_range?(s, e, elem_span, screenplay) do
          build_cue_span(s, e, elem)
        else
          elem_span
        end

      nil ->
        elem_span
    end
  end

  defp valid_cue_range?(s, e, elem_span, screenplay) do
    source_len = screenplay_source_len(screenplay)

    s >= 0 and e > s and
      (source_len == 0 or e <= source_len) and
      within_element_bounds?(s, e, elem_span)
  end

  defp screenplay_source_len(%{source: s}) when is_binary(s), do: byte_size(s)
  defp screenplay_source_len(_), do: 0

  defp within_element_bounds?(_s, _e, nil), do: true
  defp within_element_bounds?(s, e, span), do: s >= span.byte_start and e <= span.byte_end

  defp build_cue_span(s, e, elem) do
    line = if elem.source_span, do: elem.source_span.line_start, else: 1

    %Fount.Source.Span{
      byte_start: s,
      byte_end: e,
      line_start: line,
      column_start: nil,
      line_end: line,
      column_end: nil
    }
  end

  defp cue_byte_range(%{evidence: %{byte_start: s, byte_end: e}})
       when is_integer(s) and is_integer(e),
       do: {s, e}

  defp cue_byte_range(%{"evidence" => %{"byte_start" => s, "byte_end" => e}})
       when is_integer(s) and is_integer(e),
       do: {s, e}

  defp cue_byte_range(_), do: nil

  defp scene_context_string(nil, _screenplay, _ord), do: nil

  defp scene_context_string(scene, screenplay, ord) do
    cond do
      is_map(screenplay) && is_map(screenplay.index) && is_map(screenplay.index.by_id) &&
          Map.has_key?(screenplay.index.by_id, scene.heading_id) ->
        screenplay.index.by_id[scene.heading_id].text

      is_binary(Map.get(scene, :heading_text)) ->
        scene.heading_text

      is_binary(Map.get(scene, :name)) ->
        scene.name

      true ->
        "SCENE #{ord}"
    end
  end

  defp process_element(
         {%{type: :scene_heading} = elem, _idx},
         {acc, {_curr_scene, curr_ord}},
         scenes_by_heading_id,
         _screenplay,
         _elements,
         _total
       ) do
    {scene, ord} = Map.get(scenes_by_heading_id, elem.id, {nil, curr_ord + 1})
    {acc, {scene, ord}}
  end

  defp process_element(
         {%{type: :character} = elem, idx},
         {acc, {curr_scene, curr_ord}},
         _scenes,
         screenplay,
         elements,
         total
       ) do
    text = elem.text |> Context.admissible_text() |> String.trim()

    if printed_cue?(text) do
      scene_ctx = scene_context_string(curr_scene, screenplay, curr_ord)

      candidate =
        build_printed_candidate(
          elem,
          text,
          next_dialogue_payload(elements, idx, total),
          curr_ord,
          scene_ctx
        )

      {[candidate | acc], {curr_scene, curr_ord}}
    else
      {acc, {curr_scene, curr_ord}}
    end
  end

  defp process_element(
         {%{type: :centered} = elem, _idx},
         {acc, {curr_scene, curr_ord}},
         _scenes,
         screenplay,
         _elements,
         _total
       ) do
    text = elem.text |> Context.admissible_text() |> String.trim()

    if text == "" do
      {acc, {curr_scene, curr_ord}}
    else
      scene_ctx = scene_context_string(curr_scene, screenplay, curr_ord)
      clean = clean_marker_text(text)
      clean = if clean != "", do: clean, else: text

      candidate = %{
        id: "printed_cand:#{elem.id}:centered",
        type: :centered_title,
        text: text,
        payload_text: text,
        clean_text: clean,
        element_id: elem.id,
        scene_ordinal: curr_ord,
        scene_context: scene_ctx,
        source_span: elem.source_span,
        content_span: elem.content_span
      }

      {[candidate | acc], {curr_scene, curr_ord}}
    end
  end

  defp process_element(
         {%{type: :action} = elem, _idx},
         {acc, {curr_scene, curr_ord}},
         _scenes,
         screenplay,
         _elements,
         _total
       ) do
    scene_ctx = scene_context_string(curr_scene, screenplay, curr_ord)
    action_candidates = extract_action_candidates(elem, curr_ord, scene_ctx)
    {Enum.reverse(action_candidates) ++ acc, {curr_scene, curr_ord}}
  end

  defp process_element(_other, acc_state, _scenes, _screenplay, _elements, _total), do: acc_state

  defp build_printed_candidate(elem, text, payload_text, curr_ord, scene_ctx) do
    clean = clean_marker_text(text)
    clean = if clean != "", do: clean, else: text

    %{
      id: "printed_cand:#{elem.id}:cue",
      type: :printed_cue,
      text: text,
      payload_text: payload_text,
      clean_text: clean,
      element_id: elem.id,
      scene_ordinal: curr_ord,
      scene_context: scene_ctx,
      source_span: elem.source_span,
      content_span: elem.content_span
    }
  end

  defp next_dialogue_payload(elements, idx, total_elements) when idx + 1 < total_elements do
    case Enum.at(elements, idx + 1) do
      %{type: :dialogue, text: t} -> String.trim(t)
      _ -> nil
    end
  end

  defp next_dialogue_payload(_elements, _idx, _total_elements), do: nil

  defp printed_cue?(text) do
    upper = String.trim(String.upcase(text))
    String.ends_with?(upper, ":") or Regex.match?(@insert_regex, upper)
  end

  defp extract_action_candidates(elem, scene_ord, scene_ctx) do
    raw = (elem.raw_text || elem.text) |> Context.admissible_text()
    base_span = elem.source_span || elem.content_span
    base_start = if base_span, do: base_span.byte_start, else: 0
    base_line = if base_span, do: base_span.line_start, else: 1

    matches = Regex.scan(~r/([^\r\n]+)(\r\n|\n|\r)?/, raw, return: :index)

    matches
    |> Enum.with_index()
    |> Enum.flat_map(fn {[{_, _}, {line_start, line_len} | _], line_idx} ->
      line = binary_part(raw, line_start, line_len)
      trimmed = String.trim(line)
      lead_ws = leading_whitespace_bytes(line, trimmed)
      exact_start = base_start + line_start + lead_ws
      exact_end = exact_start + byte_size(trimmed)
      exact_line = base_line + line_idx

      parse_action_line(
        trimmed,
        exact_start,
        exact_end,
        exact_line,
        line_idx,
        elem,
        scene_ord,
        scene_ctx
      )
    end)
  end

  defp leading_whitespace_bytes(line, trimmed) do
    case :binary.match(line, trimmed) do
      {pos, _} -> pos
      :nomatch -> 0
    end
  end

  defp parse_action_line(
         trimmed,
         line_start,
         _line_end,
         line_num,
         line_idx,
         elem,
         scene_ord,
         scene_ctx
       ) do
    # Account for Fountain forced-action prefix '!' while preserving exact source offset
    {work_trimmed, start_offset} =
      if String.starts_with?(trimmed, "!") do
        unbanged = String.slice(trimmed, 1..-1//1)
        lead = leading_whitespace_bytes(unbanged, String.trim_leading(unbanged))
        {String.trim_leading(unbanged), 1 + lead}
      else
        {trimmed, 0}
      end

    exact_start = line_start + start_offset
    exact_end = exact_start + byte_size(work_trimmed)

    case Regex.run(@insert_regex, work_trimmed) do
      [_, marker, payload] ->
        clean_payload = String.trim(payload)

        clean_name =
          if clean_payload != "",
            do: clean_marker_text(clean_payload),
            else: clean_marker_text(marker)

        clean_name = if clean_name != "", do: clean_name, else: clean_marker_text(work_trimmed)

        if clean_name == "" do
          []
        else
          span = %Fount.Source.Span{
            byte_start: exact_start,
            byte_end: exact_end,
            line_start: line_num,
            column_start: nil,
            line_end: line_num,
            column_end: nil
          }

          [
            %{
              id: "printed_cand:#{elem.id}:line_#{line_idx}",
              type: :action_insert,
              marker: String.trim(marker),
              text: work_trimmed,
              payload_text: clean_payload,
              clean_text: clean_name,
              element_id: elem.id,
              line_index: line_idx,
              scene_ordinal: scene_ord,
              scene_context: scene_ctx,
              source_span: span,
              content_span: span
            }
          ]
        end

      _ ->
        []
    end
  end

  @doc "Strips presentation prefixes and trailing colons to yield a uniform clean entity key."
  def clean_marker_text(text) when is_binary(text) do
    text
    |> String.replace(
      ~r/^(TITLE\s+CARD|TITLE|INSERT|ON\s+SCREEN|CHYRON|SUPER|ON\s+THE\s+TRANSCRIPT|ON\s+[A-Z0-9\s']+\s+PAGE)(?:[:\s-]+|\s*:\s*|\s*-\s*)/i,
      ""
    )
    |> String.trim_leading("-")
    |> String.trim_trailing(":")
    |> String.trim()
  end

  def clean_marker_text(_), do: ""

  # ============================================================================
  # StageHandler Pack Callbacks
  # ============================================================================

  @impl Fount.Intelligence.Pipeline.StageHandler
  def packs(_context, inputs) do
    candidates = get_in(inputs, [:extract_non_characters, :candidates]) || []

    Enum.map(candidates, fn cand ->
      %{
        id: cand.id,
        candidates: [cand],
        candidate: cand,
        state: %{
          id: cand.id,
          candidate_id: cand.id,
          text: Map.get(cand, :text, ""),
          clean_text: Map.get(cand, :clean_text, ""),
          payload_text: Map.get(cand, :payload_text),
          scene_ordinal: Map.get(cand, :scene_ordinal, 1),
          scene_context: Map.get(cand, :scene_context),
          evidence: %{
            element_id: Map.get(cand, :element_id),
            source_span: Map.get(cand, :source_span),
            content_span: Map.get(cand, :content_span)
          },
          type: Map.get(cand, :type, :unknown)
        }
      }
    end)
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def to_pack(pack, _context) do
    questions = Questions.PrintedText.candidate_questions(pack.candidate)
    {pack.state, questions}
  end

  # ============================================================================
  # Stage 2: Classify Entities (Requires System One)
  # ============================================================================

  @doc "Requires System One execution; deterministic fallback is not permitted."
  def classify_entities(_context, _inputs, _config) do
    {:error, :system_one_required}
  end

  # ============================================================================
  # Stage 3: Assemble Entities
  # ============================================================================

  @doc "Assembles classified items into deduplicated canonical entities with linked occurrences."
  def assemble_entities(_context, inputs, _config) do
    candidates =
      get_in(inputs, [:extract_non_characters, :candidates]) ||
        get_in(inputs, [:classify_entities, :classified]) ||
        []

    decisions = get_in(inputs, [:classify_entities, :decisions]) || %{}

    {accepted_items, unassessed, excluded} =
      Enum.reduce(candidates, {[], [], []}, fn cand, {acc_acc, acc_unass, acc_excl} ->
        case evaluate_candidate_item(cand, decisions) do
          {:ok, item} ->
            {[item | acc_acc], acc_unass, acc_excl}

          {:excluded, reason} ->
            {acc_acc, acc_unass, [%{candidate: cand, reason: reason} | acc_excl]}

          {:unresolved, reason} ->
            {acc_acc, [%{candidate: cand, reason: reason} | acc_unass], acc_excl}
        end
      end)

    grouped =
      accepted_items
      |> Enum.with_index(1)
      |> Enum.group_by(fn {item, _idx} ->
        {item.kind, String.trim(String.upcase(item.clean_text))}
      end)

    canonical_entities = build_canonical_entities(grouped)
    occurrences = build_occurrences(grouped)

    by_kind = Enum.group_by(canonical_entities, & &1.kind)

    documents = Map.get(by_kind, "document_text", [])
    organizations = Map.get(by_kind, "organization", [])
    heading_inserts = Map.get(by_kind, "heading_insert", [])
    props = Map.get(by_kind, "prop", [])

    result = %{
      total_items_processed: length(candidates),
      entities: canonical_entities,
      total_entity_count: length(canonical_entities),
      occurrences: occurrences,
      total_occurrence_count: length(occurrences),
      document_count: length(documents),
      organization_count: length(organizations),
      heading_insert_count: length(heading_inserts),
      prop_count: length(props),
      documents: documents,
      organizations: organizations,
      heading_inserts: heading_inserts,
      props: props,
      excluded: Enum.reverse(excluded),
      excluded_count: length(excluded),
      unresolved: Enum.reverse(unassessed),
      unresolved_count: length(unassessed),
      schema_version: 2
    }

    {:ok, result}
  end

  defp evaluate_candidate_item(cand, decisions) do
    category_dec = fetch_candidate_category_decision(cand, decisions)

    with {:ok, raw_choice} <- eval_category_decision(category_dec),
         {:ok, canonical_kind, meta} <- Questions.PrintedText.category_to_presentation(raw_choice) do
      build_classified_item(cand, canonical_kind, meta)
    end
  end

  defp fetch_candidate_category_decision(cand, decisions) do
    cid = to_string(Map.get(cand, :id) || Map.get(cand, "id") || "")
    cand_dec = Map.get(decisions, cid) || %{}
    Map.get(cand_dec, "category") || Map.get(cand_dec, :category)
  end

  defp build_classified_item(cand, canonical_kind, meta) do
    clean_name = Map.get(cand, :clean_text, "") |> String.trim()

    if clean_name == "" do
      {:excluded, :empty_candidate_name}
    else
      item =
        cand
        |> Map.put(:kind, canonical_kind)
        |> Map.put(:clean_text, clean_name)
        |> Map.put(:category, meta.category)
        |> Map.put(:presentation, meta.presentation)

      {:ok, item}
    end
  end

  defp eval_category_decision(nil), do: {:unresolved, :unassessed_candidate}

  defp eval_category_decision(%{outcome: outcome} = dec)
       when outcome in [:act, "act", :confident_yes, "confident_yes"] do
    extract_decision_choice(dec)
  end

  defp eval_category_decision(%{"outcome" => outcome} = dec)
       when outcome in [:act, "act", :confident_yes, "confident_yes"] do
    extract_decision_choice(dec)
  end

  defp eval_category_decision(%{outcome: outcome, answer: ans})
       when outcome in [:review, "review", :escalate, "escalate", :ambiguous, "ambiguous"] do
    {:unresolved, {:gated_outcome, outcome, ans}}
  end

  defp eval_category_decision(%{"outcome" => outcome} = dec)
       when outcome in ["review", :review, "escalate", :escalate, "ambiguous", :ambiguous] do
    ans = Map.get(dec, "answer") || Map.get(dec, :answer)
    {:unresolved, {:gated_outcome, outcome, ans}}
  end

  defp eval_category_decision(%{outcome: outcome})
       when outcome in [:confident_no, "confident_no"] do
    {:excluded, {:negative_outcome, outcome}}
  end

  defp eval_category_decision(%{"outcome" => outcome})
       when outcome in [:confident_no, "confident_no"] do
    {:excluded, {:negative_outcome, outcome}}
  end

  defp eval_category_decision(%{outcome: outcome}) do
    {:unresolved, {:unknown_outcome, outcome}}
  end

  defp eval_category_decision(%{"outcome" => outcome}) do
    {:unresolved, {:unknown_outcome, outcome}}
  end

  defp eval_category_decision(_), do: {:unresolved, :malformed_decision}

  defp extract_decision_choice(dec) do
    ans = Map.get(dec, :answer) || Map.get(dec, "answer")
    choice = extract_raw_choice(ans)

    if valid_choice?(choice) do
      {:ok, choice}
    else
      {:unresolved, :missing_decision_choice}
    end
  end

  defp extract_raw_choice(%{choice: c}), do: c
  defp extract_raw_choice(%{"choice" => c}), do: c
  defp extract_raw_choice(ans) when is_binary(ans), do: ans
  defp extract_raw_choice(ans) when is_atom(ans) and not is_nil(ans), do: Atom.to_string(ans)
  defp extract_raw_choice(_), do: nil

  defp valid_choice?(c) when is_binary(c) and c != "", do: true
  defp valid_choice?(c) when is_atom(c) and not is_nil(c), do: true
  defp valid_choice?(_), do: false

  defp build_canonical_entities(grouped) do
    grouped
    |> Enum.map(fn {{kind, canonical_key}, occurrences_with_idx} ->
      entity_id = "entity:#{kind}:" <> Fount.ID.hash(canonical_key)
      first_item = hd(occurrences_with_idx) |> elem(0)
      display_name = Map.get(first_item, :clean_text)

      occurrence_ids =
        Enum.map(occurrences_with_idx, fn {item, idx} ->
          "#{entity_id}:occ:#{item.element_id}:#{idx}"
        end)

      %{
        entity_id: entity_id,
        kind: to_string(kind),
        name: display_name,
        canonical_key: canonical_key,
        category: Map.get(first_item, :category),
        presentation: Map.get(first_item, :presentation),
        occurrence_count: length(occurrences_with_idx),
        occurrence_ids: occurrence_ids,
        sample_evidence: Map.get(first_item, :source_span)
      }
    end)
    |> Enum.sort_by(& &1.occurrence_count, :desc)
  end

  defp build_occurrences(grouped) do
    grouped
    |> Enum.flat_map(fn {{kind, canonical_key}, occurrences_with_idx} ->
      entity_id = "entity:#{kind}:" <> Fount.ID.hash(canonical_key)

      Enum.map(occurrences_with_idx, fn {item, idx} ->
        %{
          occurrence_id: "#{entity_id}:occ:#{Map.get(item, :element_id, "unknown")}:#{idx}",
          entity_id: entity_id,
          kind: to_string(kind),
          name: Map.get(item, :clean_text, ""),
          category: Map.get(item, :category),
          presentation: Map.get(item, :presentation),
          raw_text: Map.get(item, :text, ""),
          payload_text: Map.get(item, :payload_text),
          scene_ordinal: Map.get(item, :scene_ordinal, 1),
          evidence: %{
            element_id: Map.get(item, :element_id),
            source_span: Map.get(item, :source_span),
            content_span: Map.get(item, :content_span)
          }
        }
      end)
    end)
  end
end

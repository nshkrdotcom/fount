defmodule Fount.Intelligence.Pipelines.PrintedText do
  @moduledoc """
  Printed Text, Props & Non-Character Entities Pipeline.

  Extracts on-screen printed text (inserts, title cards, chyrons, legal documents,
  action inserts) and key props/organizations from screenplay elements,
  attaching exact source evidence and scene references.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Context, Definition, Stage}

  @insert_regex ~r/^(TITLE\s+CARD|TITLE|INSERT(?:\s*-\s*|\s*:\s*)?|ON\s+SCREEN|CHYRON|SUPER|ON\s+THE\s+TRANSCRIPT|ON\s+[A-Z0-9\s']+\s+PAGE)[:\s]+(.*)$/i

  @doc "Builds the PrintedText and non-character entities pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :printed_text_pipeline,
      version: 1,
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
          type: :deterministic,
          depends_on: [:extract_non_characters],
          handler: &__MODULE__.classify_entities/3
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
  @printed_prefixes [
    "TITLE",
    "INSERT",
    "SUPER:",
    "CHYRON:",
    "ON SCREEN",
    "ON THE ",
    "COUNT "
  ]
  @printed_contains [" / ", "OFFICE:", "CHARGE"]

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
        process_element(item, acc_state, scenes_by_heading_id, elements, total_elements)
      end)

    candidates = filter_reviewed_cues(candidates, inputs[:assemble_cast], screenplay)
    {:ok, %{candidates: Enum.reverse(candidates), total_candidates: length(candidates)}}
  end

  defp filter_reviewed_cues(candidates, nil, _screenplay), do: candidates

  defp filter_reviewed_cues(candidates, cast, screenplay) do
    accepted = MapSet.new(Enum.map(cast.printed_documents, & &1.element_id))

    candidates =
      Enum.filter(candidates, fn c ->
        c.type != :printed_cue or MapSet.member?(accepted, c.element_id)
      end)

    existing =
      MapSet.new(
        Enum.map(candidates, fn c ->
          span = c.content_span || c.source_span
          {c.element_id, c.clean_text, span && span.byte_start, span && span.byte_end}
        end)
      )

    additions =
      cast.printed_documents
      |> Enum.map(&reviewed_printed_candidate(&1, screenplay))
      |> Enum.reject(fn c ->
        span = c.content_span || c.source_span

        MapSet.member?(
          existing,
          {c.element_id, c.clean_text, span && span.byte_start, span && span.byte_end}
        )
      end)

    additions ++ candidates
  end

  defp reviewed_printed_candidate(cue, screenplay) do
    elem = Map.fetch!(screenplay.index.by_id, cue.element_id)
    elements = screenplay.ir.elements
    index = Enum.find_index(elements, &(&1.id == cue.element_id))
    cue_text = resolve_cue_text(elem, cue)
    span = resolve_cue_span(cue, elem)

    %{
      type: if(elem.type == :character, do: :printed_cue, else: :action_insert),
      text: cue_text,
      payload_text:
        if(elem.type == :character,
          do: next_dialogue_payload(elements, index, length(elements)),
          else: nil
        ),
      clean_text: clean_marker_text(cue_text),
      element_id: elem.id,
      scene_ordinal: cue[:scene_ordinal] || cue["scene_ordinal"] || 1,
      source_span: span,
      content_span: span
    }
  end

  defp resolve_cue_text(%{type: :character} = elem, _cue), do: elem.text

  defp resolve_cue_text(elem, cue) do
    get_in(cue, [:evidence, :quote]) || get_in(cue, ["evidence", "quote"]) || cue[:text] ||
      cue["text"] || elem.text
  end

  defp resolve_cue_span(cue, elem) do
    case cue_byte_range(cue) do
      {s, e} ->
        %Fount.Source.Span{
          byte_start: s,
          byte_end: e,
          line_start: elem.source_span && elem.source_span.line_start,
          column_start: nil,
          line_end: elem.source_span && elem.source_span.line_end,
          column_end: nil
        }

      nil ->
        elem.content_span || elem.source_span
    end
  end

  defp cue_byte_range(%{evidence: %{byte_start: s, byte_end: e}})
       when is_integer(s) and is_integer(e),
       do: {s, e}

  defp cue_byte_range(%{"evidence" => %{"byte_start" => s, "byte_end" => e}})
       when is_integer(s) and is_integer(e),
       do: {s, e}

  defp cue_byte_range(_), do: nil

  defp process_element(
         {%{type: :scene_heading} = elem, _idx},
         {acc, {_curr_scene, curr_ord}},
         scenes_by_heading_id,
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
         elements,
         total
       ) do
    text = elem.text |> Context.admissible_text() |> String.trim()

    if printed_cue?(text) do
      candidate =
        build_printed_candidate(elem, text, next_dialogue_payload(elements, idx, total), curr_ord)

      {[candidate | acc], {curr_scene, curr_ord}}
    else
      {acc, {curr_scene, curr_ord}}
    end
  end

  defp process_element(
         {%{type: :centered} = elem, _idx},
         {acc, {curr_scene, curr_ord}},
         _scenes,
         _elements,
         _total
       ) do
    text = elem.text |> Context.admissible_text() |> String.trim()

    candidate = %{
      type: :centered_title,
      text: text,
      payload_text: text,
      clean_text: text,
      element_id: elem.id,
      scene_ordinal: curr_ord,
      source_span: elem.source_span,
      content_span: elem.content_span
    }

    {[candidate | acc], {curr_scene, curr_ord}}
  end

  defp process_element(
         {%{type: :action} = elem, _idx},
         {acc, {curr_scene, curr_ord}},
         _scenes,
         _elements,
         _total
       ) do
    action_candidates = extract_action_candidates(elem, curr_ord)
    {Enum.reverse(action_candidates) ++ acc, {curr_scene, curr_ord}}
  end

  defp process_element(_other, acc_state, _scenes, _elements, _total), do: acc_state

  defp build_printed_candidate(elem, text, payload_text, curr_ord) do
    %{
      type: :printed_cue,
      text: text,
      payload_text: payload_text,
      clean_text: clean_marker_text(text),
      element_id: elem.id,
      scene_ordinal: curr_ord,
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

    String.ends_with?(upper, ":") or
      Regex.match?(@insert_regex, upper) or
      Enum.any?(@printed_prefixes, &String.starts_with?(upper, &1)) or
      Enum.any?(@printed_contains, &String.contains?(upper, &1))
  end

  defp extract_action_candidates(elem, scene_ord) do
    raw = elem.raw_text || elem.text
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

      parse_action_line(trimmed, exact_start, exact_end, exact_line, line_idx, elem, scene_ord)
    end)
  end

  defp leading_whitespace_bytes(line, trimmed) do
    case :binary.match(line, trimmed) do
      {pos, _} -> pos
      :nomatch -> 0
    end
  end

  defp parse_action_line(trimmed, line_start, line_end, line_num, line_idx, elem, scene_ord) do
    case Regex.run(@insert_regex, trimmed) do
      [_, marker, payload] ->
        clean_payload = String.trim(payload)
        clean_name = action_clean_name(clean_payload, marker)

        span = %Fount.Source.Span{
          byte_start: line_start,
          byte_end: line_end,
          line_start: line_num,
          column_start: nil,
          line_end: line_num,
          column_end: nil
        }

        [
          %{
            type: :action_insert,
            marker: String.trim(marker),
            text: trimmed,
            payload_text: clean_payload,
            clean_text: clean_name,
            element_id: elem.id,
            line_index: line_idx,
            scene_ordinal: scene_ord,
            source_span: span,
            content_span: span
          }
        ]

      _ ->
        []
    end
  end

  defp action_clean_name("", marker), do: String.trim(marker)
  defp action_clean_name(clean_payload, _marker), do: clean_payload

  defp clean_marker_text(text) do
    text
    |> String.replace(
      ~r/^(TITLE\s+CARD|TITLE|INSERT|ON\s+SCREEN|CHYRON|SUPER|ON\s+THE\s+TRANSCRIPT|ON\s+[A-Z0-9\s']+\s+PAGE)[:\s]+/i,
      ""
    )
    |> String.trim_trailing(":")
    |> String.trim()
  end

  # ============================================================================
  # Stage 2: Classify Entities
  # ============================================================================

  @doc "Classifies non-character candidates into semantic categories."
  def classify_entities(_context, inputs, _config) do
    extract_data = inputs[:extract_non_characters] || %{}
    candidates = Map.get(extract_data, :candidates, [])

    classified =
      Enum.map(candidates, fn item ->
        category = categorize(item)
        Map.put(item, :category, category)
      end)

    {:ok, %{classified: classified, total_classified: length(classified)}}
  end

  defp categorize(%{type: :action_insert}), do: :document_text
  defp categorize(%{type: :centered_title}), do: :document_text

  defp categorize(%{clean_text: clean_text, text: raw_text}) do
    upper = String.upcase(clean_text)
    raw_upper = String.upcase(raw_text)

    cond do
      raw_upper =~ ~r/OFFICE:\s*$/i ->
        :heading_insert

      upper =~
          ~r/(?:POLICE|ORGANIZED\s+CRIME|DEVELOPMENT|COUNSEL|DEPARTMENT|DIVISION|CORP|LLC|INC)\b/i ->
        :organization

      upper =~
          ~r/(?:TITLE|CHARGE|COUNT|TRANSCRIPT|DOCUMENT|REPORT|PAGE|ORDER|SLIP|PRINTOUT|CONTRACT)\b/i ->
        :document_text

      true ->
        :document_text
    end
  end

  # ============================================================================
  # Stage 3: Assemble Entities
  # ============================================================================

  @doc "Assembles classified items into deduplicated canonical entities with linked occurrences."
  def assemble_entities(_context, inputs, _config) do
    classify_data = inputs[:classify_entities] || %{}
    classified = Map.get(classify_data, :classified, [])

    # Group occurrences into canonical entities by kind and canonical uppercase name
    grouped =
      classified
      |> Enum.with_index(1)
      |> Enum.group_by(fn {item, _idx} ->
        {item.category, String.trim(String.upcase(item.clean_text))}
      end)

    canonical_entities =
      grouped
      |> Enum.map(fn {{kind, canonical_key}, occurrences_with_idx} ->
        entity_id = "entity:#{kind}:" <> Fount.ID.hash(canonical_key)
        display_name = hd(occurrences_with_idx) |> elem(0) |> Map.get(:clean_text)

        occurrence_ids =
          Enum.map(occurrences_with_idx, fn {item, idx} ->
            "#{entity_id}:occ:#{item.element_id}:#{idx}"
          end)

        %{
          entity_id: entity_id,
          kind: to_string(kind),
          name: display_name,
          canonical_key: canonical_key,
          occurrence_count: length(occurrences_with_idx),
          occurrence_ids: occurrence_ids,
          sample_evidence: hd(occurrences_with_idx) |> elem(0) |> Map.get(:source_span)
        }
      end)
      |> Enum.sort_by(& &1.occurrence_count, :desc)

    # Flatten occurrences with backlink to canonical entity_id
    occurrences =
      grouped
      |> Enum.flat_map(fn {{kind, canonical_key}, occurrences_with_idx} ->
        entity_id = "entity:#{kind}:" <> Fount.ID.hash(canonical_key)

        Enum.map(occurrences_with_idx, fn {item, idx} ->
          %{
            occurrence_id: "#{entity_id}:occ:#{item.element_id}:#{idx}",
            entity_id: entity_id,
            kind: to_string(kind),
            name: item.clean_text,
            raw_text: item.text,
            payload_text: item.payload_text,
            scene_ordinal: item.scene_ordinal,
            evidence: %{
              element_id: item.element_id,
              source_span: item.source_span,
              content_span: item.content_span
            }
          }
        end)
      end)

    by_kind = Enum.group_by(canonical_entities, & &1.kind)

    documents = Map.get(by_kind, "document_text", [])
    organizations = Map.get(by_kind, "organization", [])
    heading_inserts = Map.get(by_kind, "heading_insert", [])

    result = %{
      total_items_processed: length(classified),
      entities: canonical_entities,
      total_entity_count: length(canonical_entities),
      occurrences: occurrences,
      total_occurrence_count: length(occurrences),
      document_count: length(documents),
      organization_count: length(organizations),
      heading_insert_count: length(heading_inserts),
      documents: documents,
      organizations: organizations,
      heading_inserts: heading_inserts,
      schema_version: 1
    }

    {:ok, result}
  end
end

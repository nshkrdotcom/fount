defmodule Fount.Intelligence.ImportCompletion do
  @moduledoc "Compact provider output; exact cue evidence and speaker rows are materialized by trusted source code."
  alias Fount.Intelligence.{ImportAssessment, ImportCueDecisions}

  @version "semantic_import_completion_v1"
  @negative %{
    "@printed_text" => {"non_character", "printed_text"},
    "@message_header" => {"non_character", "message_header"},
    "@organization_or_prop" => {"non_character", "organization_or_prop"},
    "@ambiguous_identity" => {"unresolved", "ambiguous_identity"},
    "@ambiguous_role" => {"unresolved", "ambiguous_role"},
    "@insufficient_evidence" => {"unresolved", "insufficient_evidence"}
  }

  def schema(chunk, binding) do
    cues = character_cues(chunk, binding)
    base = ImportAssessment.schema()

    properties =
      base["properties"]
      |> Map.delete("cue_decisions")
      |> Map.put("schema_version", %{"type" => "string", "const" => @version})
      |> Map.put("cue_classifications", %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => Enum.map(cues, & &1["element_id"]),
        "properties" =>
          Map.new(
            cues,
            &{&1["element_id"], %{"type" => "string", "minLength" => 1, "maxLength" => 120}}
          )
      })

    base
    |> Map.put("properties", properties)
    |> Map.put(
      "required",
      Enum.map(base["required"], fn
        "cue_decisions" -> "cue_classifications"
        key -> key
      end)
    )
    |> Map.put("$id", "urn:fount:semantic-import-completion:v1")
  end

  def prompt_rules do
    [
      "Return schema_version semantic_import_completion_v1 and cue_classifications instead of cue_decisions.",
      "cue_classifications is keyed by EVERY owned character element_id: use the character entity local_id for a supported speaker, or @printed_text, @message_header, @organization_or_prop, @ambiguous_identity, @ambiguous_role, @insufficient_evidence.",
      "Do not emit speaker occurrences for classified character cues. The server creates their exact evidence and occurrence rows from the owned cue IDs. Return other prose/presence/mention/location/printed-text/message occurrences normally; include source context evidence for a disputed negative classification.",
      "A character classification must refer to an emitted character entity. It is a semantic claim that this exact cue is spoken by that entity; it is never inferred from spelling by the server.",
      "For an omitted payload span classify its cues @insufficient_evidence; they remain unassessed. An incomplete cue at a chunk boundary must be unresolved.",
      "Each entity still needs exact payload evidence. Distinct same-label generic people require separate entity IDs."
    ]
  end

  def expand(%{"schema_version" => @version} = object, chunk, binding) do
    expected =
      ~w(schema_version chunk_id entities occurrences headings coverage unresolved cue_classifications)

    cues = character_cues(chunk, binding)

    with true <- Enum.sort(Map.keys(object)) == Enum.sort(expected),
         coverage when is_map(coverage) <- object["coverage"],
         processed when is_list(processed) <- coverage["processed_span_ids"],
         true <- Enum.all?(processed, &is_binary/1),
         classifications when is_map(classifications) <- object["cue_classifications"],
         true <-
           Enum.sort(Map.keys(classifications)) == Enum.sort(Enum.map(cues, & &1["element_id"])),
         entities when is_list(entities) <- object["entities"],
         true <- Enum.all?(entities, &is_map/1),
         occurrences when is_list(occurrences) <- object["occurrences"],
         true <- Enum.all?(occurrences, &is_map/1),
         true <-
           Enum.all?(entities, fn row ->
             is_binary(row["local_id"]) and not String.starts_with?(row["local_id"], "@")
           end),
         entity_index <- Map.new(entities, &{&1["local_id"], &1}),
         true <-
           Enum.all?(classifications, fn {_id, value} ->
             valid_classification?(value, entity_index)
           end),
         cue_ids <- Enum.map(cues, & &1["element_id"]),
         false <-
           Enum.any?(
             occurrences,
             &(&1["literal_element_id"] in cue_ids and &1["role"] == "speaker")
           ),
         {:ok, decisions, speakers} <-
           materialize(cues, classifications, entity_index, chunk, object["coverage"]) do
      decisions = attach_negative_support(decisions, occurrences)

      {:ok,
       object
       |> Map.delete("cue_classifications")
       |> Map.put("schema_version", ImportAssessment.schema_version())
       |> Map.put("cue_decisions", decisions)
       |> Map.put("occurrences", occurrences ++ speakers)}
    else
      _ -> {:error, :invalid_compact_completion}
    end
  end

  # Offline/internal callers still provide the aggregate-shaped v2 object.
  # Both paths end at the same trusted source/cue validator.
  def expand(object, _chunk, _binding), do: {:ok, object}

  defp attach_negative_support(decisions, occurrences) do
    Enum.map(decisions, fn decision ->
      if decision["disposition"] == "non_character" do
        support =
          occurrences
          |> Enum.filter(&(&1["literal_element_id"] == decision["literal_element_id"]))
          |> Enum.flat_map(&support_evidence/1)

        Map.update!(decision, "evidence", &Enum.uniq(&1 ++ support))
      else
        decision
      end
    end)
  end

  defp support_evidence(%{"evidence" => evidence}) when is_list(evidence), do: evidence
  defp support_evidence(_), do: []

  defp valid_classification?(value, entities) when is_binary(value) do
    Map.has_key?(@negative, value) or
      (is_map(entities[value]) and entities[value]["kind"] == "character")
  end

  defp valid_classification?(_, _), do: false

  defp materialize(cues, classifications, entities, chunk, coverage) do
    processed =
      MapSet.new(if is_map(coverage), do: coverage["processed_span_ids"] || [], else: [])

    Enum.reduce_while(cues, {:ok, [], []}, fn cue, acc ->
      materialize_cue(cue, classifications, entities, chunk, processed, acc)
    end)
    |> case do
      {:ok, decisions, speakers} -> {:ok, Enum.reverse(decisions), Enum.reverse(speakers)}
      error -> error
    end
  end

  defp materialize_cue(
         cue,
         classifications,
         entities,
         chunk,
         processed,
         {:ok, decisions, speakers}
       ) do
    case cue_evidence(cue, chunk) do
      nil ->
        {:halt, {:error, :cue_outside_payload}}

      evidence ->
        materialize_evidence(
          cue,
          classifications[cue["element_id"]],
          entities,
          evidence,
          processed,
          decisions,
          speakers
        )
    end
  end

  defp materialize_evidence(cue, value, entities, evidence, processed, decisions, speakers) do
    cond do
      MapSet.member?(processed, evidence["span_id"]) ->
        {disposition, reason} = Map.get(@negative, value, {"character", "supported_speaker"})
        entity_id = if disposition == "character", do: value, else: nil

        decision = %{
          "literal_element_id" => cue["element_id"],
          "disposition" => disposition,
          "entity_id" => entity_id,
          "reason_code" => reason,
          "evidence" => [evidence]
        }

        speaker = speaker_rows(cue, entity_id, entities, evidence)
        {:cont, {:ok, [decision | decisions], speaker ++ speakers}}

      value == "@insufficient_evidence" ->
        {:cont, {:ok, decisions, speakers}}

      true ->
        {:halt, {:error, :claim_in_omitted_payload}}
    end
  end

  defp speaker_rows(_cue, nil, _entities, _evidence), do: []

  defp speaker_rows(cue, entity_id, entities, evidence) do
    [
      %{
        "local_id" => "cue:" <> cue["element_id"],
        "entity_id" => entity_id,
        "role" => "speaker",
        "literal_element_id" => cue["element_id"],
        "certainty" => entities[entity_id]["certainty"],
        "evidence" => [evidence]
      }
    ]
  end

  defp character_cues(chunk, binding),
    do:
      ImportCueDecisions.owned_elements(binding, chunk)
      |> Enum.filter(&(&1["kind"] == "character"))

  defp cue_evidence(cue, chunk) do
    start = cue["content_byte_start"] || cue["source_byte_start"]
    finish = cue["content_byte_end"] || cue["source_byte_end"]

    span =
      Enum.find(chunk["spans"], fn span ->
        not span["context_only"] and start >= span["byte_start"] and start < span["byte_end"]
      end)

    if span do
      finish = min(finish, span["byte_end"])
      offset = start - span["byte_start"]

      %{
        "span_id" => span["span_id"],
        "byte_start" => offset,
        "byte_end" => finish - span["byte_start"],
        "quote" => binary_part(span["text"], offset, finish - start)
      }
    end
  end
end

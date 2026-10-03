defmodule Fount.Intelligence.ImportIdentity do
  @moduledoc "Deterministic same-revision identity support, independent of response ordering and labels."

  def support_set(kind, occurrences, spans) do
    occurrences
    |> Enum.flat_map(&occurrence_support_items(&1, kind, spans))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp occurrence_support_items(occurrence, kind, spans) do
    role = occurrence["role"] || occurrence[:role]
    elem_id = occurrence["literal_element_id"] || occurrence[:literal_element_id]

    occurrence
    |> extract_evidence_list()
    |> Enum.flat_map(&evidence_support_item(&1, kind, role, elem_id, spans))
  end

  defp evidence_support_item(evidence, kind, role, elem_id, spans) do
    case valid_evidence_coords(evidence, spans) do
      {:ok, {byte_start, byte_end}} ->
        [[kind, role, byte_start, byte_end, elem_id]]

      :error ->
        []
    end
  end

  defp extract_evidence_list(%{"evidence" => list}) when is_list(list), do: list
  defp extract_evidence_list(%{evidence: list}) when is_list(list), do: list
  defp extract_evidence_list(_), do: []

  @doc "Validates evidence shape and bounds against span bindings, returning absolute byte range."
  def valid_evidence_coords(evidence, spans) when is_map(evidence) and is_map(spans) do
    span_id = evidence["span_id"] || evidence[:span_id]
    byte_start = evidence["byte_start"] || evidence[:byte_start]
    byte_end = evidence["byte_end"] || evidence[:byte_end]

    with true <- is_binary(span_id),
         {:ok, span} <- Map.fetch(spans, span_id),
         true <- is_integer(byte_start) and is_integer(byte_end),
         true <- byte_start >= 0 and byte_end >= byte_start,
         span_start <- span["byte_start"] || span[:byte_start],
         true <- is_integer(span_start) do
      {:ok, {span_start + byte_start, span_start + byte_end}}
    else
      _ -> :error
    end
  end

  def valid_evidence_coords(_other, _spans), do: :error

  def handle(assessment, entity, occurrences, spans) do
    occurrences =
      if occurrences == [],
        do: [%{"role" => "unknown", "evidence" => entity["evidence"]}],
        else: occurrences

    support = support_set(entity["kind"], occurrences, spans)
    fingerprint = support |> Jason.encode!() |> Fount.ID.hash()

    Fount.ID.v5(assessment["project_id"], [
      "semantic-identity:",
      assessment["revision_id"],
      ":",
      entity["kind"],
      ":",
      fingerprint
    ])
  end

  def absolute_evidence(evidence, spans) do
    case valid_evidence_coords(evidence, spans) do
      {:ok, {start, finish}} ->
        %{
          "byte_start" => start,
          "byte_end" => finish,
          "quote" => evidence["quote"] || evidence[:quote]
        }

      :error ->
        %{
          "byte_start" => 0,
          "byte_end" => 0,
          "quote" => nil
        }
    end
  end
end

defmodule Fount.Intelligence.Pipeline.ObserveBridge do
  @moduledoc """
  Explicit bridge between the Pipeline Runner and Fount.Observe.

  Translates pipeline packs/items into source-bound Observe Requests, executes
  via Fount.Observe.evaluate/4, unpacks Fount.Observe.Distribution measurements,
  preserves batch resource usage, and associates them cleanly by request ID without
  duck-typing guessed fields.
  """

  alias Fount.Observe

  alias Fount.Observe.{
    Batch,
    Distribution,
    EvidenceRef,
    MeasurementResult,
    Observation,
    Request,
    TargetRef
  }

  @doc """
  Evaluates a single pack using Fount.Observe.Provider.
  """
  def evaluate_pack(provider, pack, state, questions, context \\ nil) do
    req_id = if is_map(pack), do: Map.get(pack, :id) || "pack", else: "pack"
    req_input = if is_map(state), do: state, else: %{"state" => state}

    # Build a source-bound request with verified target, evidence, and provenance
    request = build_request(req_id, req_input, context, pack)

    case Observe.evaluate(provider, [request], questions, observe_opts(context)) do
      {:ok, %Batch{entries: [%Batch.Entry{status: status, observations: obs}]} = batch}
      when status in [:complete, :ok] ->
        answers = unpack_observations(obs)

        {:ok, pack,
         %{
           answers: answers,
           resource_usage: batch.resource_usage,
           provider: batch.provider_batches
         }}

      {:ok, %Batch{entries: [%Batch.Entry{status: :error, error: error}]} = batch} ->
        {:error, pack, %{error: error, resource_usage: batch.resource_usage}}

      {:error, reason} ->
        {:error, pack, reason}

      other ->
        {:error, pack, {:unexpected_observe_result, other}}
    end
  end

  @doc """
  Evaluates a batch of items using Fount.Observe.Provider.
  """
  def evaluate_batch(provider, items, eval_states, questions, context \\ nil) do
    requests = build_batch_requests(items, eval_states, context)

    case Observe.evaluate(provider, requests, questions, observe_opts(context)) do
      {:ok, %Batch{entries: entries} = batch} ->
        {:ok, map_batch_entries(entries, items, batch)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp observe_opts(%{opts: opts}),
    do: Keyword.put(Keyword.take(opts, [:cancellation, :run_id]), :retry, false)

  defp observe_opts(_), do: [retry: false]

  defp build_batch_requests(items, eval_states, context) do
    Enum.zip_with(items, eval_states, fn item, state ->
      req_id = if is_map(item), do: Map.get(item, :id) || Fount.ID.v4(), else: Fount.ID.v4()
      req_input = if is_map(state), do: state, else: %{"state" => state}
      build_request(req_id, req_input, context, item)
    end)
  end

  defp map_batch_entries(entries, items, batch) do
    item_by_id = Map.new(items, fn item -> {item_id(item), item} end)
    Enum.map(entries, &resolve_entry(&1, item_by_id, batch))
  end

  defp item_id(%{id: id}), do: id
  defp item_id(_), do: nil

  defp resolve_entry(
         %Batch.Entry{request_id: req_id, status: status, observations: obs},
         item_by_id,
         batch
       )
       when status in [:complete, :ok] do
    item = Map.get(item_by_id, req_id, req_id)
    answers = unpack_observations(obs)

    {item,
     %{
       answers: answers,
       resource_usage: batch.resource_usage,
       provider: batch.provider_batches
     }}
  end

  defp resolve_entry(
         %Batch.Entry{request_id: req_id, status: :error, error: error},
         item_by_id,
         batch
       ) do
    item = Map.get(item_by_id, req_id, req_id)
    {item, %{error: error, resource_usage: batch.resource_usage}}
  end

  @doc """
  Unpacks a list of Fount.Observe.Observation structs into a normalized answers map
  keyed by question name.
  """
  def unpack_observations(observations) when is_list(observations) do
    Map.new(observations, fn %Observation{} = obs ->
      key =
        cond do
          is_map(obs.result) and Map.get(obs.result, :metadata, %{})["question_key"] ->
            to_string(obs.result.metadata["question_key"])

          obs.kind not in [nil, "", :choice, :noul, :score, "choice", "noul", "score"] ->
            to_string(obs.kind)

          obs.id != nil and obs.id != "" ->
            to_string(obs.id)

          true ->
            to_string(obs.kind)
        end

      answer = unpack_distribution(obs.result)
      {key, answer}
    end)
  end

  def unpack_observations(_), do: %{}

  @doc """
  Unpacks a Fount.Observe.Distribution into a normalized answer struct for gating.
  """
  def unpack_distribution(%MeasurementResult{distribution: dist}), do: unpack_distribution(dist)

  def unpack_distribution(%Distribution{kind: :choice} = dist) do
    probs =
      if is_list(dist.values) do
        Map.new(dist.values, fn {k, v} -> {to_string(k), v} end)
      else
        %{}
      end

    %{
      choice: dist.selected,
      confidence: dist.confidence || 0.0,
      probabilities: probs
    }
  end

  def unpack_distribution(%Distribution{kind: :noul} = dist) do
    p =
      if is_list(dist.values) do
        Enum.find_value(dist.values, 0.5, fn
          {"true", v} when is_number(v) -> v
          {true, v} when is_number(v) -> v
          _ -> nil
        end)
      else
        0.5
      end

    %{noul: p}
  end

  def unpack_distribution(%Distribution{kind: :score} = dist) do
    %{
      score: dist.scalar,
      confidence: dist.confidence || 0.0,
      labels: dist.labels || []
    }
  end

  def unpack_distribution(other), do: other

  defp build_request(id, input, context, pack) do
    {screenplay_id, revision_id} = extract_source_ids(context)

    target = %TargetRef{
      screenplay_id: screenplay_id,
      revision_id: revision_id,
      kind: "semantic_subject",
      id: to_string(id)
    }

    evidence = if pack, do: build_pack_evidence(pack, screenplay_id, revision_id), else: []

    provenance = %{
      "source" => "fount_cast_pipeline",
      "screenplay_id" => screenplay_id,
      "revision_id" => revision_id
    }

    %Request{
      id: to_string(id),
      input: deep_stringify_keys(input),
      target: target,
      context: %Observe.Context{},
      evidence: evidence,
      projection_id: "explicit_state",
      provenance: provenance
    }
  end

  defp extract_source_ids(context) do
    case get_screenplay_from_context(context) do
      %{id: id} = sp -> {id, get_revision_id(sp)}
      nil -> fallback_source_ids(context)
    end
  end

  defp get_revision_id(%{revision: %{id: rev_id}}), do: rev_id
  defp get_revision_id(_), do: "rev"

  defp fallback_source_ids(context) when is_map(context) do
    sp_id = Map.get(context, :screenplay_id) || Map.get(context, "screenplay_id") || "screenplay"
    rev_id = Map.get(context, :revision_id) || Map.get(context, "revision_id") || "rev"
    {sp_id, rev_id}
  end

  defp fallback_source_ids(_), do: {"screenplay", "rev"}

  defp get_screenplay_from_context(%{artifacts: %{extract_candidates: %{data: data}}})
       when is_map(data) do
    Map.get(data, :screenplay) || Map.get(data, "screenplay")
  end

  defp get_screenplay_from_context(_), do: nil

  defp build_pack_evidence(pack, screenplay_id, revision_id) do
    pack
    |> extract_pack_candidates()
    |> Enum.flat_map(&build_single_evidence_ref(&1, screenplay_id, revision_id))
  end

  defp extract_pack_candidates(%{evidence_candidates: c}) when is_list(c), do: c
  defp extract_pack_candidates(%{candidates: c}) when is_list(c), do: c
  defp extract_pack_candidates(%{state: %{candidates: c}}) when is_list(c), do: c
  defp extract_pack_candidates(_), do: []

  defp build_single_evidence_ref(c, screenplay_id, revision_id) do
    ev = c[:evidence] || c["evidence"]
    id = to_string(c[:id] || c["id"] || "")
    quote_text = extract_candidate_quote(c, ev)
    elem_id = extract_candidate_elem_id(id, ev)

    if quote_text != nil and quote_text != "" and elem_id != "" do
      target = %TargetRef{
        screenplay_id: screenplay_id,
        revision_id: revision_id,
        kind: "element",
        id: elem_id
      }

      [
        %EvidenceRef{
          id: "ev-" <> id,
          role: "candidate_cue",
          screenplay_id: screenplay_id,
          revision_id: revision_id,
          target: target,
          excerpt: quote_text,
          excerpt_sha256: :crypto.hash(:sha256, quote_text) |> Base.encode16(case: :lower)
        }
      ]
    else
      []
    end
  end

  defp extract_candidate_quote(_c, %{quote: q}) when is_binary(q), do: q
  defp extract_candidate_quote(_c, %{"quote" => q}) when is_binary(q), do: q
  defp extract_candidate_quote(%{text: t}, _ev) when is_binary(t), do: t
  defp extract_candidate_quote(%{"text" => t}, _ev) when is_binary(t), do: t
  defp extract_candidate_quote(_, _), do: nil

  defp extract_candidate_elem_id(_fallback_id, %{element_id: eid}) when not is_nil(eid),
    do: to_string(eid)

  defp extract_candidate_elem_id(_fallback_id, %{"element_id" => eid}) when not is_nil(eid),
    do: to_string(eid)

  defp extract_candidate_elem_id(fallback_id, _), do: fallback_id

  defp deep_stringify_keys(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {to_string(k), deep_stringify_keys(v)} end)
  end

  defp deep_stringify_keys(value) when is_list(value) do
    Enum.map(value, &deep_stringify_keys/1)
  end

  defp deep_stringify_keys(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp deep_stringify_keys(value), do: value
end

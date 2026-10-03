defmodule Fount.Intelligence.Pipeline.ObserveBridge do
  @moduledoc """
  Explicit bridge between the Pipeline Runner and Fount.Observe.

  Translates pipeline packs/items into source-bound Observe Requests, executes
  via Fount.Observe.evaluate/4, unpacks Fount.Observe.Distribution measurements,
  preserves batch resource usage, and associates them cleanly by request ID without
  duck-typing guessed fields.
  """

  alias Fount.Observe
  alias Fount.Writing.UTF8Span

  alias Fount.Observe.{
    Batch,
    Distribution,
    MeasurementResult,
    Observation,
    Request
  }

  @doc """
  Evaluates a single pack using Fount.Observe.Provider.
  """
  def evaluate_pack(provider, pack, state, questions, context \\ nil) do
    req_id = if is_map(pack), do: Map.get(pack, :id) || "pack", else: "pack"
    req_input = if is_map(state), do: state, else: %{"state" => state}

    # Build a source-bound request with verified target, evidence, and provenance
    case build_request(req_id, req_input, context, pack) do
      {:ok, request} -> evaluate_request(provider, pack, request, questions, context)
      {:error, reason} -> {:error, pack, reason}
    end
  end

  defp evaluate_request(provider, pack, request, questions, context) do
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
    with {:ok, requests} <- build_batch_requests(items, eval_states, context),
         {:ok, %Batch{entries: entries} = batch} <-
           Observe.evaluate(provider, requests, questions, observe_opts(context)) do
      {:ok, map_batch_entries(entries, items, batch)}
    end
  end

  defp observe_opts(%{opts: opts}),
    do: Keyword.put(Keyword.take(opts, [:cancellation, :run_id]), :retry, false)

  defp observe_opts(_), do: [retry: false]

  defp build_batch_requests(items, eval_states, context) do
    Enum.zip(items, eval_states)
    |> Enum.reduce_while({:ok, []}, fn {item, state}, {:ok, requests} ->
      req_id = if is_map(item), do: Map.get(item, :id) || Fount.ID.v4(), else: Fount.ID.v4()
      req_input = if is_map(state), do: state, else: %{"state" => state}

      case build_request(req_id, req_input, context, item) do
        {:ok, request} -> {:cont, {:ok, [request | requests]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, requests} -> {:ok, Enum.reverse(requests)}
      error -> error
    end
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

  @doc "Builds a request bound to the selected screenplay revision with validated element evidence."
  def build_request(id, input, context, pack) do
    with {:ok, screenplay} <- source_screenplay(context),
         {:ok, evidence} <- build_pack_evidence(pack, screenplay) do
      Request.new(screenplay, to_string(id), deep_stringify_keys(input),
        evidence: evidence,
        provenance: %{
          "source" => "fount_semantic_pipeline",
          "screenplay_id" => screenplay.id,
          "revision_id" => screenplay.revision.id
        }
      )
    end
  end

  defp source_screenplay(%{opts: opts, artifacts: artifacts}) do
    selected = Keyword.get(opts, :screenplay)
    extracted = get_in(artifacts, [:extract_candidates, Access.key(:data, %{}), :screenplay])

    case selected || extracted do
      %Fount.Screenplay{} = screenplay ->
        if extracted &&
             (extracted.id != screenplay.id || extracted.revision.id != screenplay.revision.id),
           do: {:error, :source_binding_mismatch},
           else: {:ok, screenplay}

      _ ->
        {:error, :missing_source_binding}
    end
  end

  defp source_screenplay(_), do: {:error, :missing_source_binding}

  defp build_pack_evidence(pack, screenplay) do
    pack
    |> extract_pack_candidates()
    |> Enum.reduce_while({:ok, []}, fn candidate, {:ok, evidence} ->
      case build_evidence_entry(candidate, screenplay) do
        {:ok, entry} -> {:cont, {:ok, [entry | evidence]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp extract_pack_candidates(%{evidence_candidates: c}) when is_list(c), do: c
  defp extract_pack_candidates(%{candidates: c}) when is_list(c), do: c
  defp extract_pack_candidates(%{state: %{candidates: c}}) when is_list(c), do: c
  defp extract_pack_candidates(_), do: []

  defp build_evidence_entry(candidate, screenplay) do
    ev = candidate[:evidence] || candidate["evidence"] || candidate_evidence(candidate)
    id = to_string(candidate[:id] || candidate["id"] || "")
    quote_text = extract_candidate_quote(candidate, ev)
    element_id = extract_candidate_elem_id(id, ev)

    with %{text: text} = element when is_binary(text) <- screenplay.index.by_id[element_id],
         true <- is_binary(quote_text) and quote_text != "",
         {:ok, {first, last}} <- evidence_local_span(element, ev, quote_text) do
      {:ok,
       %{
         "evidence_id" => "ev-" <> id,
         "role" => "candidate_cue",
         "screenplay_id" => screenplay.id,
         "revision_id" => screenplay.revision.id,
         "target" => %{
           "kind" => "element",
           "id" => element_id,
           "span" => %{"byte_start" => first, "byte_end" => last}
         },
         "excerpt" => quote_text
       }}
    else
      _ -> {:error, Observe.Error.at(:invalid_target, ["evidence", id])}
    end
  end

  defp candidate_evidence(candidate) do
    span = candidate[:content_span] || candidate["content_span"] || %{}

    %{
      element_id: candidate[:element_id] || candidate["element_id"],
      byte_start: Map.get(span, :byte_start) || Map.get(span, "byte_start"),
      byte_end: Map.get(span, :byte_end) || Map.get(span, "byte_end")
    }
  end

  defp evidence_local_span(element, evidence, quote_text) do
    evidence = if is_map(evidence), do: evidence, else: %{}
    first = evidence_value(evidence, :byte_start)
    last = evidence_value(evidence, :byte_end)
    base = element.content_span

    if is_integer(first) and is_integer(last) and base do
      span = {first - base.byte_start, last - base.byte_start}

      case UTF8Span.verify(element.text, span, quote_text) do
        :ok ->
          {:ok, span}

        _ when element.raw_text != element.text ->
          normalized_evidence_span(element, first, last, quote_text)

        error ->
          error
      end
    else
      UTF8Span.relocate(element.text, quote_text)
    end
  end

  defp evidence_value(evidence, key),
    do: Map.get(evidence, key) || Map.get(evidence, to_string(key))

  defp normalized_evidence_span(element, first, last, quote_text) do
    raw_span = {first - element.source_span.byte_start, last - element.source_span.byte_start}

    with :ok <- UTF8Span.verify(element.raw_text, raw_span, quote_text),
         do: UTF8Span.relocate(element.text, quote_text)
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

  defp deep_stringify_keys(%_{} = value), do: value |> Map.from_struct() |> deep_stringify_keys()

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

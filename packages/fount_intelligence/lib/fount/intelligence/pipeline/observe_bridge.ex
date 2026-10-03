defmodule Fount.Intelligence.Pipeline.ObserveBridge do
  @moduledoc """
  Explicit bridge between the Pipeline Runner and Fount.Observe.

  Translates pipeline packs/items into source-bound Observe Requests, executes
  via Fount.Observe.evaluate/4, unpacks Fount.Observe.Distribution measurements,
  and associates them cleanly by request ID without duck-typing guessed fields.
  """

  alias Fount.Observe
  alias Fount.Observe.{Batch, Distribution, MeasurementResult, Observation, Request}

  @doc """
  Evaluates a single pack using Fount.Observe.Provider.
  """
  def evaluate_pack(provider, pack, state, questions) do
    req_id = if is_map(pack), do: Map.get(pack, :id) || "pack", else: "pack"
    req_input = if is_map(state), do: state, else: %{"state" => state}

    # Build a synthetic request with minimal valid state
    request = build_request(req_id, req_input)

    case Observe.evaluate(provider, [request], questions) do
      {:ok, %Batch{entries: [%Batch.Entry{status: status, observations: obs}]}}
      when status in [:complete, :ok] ->
        answers = unpack_observations(obs)
        {:ok, pack, %{answers: answers}}

      {:ok, %Batch{entries: [%Batch.Entry{status: :error, error: error}]}} ->
        {:error, pack, error}

      {:error, reason} ->
        {:error, pack, reason}

      other ->
        {:error, pack, {:unexpected_observe_result, other}}
    end
  end

  @doc """
  Evaluates a batch of items using Fount.Observe.Provider.
  """
  def evaluate_batch(provider, items, eval_states, questions) do
    requests = build_batch_requests(items, eval_states)

    case Observe.evaluate(provider, requests, questions) do
      {:ok, %Batch{entries: entries}} ->
        {:ok, map_batch_entries(entries, items)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_batch_requests(items, eval_states) do
    Enum.zip_with(items, eval_states, fn item, state ->
      req_id = if is_map(item), do: Map.get(item, :id) || Fount.ID.v4(), else: Fount.ID.v4()
      req_input = if is_map(state), do: state, else: %{"state" => state}
      build_request(req_id, req_input)
    end)
  end

  defp map_batch_entries(entries, items) do
    item_by_id = Map.new(items, fn item -> {item_id(item), item} end)
    Enum.map(entries, &resolve_entry(&1, item_by_id))
  end

  defp item_id(%{id: id}), do: id
  defp item_id(_), do: nil

  defp resolve_entry(%Batch.Entry{request_id: req_id, status: status, observations: obs}, item_by_id)
       when status in [:complete, :ok] do
    item = Map.get(item_by_id, req_id, req_id)
    answers = unpack_observations(obs)
    {item, %{answers: answers}}
  end

  defp resolve_entry(%Batch.Entry{request_id: req_id, status: :error, error: error}, item_by_id) do
    item = Map.get(item_by_id, req_id, req_id)
    {item, %{error: error}}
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
          {:true, v} when is_number(v) -> v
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

  defp build_request(id, input) do
    target = %Fount.Observe.TargetRef{
      screenplay_id: "screenplay",
      revision_id: "rev",
      kind: "semantic_subject",
      id: to_string(id)
    }

    %Request{
      id: to_string(id),
      input: deep_stringify_keys(input),
      target: target,
      context: %Observe.Context{},
      evidence: [],
      projection_id: "explicit_state",
      provenance: %{}
    }
  end

  defp deep_stringify_keys(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {to_string(k), deep_stringify_keys(v)} end)
  end

  defp deep_stringify_keys(value) when is_list(value) do
    Enum.map(value, &deep_stringify_keys/1)
  end

  defp deep_stringify_keys(value), do: value
end

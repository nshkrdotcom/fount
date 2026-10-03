defmodule Fount.Intelligence.Pipeline.ResourceLimits do
  @moduledoc """
  Configurable resource, spend, and concurrency limits for pipeline execution.

  Guarantees truthful accounting and bounded execution across all stages.
  When limits are reached, unevaluated items are partitioned as unassessed,
  and coverage is marked incomplete.
  """

  @enforce_keys []
  defstruct max_cost: 0.15,
            max_pack_size: 16,
            max_context_bytes: 64_000,
            max_pair_proposals: 500,
            max_candidates_per_batch: 32,
            max_retries: 3,
            max_concurrency: 8,
            timeout_ms: 30_000

  @type t :: %__MODULE__{
          max_cost: float(),
          max_pack_size: pos_integer(),
          max_context_bytes: pos_integer(),
          max_pair_proposals: pos_integer(),
          max_candidates_per_batch: pos_integer(),
          max_retries: non_neg_integer(),
          max_concurrency: pos_integer(),
          timeout_ms: pos_integer()
        }

  @doc "Constructs a new ResourceLimits struct with optional overrides."
  @spec new(keyword() | map()) :: t()
  def new(opts \\ []) do
    attrs = Map.new(opts)

    %__MODULE__{
      max_cost: Map.get(attrs, :max_cost, 0.15) * 1.0,
      max_pack_size: Map.get(attrs, :max_pack_size, 16),
      max_context_bytes: Map.get(attrs, :max_context_bytes, 64_000),
      max_pair_proposals: Map.get(attrs, :max_pair_proposals, 500),
      max_candidates_per_batch: Map.get(attrs, :max_candidates_per_batch, 32),
      max_retries: Map.get(attrs, :max_retries, 3),
      max_concurrency: Map.get(attrs, :max_concurrency, 8),
      timeout_ms: Map.get(attrs, :timeout_ms, 30_000)
    }
  end

  @doc "Validates resource limits fields."
  @spec validate(map() | t()) :: :ok | {:error, atom()}
  def validate(%__MODULE__{} = limits), do: validate(Map.from_struct(limits))

  def validate(attrs) when is_map(attrs) do
    Enum.reduce_while(attrs, :ok, fn {field, val}, :ok ->
      case validate_field(field, val) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_field(:max_cost, v) when not is_number(v) or v < 0,
    do: {:error, :invalid_max_cost}

  defp validate_field(:max_pack_size, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_max_pack_size}

  defp validate_field(:max_concurrency, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_max_concurrency}

  defp validate_field(:max_candidates_per_batch, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_max_candidates_per_batch}

  defp validate_field(:max_pair_proposals, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_max_pair_proposals}

  defp validate_field(:max_retries, v) when not is_integer(v) or v < 0,
    do: {:error, :invalid_max_retries}

  defp validate_field(:timeout_ms, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_timeout_ms}

  defp validate_field(_field, _val), do: :ok

  @doc "Partitions candidates against max_candidates_per_batch."
  @spec apply_candidate_limit(list(), t()) :: {list(), list()}
  def apply_candidate_limit(candidates, %__MODULE__{max_candidates_per_batch: limit})
      when is_list(candidates) and is_integer(limit) and limit > 0 do
    {evaluated, unassessed} = Enum.split(candidates, limit)

    marked_unassessed =
      Enum.map(unassessed, fn item ->
        Map.put(item, :unassessed_reason, :candidate_limit_exceeded)
      end)

    {evaluated, marked_unassessed}
  end

  @doc "Partitions candidate pairs against max_pair_proposals."
  @spec apply_pair_limit(list(), t()) :: {list(), list()}
  def apply_pair_limit(pairs, %__MODULE__{max_pair_proposals: limit})
      when is_list(pairs) and is_integer(limit) and limit > 0 do
    {evaluated, unassessed} = Enum.split(pairs, limit)

    marked_unassessed =
      Enum.map(unassessed, fn item ->
        Map.put(item, :unassessed_reason, :pair_proposal_limit_exceeded)
      end)

    {evaluated, marked_unassessed}
  end

  @doc """
  Computes honest accounting statistics across an inventory domain.
  total == accepted + excluded + unresolved + unassessed
  """
  @spec accounting(map()) :: map()
  def accounting(inventory) when is_map(inventory) do
    accepted = Map.get(inventory, :accepted, [])
    excluded = Map.get(inventory, :excluded, [])
    unresolved = Map.get(inventory, :unresolved, [])
    unassessed = Map.get(inventory, :unassessed, [])

    accepted_cnt = count_items(accepted)
    excluded_cnt = count_items(excluded)
    unresolved_cnt = count_items(unresolved)
    unassessed_cnt = count_items(unassessed)

    total = accepted_cnt + excluded_cnt + unresolved_cnt + unassessed_cnt

    %{
      total: total,
      accepted_count: accepted_cnt,
      excluded_count: excluded_cnt,
      unresolved_count: unresolved_cnt,
      unassessed_count: unassessed_cnt
    }
  end

  defp count_items(items) when is_list(items), do: length(items)
  defp count_items(items) when is_map(items), do: map_size(items)
  defp count_items(items) when is_integer(items) and items >= 0, do: items
  defp count_items(_), do: 0

  @doc "Determines if coverage is complete (zero unassessed and zero unresolved items)."
  @spec coverage_complete?(map()) :: boolean()
  def coverage_complete?(coverage) when is_map(coverage) do
    unassessed = Map.get(coverage, :unassessed, [])
    unresolved = Map.get(coverage, :unresolved, [])

    empty_container?(unassessed) and empty_container?(unresolved)
  end

  defp empty_container?([]), do: true

  defp empty_container?(m) when is_map(m),
    do: map_size(m) == 0 or Enum.all?(Map.values(m), &empty_container?/1)

  defp empty_container?(0), do: true
  defp empty_container?(nil), do: true
  defp empty_container?(_), do: false
end

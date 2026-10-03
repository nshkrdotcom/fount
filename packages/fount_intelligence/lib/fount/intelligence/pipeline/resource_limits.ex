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
            max_context_tokens: 16_000,
            max_pair_proposals: 500,
            max_candidates_per_batch: 32,
            max_retries: 3,
            max_concurrency: 8,
            timeout_ms: 30_000

  @type t :: %__MODULE__{
          max_cost: float(),
          max_pack_size: pos_integer(),
          max_context_bytes: pos_integer(),
          max_context_tokens: pos_integer(),
          max_pair_proposals: pos_integer(),
          max_candidates_per_batch: pos_integer(),
          max_retries: non_neg_integer(),
          max_concurrency: pos_integer(),
          timeout_ms: pos_integer()
        }

  @doc "Constructs a new ResourceLimits struct with optional overrides, validating inputs."
  @spec new(keyword() | map()) :: t()
  def new(opts \\ []) do
    attrs = Map.new(opts)

    limits = %__MODULE__{
      max_cost: parse_cost(attrs),
      max_pack_size: Map.get(attrs, :max_pack_size, 16),
      max_context_bytes: Map.get(attrs, :max_context_bytes, 64_000),
      max_context_tokens: Map.get(attrs, :max_context_tokens, 16_000),
      max_pair_proposals: Map.get(attrs, :max_pair_proposals, 500),
      max_candidates_per_batch: Map.get(attrs, :max_candidates_per_batch, 32),
      max_retries: Map.get(attrs, :max_retries, 3),
      max_concurrency: Map.get(attrs, :max_concurrency, 8),
      timeout_ms: Map.get(attrs, :timeout_ms, 30_000)
    }

    case validate(limits) do
      :ok -> limits
      {:error, reason} -> raise ArgumentError, "Invalid resource limits: #{inspect(reason)}"
    end
  end

  defp parse_cost(attrs) do
    val = Map.get(attrs, :max_cost, 0.15)
    if is_number(val), do: val * 1.0, else: -1.0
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

  defp validate_field(:max_context_bytes, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_max_context_bytes}

  defp validate_field(:max_context_tokens, v) when not is_integer(v) or v <= 0,
    do: {:error, :invalid_max_context_tokens}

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
  Validates that buckets are mutually disjoint and cover the declared inventory.
  """
  @spec accounting(map(), list() | integer() | nil) :: map()
  def accounting(buckets, declared_inventory \\ nil) when is_map(buckets) do
    accepted_items = Map.get(buckets, :accepted, [])
    excluded_items = Map.get(buckets, :excluded, [])
    unresolved_items = Map.get(buckets, :unresolved, [])
    unassessed_items = Map.get(buckets, :unassessed, [])

    accepted = extract_id_set(accepted_items)
    excluded = extract_id_set(excluded_items)
    unresolved = extract_id_set(unresolved_items)
    unassessed = extract_id_set(unassessed_items)

    intersections = find_bucket_intersections(accepted, excluded, unresolved, unassessed)

    sum_of_unique =
      accepted
      |> MapSet.union(excluded)
      |> MapSet.union(unresolved)
      |> MapSet.union(unassessed)
      |> MapSet.size()

    declared_size = resolve_declared_size(declared_inventory, buckets, sum_of_unique)

    %{
      total: declared_size,
      accepted_count: MapSet.size(accepted),
      excluded_count: MapSet.size(excluded),
      unresolved_count: MapSet.size(unresolved),
      unassessed_count: MapSet.size(unassessed),
      unassessed: unassessed_items,
      unresolved: unresolved_items,
      disjoint?: intersections == [],
      exhaustive?: declared_size == sum_of_unique and intersections == [],
      intersections: intersections
    }
  end

  defp resolve_declared_size(declared, _buckets, _sum) when is_list(declared) do
    length(Enum.uniq(Enum.map(declared, &item_to_id/1)))
  end

  defp resolve_declared_size(declared, _buckets, _sum) when is_struct(declared, MapSet) do
    MapSet.size(declared)
  end

  defp resolve_declared_size(declared, _buckets, _sum)
       when is_integer(declared) and declared >= 0 do
    declared
  end

  defp resolve_declared_size(_declared, buckets, sum) do
    case buckets[:total] do
      t when is_integer(t) and t >= 0 -> t
      _ -> sum
    end
  end

  defp extract_id_set(items) when is_list(items) do
    MapSet.new(Enum.map(items, &item_to_id/1))
  end

  defp extract_id_set(items) when is_map(items) do
    MapSet.new(Enum.map(Map.keys(items), &to_string/1))
  end

  defp extract_id_set(_), do: MapSet.new()

  defp item_to_id(%{id: id}) when not is_nil(id), do: to_string(id)
  defp item_to_id(%{"id" => id}) when not is_nil(id), do: to_string(id)
  defp item_to_id(id) when is_binary(id) or is_atom(id) or is_integer(id), do: to_string(id)
  defp item_to_id(other), do: inspect(other)

  defp find_bucket_intersections(acc, exc, unr, una) do
    pairs = [
      {:accepted, :excluded, MapSet.intersection(acc, exc)},
      {:accepted, :unresolved, MapSet.intersection(acc, unr)},
      {:accepted, :unassessed, MapSet.intersection(acc, una)},
      {:excluded, :unresolved, MapSet.intersection(exc, unr)},
      {:excluded, :unassessed, MapSet.intersection(exc, una)},
      {:unresolved, :unassessed, MapSet.intersection(unr, una)}
    ]

    Enum.flat_map(pairs, fn {b1, b2, set} ->
      if MapSet.size(set) > 0, do: [{b1, b2, MapSet.to_list(set)}], else: []
    end)
  end

  @doc "Determines if coverage is complete (zero unassessed, zero unresolved, zero conflicts, and exhaustive/disjoint)."
  @spec coverage_complete?(map()) :: boolean()
  def coverage_complete?(coverage) when is_map(coverage) do
    unassessed_empty = check_container_or_count(coverage, :unassessed, :unassessed_count)
    unresolved_empty = check_container_or_count(coverage, :unresolved, :unresolved_count)
    conflicts_empty = check_container_or_count(coverage, :conflicts, :conflicts_count)

    exhaustive =
      case Map.get(coverage, :exhaustive?) do
        nil -> true
        val -> val == true
      end

    unassessed_empty and unresolved_empty and conflicts_empty and exhaustive
  end

  defp check_container_or_count(coverage, key, count_key) do
    case Map.get(coverage, key) || Map.get(coverage, to_string(key)) do
      nil ->
        count = Map.get(coverage, count_key) || Map.get(coverage, to_string(count_key))
        is_nil(count) or count == 0

      val ->
        empty_container?(val)
    end
  end

  defp empty_container?([]), do: true

  defp empty_container?(m) when is_map(m),
    do: map_size(m) == 0 or Enum.all?(Map.values(m), &empty_container?/1)

  defp empty_container?(0), do: true
  defp empty_container?(nil), do: true
  defp empty_container?(_), do: false
end

defmodule Fount.Intelligence.Pipeline.Budget do
  @moduledoc """
  In-memory estimated spending ledger for pipeline execution.

  Reserves estimates before concurrent dispatch and stops additional batches when
  estimated exposure reaches the configured limit (default $0.15). Provider usage
  is retained separately; estimates are not a guarantee of the final billed cost.
  Durable call accounting and replay protection belong to the existing Run store.

  Uses normalized 6-decimal precision arithmetic to eliminate IEEE 754 float jitter
  (e.g. 0.1 + 0.1 + 0.1 == 0.30).
  """

  @enforce_keys [:max_cost]
  defstruct [
    :max_cost,
    settled_cost: 0.0,
    reserved_cost: 0.0,
    unknown_exposure: 0.0,
    exposure_state: :estimated,
    dispatched_count: 0,
    settled_count: 0,
    exhausted?: false
  ]

  @type t :: %__MODULE__{
          max_cost: float(),
          settled_cost: float(),
          reserved_cost: float(),
          unknown_exposure: float(),
          exposure_state: :exact | :estimated | :unknown,
          dispatched_count: non_neg_integer(),
          settled_count: non_neg_integer(),
          exhausted?: boolean()
        }

  @default_max_cost 0.15

  @doc "Builds a new budget ledger with the given maximum dollar limit."
  @spec new(float() | keyword() | map()) :: t()
  def new(opts \\ [])

  def new(max_cost) when is_number(max_cost) do
    %__MODULE__{max_cost: round_currency(max_cost)}
  end

  def new(opts) when is_list(opts) do
    max_cost = Keyword.get(opts, :max_cost, @default_max_cost)
    %__MODULE__{max_cost: round_currency(max_cost)}
  end

  def new(%{"max_cost" => max_cost}) when is_number(max_cost) do
    %__MODULE__{max_cost: round_currency(max_cost)}
  end

  def new(%{max_cost: max_cost}) when is_number(max_cost) do
    %__MODULE__{max_cost: round_currency(max_cost)}
  end

  def new(_), do: %__MODULE__{max_cost: @default_max_cost}

  @doc """
  Attempts to reserve estimated cost before a remote dispatch.
  Returns `{:ok, updated_budget}` if settled + reserved + est <= max_cost,
  otherwise returns `{:error, :budget_exhausted, budget}`.
  """
  @spec reserve(t(), float()) :: {:ok, t()} | {:error, :budget_exhausted, t()}
  def reserve(%__MODULE__{exhausted?: true} = budget, _est_cost) do
    {:error, :budget_exhausted, budget}
  end

  def reserve(%__MODULE__{} = budget, est_cost) when is_number(est_cost) and est_cost >= 0 do
    est = round_currency(est_cost)

    total_projected =
      round_currency(budget.settled_cost + budget.reserved_cost + budget.unknown_exposure + est)

    if total_projected <= budget.max_cost do
      {:ok,
       %{
         budget
         | reserved_cost: round_currency(budget.reserved_cost + est),
           dispatched_count: budget.dispatched_count + 1
       }}
    else
      {:error, :budget_exhausted, %{budget | exhausted?: true}}
    end
  end

  @doc """
  Settles a completed dispatch by replacing its reserved estimate with actual cost.
  Strictly latches exhausted? if settled cost reaches or exceeds max_cost.
  """
  @spec settle(t(), float(), float()) :: t()
  def settle(%__MODULE__{} = budget, actual_cost, reserved_cost)
      when is_number(actual_cost) and is_number(reserved_cost) do
    actual = round_currency(max(0.0, actual_cost * 1.0))
    res = round_currency(max(0.0, reserved_cost * 1.0))

    new_reserved = round_currency(max(0.0, budget.reserved_cost - res))
    new_settled = round_currency(budget.settled_cost + actual)

    exhausted? =
      budget.exhausted? or round_currency(new_settled + new_reserved) >= budget.max_cost

    %{
      budget
      | reserved_cost: new_reserved,
        settled_cost: new_settled,
        settled_count: budget.settled_count + 1,
        exhausted?: exhausted?
    }
  end

  @doc "Releases an unfulfilled reservation (e.g. on client error before dispatch)."
  @spec release_reservation(t(), float()) :: t()
  def release_reservation(%__MODULE__{} = budget, reserved_cost)
      when is_number(reserved_cost) and reserved_cost >= 0 do
    res = round_currency(reserved_cost)
    new_reserved = round_currency(max(0.0, budget.reserved_cost - res))
    %{budget | reserved_cost: new_reserved}
  end

  def release_reservation(%__MODULE__{} = budget, _negative), do: budget

  @doc """
  Records unknown exposure for calls that errored or failed acknowledgment after dispatch,
  moving the reserved estimate to unknown exposure instead of releasing it.
  """
  @spec record_unknown_exposure(t(), float(), float()) :: t()
  def record_unknown_exposure(%__MODULE__{} = budget, unknown_cost, reserved_cost)
      when is_number(unknown_cost) and is_number(reserved_cost) do
    unknown = round_currency(max(0.0, unknown_cost * 1.0))
    res = round_currency(max(0.0, reserved_cost * 1.0))

    new_reserved = round_currency(max(0.0, budget.reserved_cost - res))
    new_unknown = round_currency(budget.unknown_exposure + unknown)

    %{
      budget
      | reserved_cost: new_reserved,
        unknown_exposure: new_unknown,
        exposure_state: :unknown
    }
  end

  @doc "Returns the remaining spendable amount in dollars."
  @spec remaining(t()) :: float()
  def remaining(%__MODULE__{} = budget) do
    spent_or_reserved =
      round_currency(budget.settled_cost + budget.reserved_cost + budget.unknown_exposure)

    round_currency(max(0.0, budget.max_cost - spent_or_reserved))
  end

  defp round_currency(val) when is_number(val) do
    Float.round(val * 1.0, 6)
  end
end

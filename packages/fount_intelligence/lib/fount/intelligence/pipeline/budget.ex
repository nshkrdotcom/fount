defmodule Fount.Intelligence.Pipeline.Budget do
  @moduledoc """
  Durable spending budget ledger for pipeline execution.

  Enforces strict financial limits on remote provider dispatches (System One,
  Inference) to prevent runaway charges. Default max cost is $0.15 to strictly
  preserve user credits.

  Supports atomic pre-dispatch reservations and post-response settlement.
  """

  @enforce_keys [:max_cost]
  defstruct [
    :max_cost,
    settled_cost: 0.0,
    reserved_cost: 0.0,
    dispatched_count: 0,
    settled_count: 0,
    exhausted?: false
  ]

  @type t :: %__MODULE__{
          max_cost: float(),
          settled_cost: float(),
          reserved_cost: float(),
          dispatched_count: non_neg_integer(),
          settled_count: non_neg_integer(),
          exhausted?: boolean()
        }

  @default_max_cost 0.15

  @doc "Builds a new budget ledger with the given maximum dollar limit."
  @spec new(float() | keyword() | map()) :: t()
  def new(opts \\ [])

  def new(max_cost) when is_number(max_cost) do
    %__MODULE__{max_cost: max_cost * 1.0}
  end

  def new(opts) when is_list(opts) do
    max_cost = Keyword.get(opts, :max_cost, @default_max_cost) * 1.0
    %__MODULE__{max_cost: max_cost}
  end

  def new(%{"max_cost" => max_cost}) when is_number(max_cost) do
    %__MODULE__{max_cost: max_cost * 1.0}
  end

  def new(%{max_cost: max_cost}) when is_number(max_cost) do
    %__MODULE__{max_cost: max_cost * 1.0}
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
    est = est_cost * 1.0

    if budget.settled_cost + budget.reserved_cost + est <= budget.max_cost do
      {:ok,
       %{
         budget
         | reserved_cost: budget.reserved_cost + est,
           dispatched_count: budget.dispatched_count + 1
       }}
    else
      {:error, :budget_exhausted, %{budget | exhausted?: true}}
    end
  end

  @doc """
  Settles a completed dispatch by replacing its reserved estimate with actual cost.
  """
  @spec settle(t(), float(), float()) :: t()
  def settle(%__MODULE__{} = budget, actual_cost, reserved_cost)
      when is_number(actual_cost) and is_number(reserved_cost) do
    actual = max(0.0, actual_cost * 1.0)
    res = max(0.0, reserved_cost * 1.0)

    new_reserved = max(0.0, budget.reserved_cost - res)
    new_settled = max(0.0, budget.settled_cost + actual)

    %{
      budget
      | reserved_cost: new_reserved,
        settled_cost: new_settled,
        settled_count: budget.settled_count + 1,
        exhausted?: budget.exhausted? or (new_settled + new_reserved >= budget.max_cost)
    }
  end

  @doc "Releases an unfulfilled reservation (e.g. on client error before dispatch)."
  @spec release_reservation(t(), float()) :: t()
  def release_reservation(%__MODULE__{} = budget, reserved_cost) when is_number(reserved_cost) do
    res = reserved_cost * 1.0
    new_reserved = max(0.0, budget.reserved_cost - res)
    %{budget | reserved_cost: new_reserved}
  end

  @doc "Returns the remaining spendable amount in dollars."
  @spec remaining(t()) :: float()
  def remaining(%__MODULE__{} = budget) do
    max(0.0, budget.max_cost - (budget.settled_cost + budget.reserved_cost))
  end
end

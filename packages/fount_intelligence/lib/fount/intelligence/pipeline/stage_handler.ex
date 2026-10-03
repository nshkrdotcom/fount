defmodule Fount.Intelligence.Pipeline.StageHandler do
  @moduledoc """
  Behaviour for pipeline stage execution.

  Handlers can implement generic execution or specialize item-level
  transformations for System One batching and question packing.
  """

  alias Fount.Intelligence.Pipeline.Context

  @doc """
  Executes the stage given the current pipeline context, dependency artifacts, and stage configuration.
  Returns `{:ok, result_data}` or `{:error, reason}`.
  """
  @callback execute(context :: Context.t(), inputs :: %{atom() => term()}, config :: map()) ::
              {:ok, term()} | {:error, term()}

  @doc """
  Optional: extracts work items from upstream inputs for batch or pack stages.
  """
  @callback items(context :: Context.t(), inputs :: %{atom() => term()}) :: [term()]

  @doc """
  Optional: transforms an individual candidate item into a System One evaluation state.
  """
  @callback to_state(item :: term(), context :: Context.t()) :: term()

  @optional_callbacks [items: 2, to_state: 2]
end

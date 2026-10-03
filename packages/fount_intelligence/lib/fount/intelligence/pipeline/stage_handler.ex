defmodule Fount.Intelligence.Pipeline.StageHandler do
  @moduledoc """
  Behaviour for pipeline stage execution.

  Handlers can implement generic execution or specialize item-level
  transformations for System One batching, question packing, and targeted inference.
  """

  alias Fount.Intelligence.Pipeline.Context

  @doc """
  Executes the stage given the current pipeline context, dependency artifacts, and stage configuration.
  Returns `{:ok, result_data}` or `{:error, reason}`.
  """
  @callback execute(context :: Context.t(), inputs :: %{atom() => term()}, config :: map()) ::
              {:ok, term()} | {:error, term()}

  @doc """
  Optional: extracts work items from upstream inputs for batch stages.
  """
  @callback items(context :: Context.t(), inputs :: %{atom() => term()}) :: [term()]

  @doc """
  Optional: extracts pre-packaged question packs from upstream inputs for pack stages.
  """
  @callback packs(context :: Context.t(), inputs :: %{atom() => term()}) :: [term()]

  @doc """
  Optional: transforms an individual candidate item into a System One evaluation state.
  """
  @callback to_state(item :: term(), context :: Context.t()) :: term()

  @doc """
  Optional: transforms a pack of candidate items into an evaluation pack request.
  """
  @callback to_pack(pack :: term(), context :: Context.t()) :: term()

  @doc """
  Optional: custom evaluator for an individual pack.
  """
  @callback evaluate_pack(
              pack :: term(),
              context :: Context.t(),
              budget :: term(),
              config :: map()
            ) ::
              {:ok, term(), term()} | {:error, term()}

  @doc """
  Optional: extracts escalated items requiring targeted high-confidence inference.
  """
  @callback escalated_items(context :: Context.t(), inputs :: %{atom() => term()}) :: [term()]

  @doc """
  Optional: executes custom targeted inference on an individual escalated item.
  """
  @callback call_inference(item :: term(), context :: Context.t(), config :: map()) ::
              {:ok, term()} | {:error, term()}

  @optional_callbacks [
    execute: 3,
    items: 2,
    packs: 2,
    to_state: 2,
    to_pack: 2,
    evaluate_pack: 4,
    escalated_items: 2,
    call_inference: 3
  ]
end

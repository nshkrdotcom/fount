defmodule Fount.Intelligence.Pipeline.Context do
  @moduledoc """
  Execution context passed through pipeline stages.

  Maintains immutable stage artifacts, service clients, and the atomic budget ledger.
  """

  alias Fount.Intelligence.Pipeline.{Artifact, Budget, Definition, ResourceLimits}

  defstruct [
    :run_id,
    :definition,
    :source,
    services: %{},
    artifacts: %{},
    budget: %Budget{max_cost: 0.15},
    opts: []
  ]

  @type t :: %__MODULE__{
          run_id: String.t() | nil,
          definition: Definition.t() | nil,
          source: term(),
          services: map(),
          artifacts: %{atom() => Artifact.t()},
          budget: Budget.t(),
          opts: keyword()
        }

  @doc "Initializes a context struct."
  @spec new(keyword() | map()) :: t()
  def new(attrs \\ []) do
    attrs = Map.new(attrs)

    max_cost =
      get_in(attrs, [:definition, Access.key(:resource_policy, %{}), :max_cost]) ||
        Map.get(attrs, :max_cost, 0.15)

    %__MODULE__{
      run_id: Map.get(attrs, :run_id),
      definition: Map.get(attrs, :definition),
      source: Map.get(attrs, :source),
      services: Map.get(attrs, :services, %{}),
      artifacts: Map.get(attrs, :artifacts, %{}),
      budget: Budget.new(max_cost),
      opts: Map.get(attrs, :opts, [])
    }
  end

  @doc "Returns the configured ResourceLimits for this context."
  @spec resource_limits(t()) :: ResourceLimits.t()
  def resource_limits(%__MODULE__{} = context) do
    Keyword.get(context.opts, :resource_limits) ||
      get_in(context.definition, [Access.key(:resource_policy, %{}), :limits]) ||
      ResourceLimits.new(
        get_in(context.definition, [Access.key(:resource_policy, %{})]) || []
      )
  end

  @doc "Returns the caller's selected screenplay, or parses source for standalone execution."
  def screenplay(%__MODULE__{} = context) do
    Keyword.get(context.opts, :screenplay) ||
      get_in(context.artifacts, [:extract_candidates, Access.key(:data, %{}), :screenplay]) ||
      Fount.Screenplay.from_document(Fount.parse!(context.source), cast_resolution: :manual)
  end

  @doc "Masks inadmissible inline notes and boneyards without shifting source byte offsets."
  def admissible_text(text) when is_binary(text) do
    Regex.replace(~r/\[\[.*?\]\]|\/\*.*?\*\//s, text, fn hidden ->
      :binary.copy(" ", byte_size(hidden))
    end)
  end

  @doc "Stores a stage artifact in context."
  @spec put_artifact(t(), Artifact.t()) :: t()
  def put_artifact(%__MODULE__{} = ctx, %Artifact{} = artifact) do
    %{ctx | artifacts: Map.put(ctx.artifacts, artifact.stage_id, artifact)}
  end

  @doc "Fetches an artifact by stage ID."
  @spec get_artifact(t(), atom()) :: {:ok, Artifact.t()} | :error
  def get_artifact(%__MODULE__{} = ctx, stage_id) when is_atom(stage_id) do
    Map.fetch(ctx.artifacts, stage_id)
  end

  @doc "Fetches raw data of an artifact by stage ID."
  @spec get_data(t(), atom()) :: term() | nil
  def get_data(%__MODULE__{} = ctx, stage_id) when is_atom(stage_id) do
    case Map.get(ctx.artifacts, stage_id) do
      %Artifact{data: data} -> data
      _ -> nil
    end
  end
end

defmodule Fount.Intelligence.Pipeline.Definition do
  @moduledoc """
  Pipeline definition contract.

  Defines a declarative graph of stages, declared service bindings,
  and resource policies.
  """

  alias Fount.Intelligence.Pipeline.Stage

  @enforce_keys [:id, :version, :stages]
  defstruct [
    :id,
    :version,
    name: "",
    stages: [],
    services: %{},
    resource_policy: %{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t() | atom(),
          version: pos_integer(),
          name: String.t(),
          stages: [Stage.t()],
          services: map(),
          resource_policy: map(),
          metadata: map()
        }

  @doc "Validates and constructs a pipeline definition struct."
  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_list(attrs) or is_map(attrs) do
    attrs = Map.new(attrs)

    id = Map.get(attrs, :id) || Map.get(attrs, "id")
    version = Map.get(attrs, :version) || Map.get(attrs, "version", 1)
    raw_stages = Map.get(attrs, :stages) || Map.get(attrs, "stages", [])

    with :ok <- validate_id(id),
         :ok <- validate_version(version),
         {:ok, stages} <- parse_stages(raw_stages),
         :ok <- validate_unique_stage_ids(stages),
         :ok <- validate_dependencies(stages) do
      definition = %__MODULE__{
        id: id,
        version: version,
        name: Map.get(attrs, :name) || Map.get(attrs, "name", to_string(id)),
        stages: stages,
        services: Map.get(attrs, :services) || Map.get(attrs, "services", %{}),
        resource_policy:
          Map.get(attrs, :resource_policy) || Map.get(attrs, "resource_policy", %{}),
        metadata: Map.get(attrs, :metadata) || Map.get(attrs, "metadata", %{})
      }

      {:ok, definition}
    end
  end

  @doc "Builds a definition struct or raises on error."
  @spec new!(keyword() | map()) :: t()
  def new!(attrs) do
    case new(attrs) do
      {:ok, defn} -> defn
      {:error, reason} -> raise ArgumentError, "Invalid pipeline definition: #{inspect(reason)}"
    end
  end

  defp validate_id(id) when is_atom(id) or is_binary(id), do: :ok
  defp validate_id(_), do: {:error, :invalid_pipeline_id}

  defp validate_version(v) when is_integer(v) and v > 0, do: :ok
  defp validate_version(_), do: {:error, :invalid_pipeline_version}

  defp parse_stages(stages) when is_list(stages) do
    Enum.reduce_while(stages, {:ok, []}, fn
      %Stage{} = stage, {:ok, acc} ->
        {:cont, {:ok, [stage | acc]}}

      map, {:ok, acc} when is_map(map) or is_list(map) ->
        case Stage.new(map) do
          {:ok, stage} -> {:cont, {:ok, [stage | acc]}}
          {:error, _} = err -> {:halt, err}
        end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp validate_unique_stage_ids(stages) do
    ids = Enum.map(stages, & &1.id)

    if length(ids) == length(Enum.uniq(ids)) do
      :ok
    else
      {:error, :duplicate_stage_ids}
    end
  end

  defp validate_dependencies(stages) do
    all_ids = MapSet.new(Enum.map(stages, & &1.id))

    missing =
      stages
      |> Enum.flat_map(fn s ->
        Enum.reject(s.depends_on, &MapSet.member?(all_ids, &1))
      end)

    if Enum.empty?(missing) do
      :ok
    else
      {:error, {:missing_dependencies, missing}}
    end
  end
end

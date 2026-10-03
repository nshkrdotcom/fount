defmodule Fount.Intelligence.Pipeline.Stage do
  @moduledoc """
  Stage declaration in a semantic pipeline.

  Stages declare their execution type, handler, upstream dependencies,
  configuration parameters (such as `Prepared` question sets or inference schemas),
  confidence routing rules, and validators.
  """

  @valid_types ~w(deterministic system_one_batch system_one_pack inference_targeted assembly publication)a

  @enforce_keys [:id, :type]
  defstruct [
    :id,
    :type,
    :handler,
    depends_on: [],
    config: %{},
    routing: %{},
    validators: [],
    metadata: %{}
  ]

  @type stage_type ::
          :deterministic
          | :system_one_batch
          | :system_one_pack
          | :inference_targeted
          | :assembly
          | :publication

  @type t :: %__MODULE__{
          id: atom(),
          type: stage_type(),
          handler: module() | function() | nil,
          depends_on: [atom()],
          config: map(),
          routing: map(),
          validators: [module() | function()],
          metadata: map()
        }

  @doc "Builds and validates a stage struct."
  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_list(attrs) or is_map(attrs) do
    attrs = Map.new(attrs)
    id = Map.get(attrs, :id) || Map.get(attrs, "id")
    type = Map.get(attrs, :type) || Map.get(attrs, "type")

    with :ok <- validate_id(id),
         {:ok, type_atom} <- validate_type(type) do
      {:ok, build_struct(id, type_atom, attrs)}
    end
  end

  defp build_struct(id, type_atom, attrs) do
    %__MODULE__{
      id: id,
      type: type_atom,
      handler: Map.get(attrs, :handler) || Map.get(attrs, "handler"),
      depends_on: normalize_deps(Map.get(attrs, :depends_on) || Map.get(attrs, "depends_on", [])),
      config: Map.get(attrs, :config) || Map.get(attrs, "config", %{}),
      routing: Map.get(attrs, :routing) || Map.get(attrs, "routing", %{}),
      validators: Map.get(attrs, :validators) || Map.get(attrs, "validators", []),
      metadata: Map.get(attrs, :metadata) || Map.get(attrs, "metadata", %{})
    }
  end

  @doc "Builds a stage struct or raises on invalid attributes."
  @spec new!(keyword() | map()) :: t()
  def new!(attrs) do
    case new(attrs) do
      {:ok, stage} -> stage
      {:error, reason} -> raise ArgumentError, "Invalid stage: #{inspect(reason)}"
    end
  end

  defp validate_id(id) when is_atom(id) and not is_nil(id), do: :ok
  defp validate_id(_), do: {:error, :invalid_stage_id}

  defp validate_type(type) when type in @valid_types, do: {:ok, type}

  defp validate_type(type) when is_binary(type) do
    atom = String.to_existing_atom(type)
    if atom in @valid_types, do: {:ok, atom}, else: {:error, {:unsupported_stage_type, type}}
  rescue
    ArgumentError -> {:error, {:unsupported_stage_type, type}}
  end

  defp validate_type(type), do: {:error, {:unsupported_stage_type, type}}

  defp normalize_deps(deps) when is_list(deps), do: Enum.map(deps, &to_atom/1)
  defp normalize_deps(_), do: []

  defp to_atom(val) when is_atom(val), do: val
  defp to_atom(val) when is_binary(val), do: String.to_atom(val)
end

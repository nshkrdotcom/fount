defmodule Fount.Intelligence.Pipeline.Artifact do
  @moduledoc """
  Immutable stage artifact container.

  Stores the output of a pipeline stage along with its schema version,
  content hash, source binding, and execution metadata. Downstream stages
  reference artifacts by content hash rather than copying payloads.
  """

  @enforce_keys [:stage_id, :schema, :content_hash, :data]
  defstruct [
    :stage_id,
    :schema,
    :content_hash,
    :data,
    metadata: %{},
    inserted_at: nil
  ]

  @type t :: %__MODULE__{
          stage_id: atom(),
          schema: String.t(),
          content_hash: String.t(),
          data: term(),
          metadata: map(),
          inserted_at: DateTime.t() | nil
        }

  @doc """
  Builds a new immutable artifact, computing its SHA-256 content hash deterministically.
  """
  @spec new(atom(), term(), term(), map()) :: t()
  def new(stage_id, schema, data, metadata \\ %{}) when is_atom(stage_id) do
    schema_str =
      cond do
        is_binary(schema) -> schema
        is_atom(schema) -> Atom.to_string(schema)
        is_map(schema) -> Jason.encode!(schema)
        true -> inspect(schema)
      end

    content_hash = compute_hash(data)

    %__MODULE__{
      stage_id: stage_id,
      schema: schema_str,
      content_hash: content_hash,
      data: data,
      metadata: metadata,
      inserted_at: DateTime.utc_now()
    }
  end

  defp compute_hash(data) do
    binary =
      case Jason.encode(data) do
        {:ok, json} -> json
        {:error, _} -> :erlang.term_to_binary(data)
      end

    :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
  end
end

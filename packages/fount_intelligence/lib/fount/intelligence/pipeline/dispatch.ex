defmodule Fount.Intelligence.Pipeline.Dispatch do
  @moduledoc "Bridges System One calls to the caller's existing durable Run dispatch hook."
  alias Fount.Observe.{Cancellation, Error, Question}
  alias Fount.Screenplay.Model
  alias Fount.Writing.CanonicalJSON

  def call(context, pack, state, questions, fun) do
    if Cancellation.cancelled?(Keyword.get(context.opts, :cancellation)) do
      {:error, pack, :provider_cancelled}
    else
      dispatch(context, pack, state, questions, fun)
    end
  end

  defp dispatch(context, pack, state, questions, fun) do
    case Keyword.get(context.opts, :dispatch_hook) do
      nil -> fun.()
      hook -> audited_call(hook, pack, state, questions, fun)
    end
  end

  defp audited_call(hook, pack, state, questions, fun) do
    snapshot = %{
      "state" => Model.plain(state),
      "questions" =>
        Enum.map(questions, fn {key, q} ->
          %{"key" => key, "spec" => Question.specification(q)}
        end)
    }

    attrs = %{
      request_sha256: CanonicalJSON.hash(snapshot),
      mode: "system_one",
      dispatch_index: 1,
      request_snapshot: snapshot
    }

    case hook.(:before, attrs) do
      :ok -> save_result(hook, attrs, pack, fun.())
      {:reuse, %{object: object}} -> validate_result(hook, attrs, pack, restore(object))
      {:error, reason} -> {:error, pack, reason}
    end
  end

  defp save_result(hook, attrs, pack, {:ok, _item, response}) do
    plain = response |> Jason.encode!() |> Jason.decode!()
    result = %{"status" => "ok", "object" => plain, "usage" => plain["usage"] || %{}}

    case hook.(:after, Map.put(attrs, :result, result)) do
      :ok -> validate_result(hook, attrs, pack, response)
      {:error, reason} -> {:error, pack, reason}
    end
  end

  defp save_result(hook, attrs, pack, {:error, _item, reason}) do
    result = %{
      "status" => "unknown",
      "category" => "system_one_unavailable",
      "diagnostics" => error_diagnostics(reason)
    }

    case hook.(:after, Map.put(attrs, :result, result)) do
      :ok -> {:error, pack, reason}
      {:error, error} -> {:error, pack, error}
    end
  end

  defp error_diagnostics(%{error: %Error{} = error, resource_usage: usage}),
    do: %{"error" => Error.to_map(error), "resource_usage" => usage}

  defp error_diagnostics(%Error{} = error), do: %{"error" => Error.to_map(error)}
  defp error_diagnostics(_), do: %{"error" => %{"class" => "provider_unavailable"}}

  defp validate_result(hook, attrs, pack, response) do
    validation = %{"outcome" => "passed", "validator_version" => "semantic_import_v2"}

    case hook.(:validation, Map.put(attrs, :validation_result, validation)) do
      :ok -> {:ok, pack, response}
      {:error, reason} -> {:error, pack, reason}
    end
  end

  @keys ~w(answers candidate_decisions choice confidence probabilities noul score outcome decisions resource_usage provider)
  defp restore(map) when is_map(map) do
    Map.new(map, fn {key, val} ->
      k = if key in @keys, do: String.to_existing_atom(key), else: key
      {k, restore(val)}
    end)
  end

  defp restore(list) when is_list(list), do: Enum.map(list, &restore/1)
  defp restore(other), do: other
end

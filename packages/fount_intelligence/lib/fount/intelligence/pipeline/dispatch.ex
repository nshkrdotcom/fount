defmodule Fount.Intelligence.Pipeline.Dispatch do
  @moduledoc "Bridges System One calls to the caller's existing durable Run dispatch hook."
  alias Fount.Observe.{Cancellation, Question}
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
      "state" => state,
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
      {:reuse, %{object: object}} -> {:ok, pack, restore(object)}
      {:error, reason} -> {:error, pack, reason}
    end
  end

  defp save_result(hook, attrs, pack, {:ok, _item, response}) do
    plain = response |> Jason.encode!() |> Jason.decode!()
    result = %{"status" => "ok", "object" => plain, "usage" => plain["usage"] || %{}}

    case hook.(:after, Map.put(attrs, :result, result)) do
      :ok -> {:ok, pack, response}
      {:error, reason} -> {:error, pack, reason}
    end
  end

  defp save_result(hook, attrs, pack, {:error, _item, reason}) do
    result = %{"status" => "unknown", "category" => "system_one_unavailable"}

    case hook.(:after, Map.put(attrs, :result, result)) do
      :ok -> {:error, pack, reason}
      {:error, error} -> {:error, pack, error}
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

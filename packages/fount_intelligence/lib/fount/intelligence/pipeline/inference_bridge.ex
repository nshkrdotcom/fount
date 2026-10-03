defmodule Fount.Intelligence.Pipeline.InferenceBridge do
  @moduledoc """
  Explicit bridge between the Pipeline Runner and Inference services.

  Translates individual escalated candidates/items into structured-output
  inference requests, executes via Inference.complete/3, validates the returned
  JSON schema/fields, and extracts normalized usage and costs.
  """

  @valid_roles ~w(speech printed direction)

  @doc """
  Resolves a single item using the provided inference client.
  """
  def resolve_item(client, item, config, context) do
    cond do
      is_function(client, 2) ->
        invoke_fun(client, item, config)

      is_map(client) and (Map.has_key?(client, :adapter) or is_struct(client)) ->
        complete_with_inference_client(client, item, config, context)

      true ->
        {:error, item, :unsupported_inference_client}
    end
  rescue
    e -> {:error, item, {:worker_exception, Exception.message(e)}}
  catch
    :exit, reason -> {:error, item, {:worker_exit, reason}}
  end

  defp invoke_fun(fun, item, config) do
    case fun.(item, config) do
      {:ok, out} -> validate_and_normalize_output(item, out)
      {:ok, it, out} -> validate_and_normalize_output(it, out)
      {:error, reason} -> {:error, item, reason}
      {:error, it, reason} -> {:error, it, reason}
      other -> {:error, item, {:unexpected_inference_result, other}}
    end
  end

  defp complete_with_inference_client(client, item, _config, _context) do
    prompt = build_prompt(item)
    opts = [response_format: :json, temperature: 0.0]

    client
    |> invoke_completion(prompt, opts)
    |> handle_completion_response(item)
  end

  defp invoke_completion(client, prompt, opts) do
    mod = completion_module(client)

    if mod && Code.ensure_loaded?(mod) && function_exported?(mod, :complete, 3) do
      mod.complete(client, prompt, opts)
    else
      {:error, :inference_module_not_available}
    end
  end

  defp handle_completion_response({:ok, %{object: obj} = resp}, item) when is_map(obj) do
    usage = extract_usage(resp)
    validate_and_normalize_output(item, Map.put(obj, "usage", usage))
  end

  defp handle_completion_response({:ok, %{text: text} = resp}, item) when is_binary(text) do
    usage = extract_usage(resp)
    parse_and_validate_json(text, usage, item)
  end

  defp handle_completion_response({:error, error}, item), do: {:error, item, error}
  defp handle_completion_response(other, item), do: {:error, item, {:unexpected_response, other}}

  defp parse_and_validate_json(text, usage, item) do
    case Jason.decode(text) do
      {:ok, parsed} when is_map(parsed) ->
        validate_and_normalize_output(item, Map.put(parsed, "usage", usage))

      _ ->
        {:error, item, {:invalid_json_response, text}}
    end
  end

  def prompt(item), do: build_prompt(item)

  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ~w(role presence delivery confidence),
      "properties" => %{
        "role" => %{"type" => "string", "enum" => @valid_roles ++ ["ambiguous"]},
        "presence" => %{"type" => "boolean"},
        "delivery" => %{"type" => "string", "enum" => ~w(direct off_screen voice_over filtered)},
        "confidence" => %{"type" => "number", "minimum" => 0, "maximum" => 1}
      }
    }
  end

  defp build_prompt(item) do
    name = item_get(item, :text, "text", "UNKNOWN")
    ext = item_ext(item)
    heading = item_get(item, :scene_heading, "scene_heading")
    dialogue = item_get(item, :dialogue, "dialogue")
    action = item_get(item, :adjacent_action, "adjacent_action")

    """
    You are an expert screenplay script analyst. Classify this screenplay character cue element:

    Cue Name: #{name}
    Extension: #{ext}
    Scene Heading: #{heading}
    Spoken Dialogue: #{dialogue}
    Adjacent Action: #{action}

    Respond strictly with a JSON object containing:
    - "role": "speech" (if speaking character), "printed" (if sign, insert, chyron, document), or "direction" (if technical direction)
    - "presence": true (if character is physically present in scene) or false (if off-screen, voice-over, telephone, absent)
    - "delivery": "direct", "off_screen", "voice_over", or "filtered"
    - "confidence": number between 0.0 and 1.0
    """
  end

  defp item_get(item, atom_key, string_key, default \\ "") do
    Map.get(item, atom_key) || Map.get(item, string_key) || default
  end

  defp item_ext(item) do
    item_get(item, :extension, "extension", "")
    |> fallback_ext(item)
  end

  defp fallback_ext("", item), do: item_get(item, :ext, "ext", "")
  defp fallback_ext(ext, _item), do: ext

  @doc """
  Validates and normalizes structured inference output.
  """
  def validate_and_normalize_output(item, out) when is_map(out) do
    case extract_role_str(out) do
      role when role in @valid_roles ->
        build_normalized_role(item, out, role)

      role when role in ["ambiguous", :ambiguous, nil, ""] ->
        {:ok, item, %{"role" => "ambiguous", "status" => "unresolved"}}

      _ ->
        {:ok, item, %{"role" => "unsupported", "status" => "unresolved"}}
    end
  end

  def validate_and_normalize_output(item, _), do: {:error, item, :malformed_output}

  defp extract_role_str(out) do
    case out["role"] || out[:role] do
      nil -> nil
      role -> to_string(role)
    end
  end

  defp build_normalized_role(item, out, role_str) do
    norm_role = String.to_existing_atom(role_str)
    presence = extract_presence(out)
    delivery = normalize_delivery(out["delivery"] || out[:delivery])

    normalized = %{
      "role" => to_string(norm_role),
      "presence" => presence,
      "delivery" => delivery,
      "status" => "resolved",
      "usage" => out["usage"] || out[:usage] || %{},
      "usage_trace" => out["usage_trace"] || []
    }

    {:ok, item, normalized}
  end

  defp extract_presence(out) do
    raw =
      cond do
        Map.has_key?(out, "presence") -> out["presence"]
        Map.has_key?(out, :presence) -> out[:presence]
        Map.has_key?(out, "physical_presence") -> out["physical_presence"]
        Map.has_key?(out, :physical_presence) -> out[:physical_presence]
        true -> nil
      end

    normalize_presence(raw)
  end

  defp normalize_presence(true), do: true
  defp normalize_presence(false), do: false
  defp normalize_presence("true"), do: true
  defp normalize_presence("false"), do: false
  defp normalize_presence(_), do: nil

  defp normalize_delivery(d) when d in [:direct, "direct"], do: :direct
  defp normalize_delivery(d) when d in [:off_screen, "off_screen"], do: :off_screen
  defp normalize_delivery(d) when d in [:voice_over, "voice_over"], do: :voice_over
  defp normalize_delivery(d) when d in [:filtered, "filtered"], do: :filtered
  defp normalize_delivery(_), do: nil

  defp extract_usage(%{usage: u}) when is_map(u), do: u
  defp extract_usage(_), do: %{}

  defp completion_module(client) do
    cond do
      is_struct(client) ->
        client.__struct__
        |> Module.split()
        |> hd()
        |> List.wrap()
        |> Module.concat()

      is_map(client) and Map.has_key?(client, :adapter) ->
        Module.concat(["Infer" <> "ence"])

      true ->
        nil
    end
  end
end

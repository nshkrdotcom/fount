defmodule FountWorkshop.SemanticAssessment do
  @moduledoc "Host-neutral SI02 completion bridge through the existing Inference/ASM contracts."

  alias Fount.Intelligence.{ImportAssessment, ImportCompletion, ImportReview}
  alias Fount.Intelligence.Pipeline.InferenceBridge
  alias Fount.Observe.Cancellation
  alias FountWorkshop.Writing.Completion

  @model "gpt-6.1-sol"
  @effort :low

  defdelegate source_descriptor(screenplay), to: ImportAssessment
  defdelegate plan_source(source, opts), to: ImportAssessment
  defdelegate validate_limits(limits), to: ImportAssessment
  defdelegate assemble(results, reconciliation, binding, opts), to: ImportAssessment
  defdelegate schema_version(), to: ImportAssessment
  defdelegate prompt_version(), to: ImportAssessment
  defdelegate run(source, opts), to: Fount.Intelligence.Pipelines.ScreenplayImport

  defdelegate run_pipeline(source, opts),
    to: Fount.Intelligence.Pipelines.ScreenplayImport,
    as: :run

  defdelegate validate_pipeline_result(result, source, screenplay), to: ImportAssessment

  @doc "Adapts targeted pipeline completions to the existing structured completion lane."
  def pipeline_inference(client, hook, opts) do
    fn item, _config -> pipeline_completion(client, item, hook, opts) end
  end

  defp pipeline_completion(client, item, hook, opts) do
    validator = fn object -> validate_candidate(item, object) end

    case Completion.complete(
           client,
           InferenceBridge.prompt(item),
           InferenceBridge.schema(item),
           validator,
           name: "semantic_candidate",
           inference_options: [model: @model, options: [reasoning_effort: @effort]],
           expected_model: @model,
           decode_repairs: 1,
           transient_retries: 0,
           dispatch_hook: hook,
           audit_validation: true,
           validator_version: ImportAssessment.schema_version(),
           uncertain_transport_errors: true,
           force_json_text: Keyword.get(opts, :force_json_text, false)
         ) do
      {:ok, object, trace} ->
        {:ok, item,
         object |> Map.put("usage_trace", trace) |> Map.put("usage", completion_usage(trace))}

      {:error, reason, _trace} ->
        {:error, item, reason}
    end
  end

  defp completion_usage(trace) do
    costs = Enum.map(trace, &get_in(&1, ["usage", "cost_usd"]))

    if costs != [] and Enum.all?(costs, &(is_number(&1) and &1 >= 0)),
      do: %{"cost_usd" => Enum.sum(costs)},
      else: %{}
  end

  defp validate_candidate(item, object), do: InferenceBridge.validate(item, object)

  def new_cancellation, do: Cancellation.new()
  def cancel(token), do: Cancellation.cancel(token)

  def model, do: @model
  def reasoning_effort, do: @effort

  def build_client(opts \\ []) do
    cli = resolve_executable(Keyword.get(opts, :cli_path, "codex"))

    with :ok <- exact_policy(opts),
         {:ok, client} <-
           Inference.Client.agent_session(%{
             adapter: Inference.Adapters.ASM,
             provider: :codex,
             model: @model,
             adapter_opts: [
               query_opts: [
                 model: @model,
                 reasoning_effort: @effort,
                 cli_path: cli,
                 stream_timeout_ms: 600_000,
                 transport_timeout_ms: 600_000
               ],
               session_opts: [
                 provider: :codex,
                 model: @model,
                 reasoning_effort: @effort,
                 transport_timeout_ms: 600_000,
                 cli_path: cli
               ]
             ],
             metadata: %{purpose: :fount_semantic_import}
           }),
         :ok <- Inference.Client.validate_adapter_kind(client) do
      {:ok, client}
    end
  end

  @doc "Validates the configured lane without dispatching a provider request."
  def preflight(opts \\ []) do
    cli = resolve_executable(Keyword.get(opts, :cli_path, "codex"))

    with :ok <- exact_policy(opts),
         {:ok, preflight} <-
           ASM.Options.preflight(:codex, model: @model, cli_path: cli),
         true <- preflight.common.model == @model or {:error, :semantic_model_policy_mismatch},
         true <- executable?(cli) or {:error, :codex_executable_unavailable},
         {:ok, runtime_auth} <-
           ASM.RuntimeAuth.new("fount-semantic-preflight", :codex,
             provider_account_status:
               if(Keyword.get(opts, :auth_asserted, false), do: :asserted, else: :unknown),
             provider_account_evidence: %{
               host_authorization_asserted: Keyword.get(opts, :auth_asserted, false)
             }
           ),
         true <- auth_available?(runtime_auth) or {:error, :codex_auth_unavailable},
         {:ok, _client} <- build_client(opts) do
      {:ok, %{model: @model, reasoning_effort: @effort, provider: :codex, executable: cli}}
    else
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :semantic_assessment_preflight_failed}
  catch
    _, _ -> {:error, :semantic_assessment_preflight_failed}
  end

  def extract(client, chunk, binding, opts \\ []) do
    opts =
      opts
      |> Keyword.put(:decoded_normalizer, &normalize_extraction(&1, chunk, binding))
      |> Keyword.put(
        :validation_diagnostics,
        &ImportAssessment.validation_diagnostics(&1, chunk, binding)
      )

    prompt = ImportAssessment.extraction_prompt(chunk, binding)

    case Completion.complete(
           client,
           prompt,
           ImportCompletion.schema(chunk, binding),
           &ImportAssessment.validate_chunk(&1, chunk, binding),
           completion_opts(opts, "semantic_import_chunk")
         ) do
      {:ok, proposed, trace} ->
        case validate_extraction_models(trace) do
          :ok -> review_extraction(client, chunk, binding, proposed, trace, opts)
          {:error, reason} -> {:error, reason, trace}
        end

      error ->
        error
    end
  end

  defp validate_extraction_models(trace) do
    models = Enum.map(trace, & &1["model"])

    cond do
      models == [] or Enum.any?(models, &is_nil/1) ->
        {:error, :semantic_returned_model_missing}

      mismatch = Enum.find(models, &(&1 != @model)) ->
        {:error, {:semantic_returned_model_mismatch, mismatch}}

      true ->
        :ok
    end
  end

  defp review_extraction(client, chunk, binding, proposed, trace, opts) do
    case Completion.complete(
           client,
           ImportAssessment.review_prompt(chunk, binding, proposed),
           ImportCompletion.schema(chunk, binding),
           &ImportAssessment.validate_chunk(&1, chunk, binding),
           completion_opts(opts, "semantic_import_review")
         ) do
      {:ok, reviewed, review_trace} ->
        {reviewed, diff} = ImportReview.finalize(proposed, reviewed)

        case ImportAssessment.validate_chunk(reviewed, chunk, binding) do
          :ok ->
            {:ok, reviewed, trace ++ Enum.map(review_trace, &Map.put(&1, "review_diff", diff))}

          {:error, reason} ->
            {:error, reason, trace ++ review_trace}
        end

      {:error, reason, review_trace} ->
        {:error, reason, trace ++ review_trace}
    end
  end

  defp normalize_extraction(object, chunk, binding) do
    with {:ok, expanded} <- ImportCompletion.expand(object, chunk, binding),
         do: ImportAssessment.ground_chunk(expanded, chunk, binding)
  end

  def reconcile(client, chunk_results, opts \\ []) do
    opts =
      Keyword.put(
        opts,
        :max_context_bytes,
        min(Keyword.get(opts, :max_context_bytes, 256_000), 256_000)
      )

    with {:ok, prompt} <-
           ImportAssessment.reconciliation_prompt(
             chunk_results,
             Keyword.take(opts, [:plan, :binding, :max_bytes])
           ) do
      Completion.complete(
        client,
        prompt,
        ImportAssessment.reconciliation_schema(),
        &ImportAssessment.validate_reconciliation(&1, chunk_results),
        completion_opts(opts, "semantic_import_reconcile")
      )
    end
  end

  @doc "Revalidates durable extraction checkpoints against the original source plan."
  def validate_checkpoint(runtime, binding) do
    plan = runtime["plan"]
    results = runtime["chunk_results"] || []

    with :ok <- validate_checkpoint_chunks(results, plan, binding) do
      validate_checkpoint_reconciliation(runtime["reconciliation"], results)
    end
  end

  defp validate_checkpoint_chunks([], nil, _binding), do: :ok

  defp validate_checkpoint_chunks(results, %{"chunks" => chunks}, binding)
       when is_list(results) do
    ids = Enum.map(results, & &1["chunk_id"])

    if length(ids) == length(Enum.uniq(ids)) do
      Enum.reduce_while(results, :ok, fn result, :ok ->
        validate_checkpoint_chunk(result, chunks, binding)
      end)
    else
      {:error, :duplicate_checkpoint_chunk}
    end
  end

  defp validate_checkpoint_chunks(_, _, _), do: {:error, :invalid_checkpoint_chunks}

  defp validate_checkpoint_chunk(result, chunks, binding) do
    case Enum.find(chunks, &(&1["chunk_id"] == result["chunk_id"])) do
      nil ->
        {:halt, {:error, :unknown_checkpoint_chunk}}

      chunk ->
        case ImportAssessment.validate_chunk(result, chunk, binding) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
    end
  end

  defp validate_checkpoint_reconciliation(nil, _results), do: :ok

  defp validate_checkpoint_reconciliation(object, results),
    do: ImportAssessment.validate_reconciliation(object, results)

  defp completion_opts(opts, name) do
    [
      name: name,
      inference_options: [model: @model, options: [reasoning_effort: @effort]],
      decode_repairs: 1,
      uncertain_transport_errors: true,
      force_json_text: Keyword.get(opts, :force_json_text, false),
      max_context_bytes: Keyword.get(opts, :max_context_bytes, 100_000),
      budget: Keyword.get(opts, :budget),
      dispatch_hook: Keyword.get(opts, :dispatch_hook),
      audit_validation: not is_nil(Keyword.get(opts, :dispatch_hook)),
      validator_version: ImportAssessment.schema_version(),
      expected_model: @model,
      validation_diagnostics: Keyword.get(opts, :validation_diagnostics),
      decoded_normalizer: Keyword.get(opts, :decoded_normalizer),
      transient_retries: Keyword.get(opts, :transient_retries, 0),
      reserved_cost_microunits: Keyword.get(opts, :reserved_cost_microunits),
      currency: Keyword.get(opts, :currency)
    ]
  end

  defp exact_policy(opts) do
    model = Keyword.get(opts, :model, @model)
    effort = Keyword.get(opts, :reasoning_effort, @effort)

    if model == @model and effort == @effort,
      do: :ok,
      else: {:error, :semantic_model_policy_mismatch}
  end

  defp executable?(path) when is_binary(path) do
    if Path.type(path) == :absolute,
      do: File.regular?(path),
      else: not is_nil(System.find_executable(path))
  end

  defp resolve_executable(path), do: System.find_executable(path) || path

  defp auth_available?(runtime_auth) do
    metadata = ASM.RuntimeAuth.to_map(runtime_auth)
    status = get_in(metadata, [:provider_account_identity, :identity_status])
    status in [:known, :asserted]
  end
end

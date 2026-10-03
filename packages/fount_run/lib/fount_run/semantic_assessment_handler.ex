defmodule FountRun.SemanticAssessmentHandler do
  @moduledoc "Durable, non-mutating SI02 semantic-import stages."
  @behaviour FountRun.StageHandler

  alias Fount.Persistence, as: CorePersistence
  alias Fount.Writing.CanonicalJSON
  alias FountRun.{DispatchHook, ExecutionStore, Persistence, PipelineRequest}
  alias FountWorkshop.SemanticAssessment

  @stages ~w(semantic_intake semantic_execute semantic_persist)

  @impl true
  def execute(%{"stage" => stage} = claim, opts) when stage in @stages do
    result =
      with {:ok, envelope} <- PipelineRequest.validate(claim["request"]),
           "semantic_import_v2" <- envelope["kind"],
           :ok <- verify_checkpoint(claim, envelope, opts) do
        execute_stage(stage, claim, envelope, opts)
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_semantic_pipeline_request}
      end

    maybe_mark_failure(result, claim, opts)
  end

  def execute(%{"stage" => stage}, _opts), do: {:error, {:invalid_semantic_stage, stage}}
  def execute(_, _opts), do: {:error, :invalid_semantic_claim}

  defp execute_stage("semantic_intake", claim, envelope, opts) do
    request = envelope["semantic_request"]
    repo = Keyword.fetch!(opts, :repo)

    with :ok <- enforce_policy(request),
         {:ok, run} <-
           FountRun.get_run(repo, claim["run_id"], Keyword.fetch!(opts, :actor_context)),
         true <-
           request["screenplay_id"] == run["screenplay_id"] or
             {:error, :semantic_screenplay_binding_mismatch},
         true <-
           request["revision_id"] == run["plan"]["base_revision_id"] or
             {:error, :semantic_revision_binding_mismatch},
         {:ok, screenplay} <-
           CorePersistence.load_revision(
             repo,
             run["screenplay_id"],
             run["plan"]["base_revision_id"]
           ),
         {:ok, descriptor} <- SemanticAssessment.source_descriptor(screenplay),
         :ok <- source_binding(request, descriptor),
         :ok <-
           store_action(opts, :status, %{
             "assessment_id" => request["assessment_id"],
             "status" => "running"
           }),
         {:ok, next} <-
           schedule(
             repo,
             claim,
             "semantic_execute",
             Map.put(envelope, "semantic_runtime", %{
               "source" => descriptor,
               "pipeline" => "generic_v2"
             }),
             opts
           ) do
      {:ok,
       %{
         "status" => "semantic_preflight_saved",
         "scheduled_step_id" => next["id"],
         "model" => request["model"],
         "reasoning_effort" => request["reasoning_effort"],
         "changes_canon" => false,
         "next_stage" => "semantic_execute"
       }}
    end
  end

  defp execute_stage("semantic_execute", claim, envelope, opts) do
    repo = Keyword.fetch!(opts, :repo)
    request = envelope["semantic_request"]
    source = envelope["semantic_runtime"]["source"]
    hook = DispatchHook.new(repo, claim, Keyword.put(opts, :audit_validation, true))

    with {:ok, screenplay} <-
           CorePersistence.load_revision(repo, request["screenplay_id"], request["revision_id"]),
         {:ok, client} <- inference(opts),
         {:ok, aggregate} <-
           SemanticAssessment.run(source["visible_source"],
             screenplay: screenplay,
             run_id: claim["run_id"],
             concurrency: Keyword.get(opts, :semantic_concurrency, 4),
             identity_concurrency: Keyword.get(opts, :semantic_concurrency, 4),
             inference_batch_size:
               Keyword.get(
                 opts,
                 :semantic_inference_batch_size,
                 if(is_function(Keyword.get(opts, :observe), 2), do: 1, else: 8)
               ),
             inference_concurrency: min(Keyword.get(opts, :semantic_concurrency, 4), 4),
             services: %{
               observe: Keyword.get(opts, :observe),
               inference: SemanticAssessment.pipeline_inference(client, hook, opts)
             },
             metadata: prompt_binding(request, source),
             dispatch_hook: hook,
             fault_injector: Keyword.get(opts, :fault_injector),
             cancellation: Keyword.get(opts, :cancellation)
           ),
         :ok <-
           store_action(opts, :progress, %{
             "assessment_id" => request["assessment_id"],
             "coverage" => aggregate["coverage"]
           }),
         runtime <-
           envelope["semantic_runtime"]
           |> Map.put("aggregate", aggregate)
           |> Map.put("usage_trace", aggregate["usage_trace"]),
         {:ok, next} <-
           schedule(
             repo,
             claim,
             "semantic_persist",
             Map.put(envelope, "semantic_runtime", runtime),
             opts
           ) do
      {:ok,
       %{
         "status" => "semantic_pipeline_validated",
         "scheduled_step_id" => next["id"],
         "changes_canon" => false,
         "next_stage" => "semantic_persist"
       }}
    end
  end

  defp execute_stage("semantic_persist", claim, envelope, opts) do
    request = envelope["semantic_request"]
    runtime = envelope["semantic_runtime"] || %{}
    aggregate = runtime["aggregate"]

    status =
      if is_binary(runtime["partial_reason"]) or
           get_in(aggregate, ["coverage", "complete"]) != true or
           aggregate["unresolved"] != [],
         do: "partial",
         else: "ready"

    payload = %{
      "assessment_id" => request["assessment_id"],
      "run_id" => claim["run_id"],
      "status" => status,
      "result" => aggregate,
      "coverage" => aggregate["coverage"],
      "usage_trace" => runtime["usage_trace"] || [],
      "provider_returned_model" =>
        returned_model(
          Enum.filter(runtime["usage_trace"] || [], &(&1["model"] == SemanticAssessment.model()))
        ),
      "partial_reason" => runtime["partial_reason"]
    }

    with :ok <- store_action(opts, :result, payload) do
      {:ok,
       %{
         "status" => "semantic_assessment_persisted",
         "assessment_id" => request["assessment_id"],
         "assessment_status" => status,
         "run_status" => "completed_nonmutating",
         "changes_canon" => false
       }}
    end
  end

  defp verify_checkpoint(
         claim,
         %{"semantic_runtime" => %{"pipeline" => "generic_v2"} = runtime} = envelope,
         opts
       ) do
    request = envelope["semantic_request"]

    with {:ok, screenplay, source} <- verified_source(claim, request, opts),
         true <- runtime["source"] == source or {:error, :semantic_checkpoint_source_mismatch},
         :ok <-
           ExecutionStore.domain_guard(
             Keyword.fetch!(opts, :repo),
             claim,
             :semantic,
             request["assessment_id"]
           ) do
      verify_aggregate(runtime["aggregate"], request, source, screenplay)
    end
  end

  defp verify_checkpoint(%{"stage" => "semantic_intake"} = claim, envelope, opts) do
    with {:ok, _screenplay, _source} <- verified_source(claim, envelope["semantic_request"], opts),
         do: :ok
  end

  defp verify_checkpoint(_claim, _envelope, _opts), do: {:error, :unsupported_semantic_runtime}

  defp verify_aggregate(nil, _request, _source, _screenplay), do: :ok

  defp verify_aggregate(aggregate, request, source, screenplay) do
    keys =
      ~w(project_id screenplay_id revision_id source_sha256 render_sha256 source_basis source_artifact_id)

    with true <-
           Map.take(aggregate, keys) == Map.take(request, keys) or
             {:error, :semantic_checkpoint_source_mismatch} do
      SemanticAssessment.validate_pipeline_result(aggregate, source["visible_source"], screenplay)
    end
  end

  defp verified_source(claim, request, opts) do
    repo = Keyword.fetch!(opts, :repo)
    context = Keyword.fetch!(opts, :actor_context)

    with :ok <- enforce_policy(request),
         {:ok, run} <- FountRun.get_run(repo, claim["run_id"], context),
         true <-
           request["revision_id"] == run["plan"]["base_revision_id"] or
             {:error, :semantic_revision_binding_mismatch},
         true <-
           request["screenplay_id"] == run["screenplay_id"] or
             {:error, :semantic_screenplay_binding_mismatch},
         true <-
           CanonicalJSON.hash(Map.delete(request, "assessment_id")) ==
             get_in(run, ["plan", "operation_parameters", "request_fingerprint"]) or
             {:error, :semantic_request_binding_mismatch},
         {:ok, screenplay} <-
           CorePersistence.load_revision(repo, run["screenplay_id"], request["revision_id"]),
         {:ok, source} <- SemanticAssessment.source_descriptor(screenplay),
         :ok <- source_binding(request, source) do
      {:ok, screenplay, source}
    end
  end

  defp schedule(repo, claim, stage, request, opts, suffix \\ nil) do
    context = Keyword.fetch!(opts, :actor_context)
    suffix = suffix || stage

    Persistence.create_step(
      repo,
      claim["run_id"],
      %{
        "stage" => stage,
        "iteration" => claim["iteration"],
        "branch_id" => claim["branch_id"] || "semantic",
        "input_revision_id" => claim["input_revision_id"],
        "input_candidate_id" => nil,
        "idempotency_key" =>
          claim["operation_key"] <> ":semantic-next:" <> stage <> ":" <> suffix,
        "request" => request
      },
      context
    )
  end

  defp inference(opts) do
    case Keyword.fetch(opts, :inference) do
      {:ok, client} -> {:ok, client}
      :error -> {:error, :semantic_inference_unavailable}
    end
  end

  defp store_action(opts, action, payload) do
    case Keyword.get(opts, :semantic_store) do
      fun when is_function(fun, 2) ->
        case fun.(action, payload) do
          :ok -> :ok
          {:ok, _} -> :ok
          {:error, _} = error -> error
          _ -> {:error, :semantic_store_invalid_response}
        end

      _ ->
        {:error, :semantic_store_unavailable}
    end
  end

  defp maybe_mark_failure({:error, reason} = error, claim, opts) do
    request = get_in(claim, ["request", "semantic_request"]) || %{}

    _ =
      store_action(opts, :status, %{
        "assessment_id" => request["assessment_id"],
        "status" => "failed",
        "error" => safe_reason(reason)
      })

    error
  end

  defp maybe_mark_failure(result, _claim, _opts), do: result

  defp enforce_policy(request) do
    cond do
      request["schema_version"] != SemanticAssessment.schema_version() ->
        {:error, :semantic_schema_version_mismatch}

      request["prompt_version"] != SemanticAssessment.prompt_version() ->
        {:error, :semantic_prompt_version_mismatch}

      request["model"] != SemanticAssessment.model() ->
        {:error, :semantic_model_policy_mismatch}

      request["reasoning_effort"] != Atom.to_string(SemanticAssessment.reasoning_effort()) ->
        {:error, :semantic_reasoning_policy_mismatch}

      not valid_provider_policy?(request) ->
        {:error, :semantic_provider_policy_mismatch}

      true ->
        :ok
    end
  end

  defp source_binding(request, descriptor) do
    if request["source_sha256"] == descriptor["source_sha256"] and
         request["render_sha256"] == descriptor["render_sha256"] and
         request["source_basis"] == descriptor["source_basis"] and
         request["source_artifact_id"] == descriptor["source_artifact_id"],
       do: :ok,
       else: {:error, :semantic_source_binding_mismatch}
  end

  defp prompt_binding(request, source) do
    %{
      "assessment_id" => request["assessment_id"],
      "project_id" => request["project_id"],
      "screenplay_id" => request["screenplay_id"],
      "revision_id" => request["revision_id"],
      "source_sha256" => request["source_sha256"],
      "render_sha256" => request["render_sha256"],
      "source_basis" => request["source_basis"],
      "source_artifact_id" => request["source_artifact_id"] || source["source_artifact_id"],
      "model" => request["model"],
      "reasoning_effort" => request["reasoning_effort"],
      "literal_elements" => source["literal_elements"] || [],
      "limits" => request["limits"] || %{}
    }
  end

  defp valid_provider_policy?(%{
         "service_key" => "deterministic_fixture",
         "provider_family" => "fixture"
       }),
       do: true

  defp valid_provider_policy?(%{"service_key" => "codex", "provider_family" => "codex"}), do: true
  defp valid_provider_policy?(_), do: false

  defp returned_model(trace) do
    trace |> Enum.reverse() |> Enum.find_value(& &1["model"])
  end

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp safe_reason(_), do: "semantic_assessment_failed"
end

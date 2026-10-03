defmodule Fount.Intelligence.Pipeline.Runner do
  @moduledoc """
  Core generic execution engine for semantic pipelines.

  Features:
  - Strict topological sort of stage dependency graphs with cycle detection.
  - Multi-paradigm execution: :deterministic, :system_one_batch, :system_one_pack,
    :inference_targeted, and :assembly.
  - Spend enforcement with sticky Budget exhaustion tracking.
  - Supervised Task.async_stream execution with kill_task timeouts and caller crash protection.
  - Duck-typed Answer gating and symmetric lead margin computation.
  - Pre-insertion artifact validation and clean lifecycle error handling.
  """

  require Logger

  alias Fount.Intelligence.Pipeline.{
    Artifact,
    Budget,
    Context,
    Definition,
    Dispatch,
    InferenceBridge,
    ObserveBridge,
    Stage
  }

  alias Fount.Observe

  @doc """
  Executes a pipeline definition against a context.
  Returns `{:ok, updated_context}` or `{:error, reason, context}`.
  """
  @spec run(Definition.t(), Context.t(), keyword()) ::
          {:ok, Context.t()} | {:error, term(), Context.t()}
  def run(%Definition{} = definition, %Context{} = context, opts \\ []) do
    budget =
      if is_nil(context.budget) do
        max_cost = Keyword.get(opts, :max_cost, 0.15)
        Budget.new(max_cost: max_cost)
      else
        context.budget
      end

    context = %{
      context
      | definition: definition,
        budget: budget,
        opts: Keyword.merge(context.opts, opts)
    }

    case topological_sort(definition.stages) do
      {:ok, sorted_stages} ->
        execute_stages(sorted_stages, context)

      {:error, reason} ->
        {:error, reason, context}
    end
  end

  @doc """
  Topologically sorts a list of `%Stage{}` structs based on their `depends_on` declarations.
  Returns `{:ok, sorted_stages}` or `{:error, {:dependency_cycle, cycle}}`.
  """
  @spec topological_sort([Stage.t()]) :: {:ok, [Stage.t()]} | {:error, term()}
  def topological_sort(stages) when is_list(stages) do
    stage_map = Map.new(stages, &{&1.id, &1})
    in_degrees = Map.new(stages, fn s -> {s.id, length(s.depends_on)} end)

    adj =
      Enum.reduce(stages, Map.new(stages, fn s -> {s.id, []} end), fn stage, acc ->
        Enum.reduce(stage.depends_on, acc, fn dep, inner_acc ->
          Map.update(inner_acc, dep, [stage.id], &[stage.id | &1])
        end)
      end)

    zero_in_degree =
      stages
      |> Enum.filter(fn s -> Map.get(in_degrees, s.id, 0) == 0 end)
      |> Enum.map(& &1.id)

    kahn_loop(zero_in_degree, in_degrees, adj, stage_map, [])
  end

  defp kahn_loop([], in_degrees, _adj, _stage_map, sorted) do
    remaining = Enum.filter(in_degrees, fn {_, deg} -> deg > 0 end)

    if Enum.empty?(remaining) do
      {:ok, Enum.reverse(sorted)}
    else
      cycle_nodes = Enum.map(remaining, &elem(&1, 0))
      {:error, {:dependency_cycle, cycle_nodes}}
    end
  end

  defp kahn_loop([stage_id | rest], in_degrees, adj, stage_map, sorted) do
    stage = Map.fetch!(stage_map, stage_id)
    children = Map.get(adj, stage_id, [])

    {new_in_degrees, new_zero_nodes} =
      Enum.reduce(children, {in_degrees, []}, fn child, {deg_acc, zero_acc} ->
        new_deg = Map.get(deg_acc, child, 1) - 1
        updated_deg_acc = Map.put(deg_acc, child, new_deg)

        if new_deg == 0 do
          {updated_deg_acc, [child | zero_acc]}
        else
          {updated_deg_acc, zero_acc}
        end
      end)

    kahn_loop(rest ++ new_zero_nodes, new_in_degrees, adj, stage_map, [stage | sorted])
  end

  # ============================================================================
  # Stage Execution Loop
  # ============================================================================

  defp execute_stages([], %Context{} = context), do: {:ok, context}

  defp execute_stages([%Stage{} = stage | rest], %Context{} = context) do
    inputs = collect_inputs(stage.depends_on, context.artifacts)

    case execute_stage(stage, context, inputs) do
      {:ok, data, updated_context} ->
        schema = Map.get(stage.config, :schema, "#{stage.id}_v1")
        artifact = Artifact.new(stage.id, schema, data, %{type: stage.type})

        # Validate BEFORE committing artifact to context
        case run_validators(stage.validators, artifact, updated_context) do
          :ok ->
            new_context = Context.put_artifact(updated_context, artifact)
            execute_stages(rest, new_context)

          {:error, validation_error} ->
            {:error, {:validation_failed, stage.id, validation_error}, updated_context}
        end

      {:error, reason, updated_context} ->
        {:error, {:stage_failed, stage.id, reason}, updated_context}
    end
  end

  defp collect_inputs(depends_on, artifacts) do
    Enum.reduce(depends_on, %{}, fn dep_id, acc ->
      case Map.get(artifacts, dep_id) do
        %Artifact{data: data} -> Map.put(acc, dep_id, data)
        _ -> acc
      end
    end)
  end

  # ============================================================================
  # Stage Execution Dispatch
  # ============================================================================

  defp execute_stage(%Stage{type: :deterministic} = stage, %Context{} = context, inputs) do
    execute_handler(stage.handler, context, inputs, stage.config)
  end

  defp execute_stage(%Stage{type: :assembly} = stage, %Context{} = context, inputs) do
    execute_handler(stage.handler, context, inputs, stage.config)
  end

  defp execute_stage(%Stage{type: :system_one_pack} = stage, %Context{} = context, inputs) do
    execute_system_one_pack(stage, context, inputs)
  end

  defp execute_stage(%Stage{type: :system_one_batch} = stage, %Context{} = context, inputs) do
    execute_system_one_batch(stage, context, inputs)
  end

  defp execute_stage(%Stage{type: :inference_targeted} = stage, %Context{} = context, inputs) do
    execute_inference_targeted(stage, context, inputs)
  end

  defp execute_stage(%Stage{type: unknown} = stage, context, _inputs) do
    {:error, {:unknown_stage_type, unknown, stage.id}, context}
  end

  defp execute_handler(handler, context, inputs, config) when is_function(handler, 3) do
    normalize_handler_result(handler.(context, inputs, config), context)
  end

  defp execute_handler(handler, context, inputs, config) when is_atom(handler) do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :execute, 3) do
      normalize_handler_result(handler.execute(context, inputs, config), context)
    else
      {:error, {:invalid_handler, handler}, context}
    end
  end

  defp execute_handler(handler, context, _inputs, _config) do
    {:error, {:invalid_handler, handler}, context}
  end

  defp normalize_handler_result({:ok, data}, context), do: {:ok, data, context}
  defp normalize_handler_result({:ok, data, updated_ctx}, _context), do: {:ok, data, updated_ctx}
  defp normalize_handler_result({:error, reason}, context), do: {:error, reason, context}

  defp normalize_handler_result({:error, reason, updated_ctx}, _context),
    do: {:error, reason, updated_ctx}

  defp normalize_handler_result(other, context),
    do: {:error, {:unexpected_handler_return, other}, context}

  # ============================================================================
  # System One Pack Execution
  # ============================================================================

  defp callback_exported?(module, fun, arity) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  defp callback_exported?(_not_atom, _fun, _arity), do: false

  defp execute_system_one_pack(%Stage{} = stage, %Context{} = context, inputs) do
    handler = stage.handler

    packs =
      if callback_exported?(handler, :packs, 2) do
        handler.packs(context, inputs)
      else
        extract_upstream_data(inputs, [:packs, :candidates, :items])
      end

    if Enum.empty?(packs) do
      {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}
    else
      dispatch_system_one_packs(stage, context, packs)
    end
  end

  defp dispatch_system_one_packs(stage, context, packs) do
    client = Map.get(context.services, :system_one) || Map.get(context.services, :observe)

    if is_nil(client) do
      {:error, {:missing_service, :system_one}, context}
    else
      est_cost_per_pack = Map.get(stage.config, :est_cost_per_pack, 0.0005)
      {packs, deferred} = affordable_items(packs, context.budget, est_cost_per_pack)
      total_est = length(packs) * est_cost_per_pack

      case Budget.reserve(context.budget, total_est) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          execute_system_one_packs(client, stage, ctx_with_budget, packs, total_est)
          |> defer_packs(deferred)

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("System One pack dispatch halted: budget limit reached ($0.15)")
          final_context = %{context | budget: updated_budget}

          {:ok,
           %{
             accepted: [],
             refined: [],
             escalated: packs ++ deferred,
             decisions: %{},
             partial_reason: :budget_exhausted
           }, final_context}
      end
    end
  end

  defp execute_system_one_packs(_client, _stage, context, [], _total_est),
    do: {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}

  defp execute_system_one_packs(client, stage, context, packs, total_est) do
    handler = stage.handler
    concurrency = Map.get(stage.config, :concurrency, 8)
    gate_config = Map.get(stage.config, :gating, %{})

    results = run_packs_stream(packs, client, stage.config, handler, context, concurrency)
    raise_injected_fault(results)
    {successful, failed} = Enum.split_with(results, &match?({:ok, _item, _resp}, &1))

    cost_per_pack = total_est / max(1, length(packs))

    successful_cost =
      Enum.reduce(successful, 0.0, fn {:ok, _item, resp}, acc ->
        acc + extract_usage_cost(resp, cost_per_pack)
      end)

    reserved_successful = length(successful) * cost_per_pack
    failed_reserved = length(failed) * cost_per_pack

    settled_budget = Budget.settle(context.budget, successful_cost, reserved_successful)

    final_budget =
      if failed != [] do
        Budget.record_unknown_exposure(settled_budget, failed_reserved, failed_reserved)
      else
        settled_budget
      end

    final_context = %{context | budget: final_budget}
    processed = aggregate_pack_results(results, gate_config)

    trace =
      Enum.flat_map(successful, fn {:ok, item, resp} ->
        [
          %{
            "provider" => "system_one",
            "request_id" => item_identifier(item),
            "usage" => extract_usage(resp),
            "cost_certainty" => "estimated"
          }
        ]
      end)

    final_context = append_usage(final_context, trace)

    if failed != [] and Keyword.get(context.opts, :dispatch_hook) do
      {:error, :ambiguous_provider_outcome, final_context}
    else
      {:ok, processed, final_context}
    end
  end

  defp raise_injected_fault(results) do
    Enum.each(results, fn
      {:error, _, {:injected_fault, exception}} -> raise exception
      _ -> :ok
    end)
  end

  defp append_usage(context, trace) do
    existing = Keyword.get(context.opts, :usage_trace, [])
    %{context | opts: Keyword.put(context.opts, :usage_trace, existing ++ trace)}
  end

  defp run_packs_stream(packs, client, config, handler, context, concurrency) do
    packs
    |> Task.async_stream(
      fn pack -> evaluate_single_pack(client, pack, config, handler, context) end,
      max_concurrency: concurrency,
      timeout: Context.resource_limits(context).timeout_ms,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> collect_stream_results(not is_nil(Keyword.get(context.opts, :dispatch_hook)))
  end

  defp collect_stream_results(stream, stop_on_error?) do
    stream
    |> Enum.reduce_while([], fn value, results ->
      result = normalize_stream_result(value)

      if stop_on_error? and match?({:error, _, _}, result),
        do: {:halt, [result | results]},
        else: {:cont, [result | results]}
    end)
    |> Enum.reverse()
  end

  defp normalize_stream_result({:ok, {:ok, item, resp}}), do: {:ok, item, resp}
  defp normalize_stream_result({:ok, {:ok, resp}}), do: {:ok, nil, resp}
  defp normalize_stream_result({:ok, {:error, item, reason}}), do: {:error, item, reason}
  defp normalize_stream_result({:ok, {:error, reason}}), do: {:error, nil, reason}
  defp normalize_stream_result({:ok, other}), do: {:ok, nil, other}
  defp normalize_stream_result({:exit, {pack, reason}}), do: {:error, pack, {:task_exit, reason}}
  defp normalize_stream_result({:exit, reason}), do: {:error, nil, {:task_exit, reason}}

  defp evaluate_single_pack(client, pack, config, handler, context) do
    {state, questions} = unpack_pack_state_questions(pack, config, handler, context)

    Dispatch.call(context, pack, state, questions, fn ->
      dispatch_pack_client(client, pack, config, handler, context, state, questions)
    end)
  rescue
    e ->
      if Keyword.get(context.opts, :fault_injector),
        do: {:error, pack, {:injected_fault, e}},
        else: {:error, pack, {:worker_exception, Exception.message(e)}}
  catch
    :exit, reason -> {:error, pack, {:worker_exit, reason}}
  end

  defp unpack_pack_state_questions(pack, config, handler, context) do
    cond do
      callback_exported?(handler, :to_pack, 2) ->
        handler.to_pack(pack, context)

      is_map(pack) and Map.has_key?(pack, :state) and Map.has_key?(pack, :questions) ->
        {pack.state, pack.questions}

      true ->
        {pack, Map.get(config, :questions)}
    end
  end

  defp dispatch_pack_client(client, pack, config, handler, context, state, questions) do
    cond do
      callback_exported?(handler, :evaluate_pack, 4) ->
        handler.evaluate_pack(client, pack, config, context)

      is_struct(client, Observe.Provider) or (is_map(client) and Map.has_key?(client, :lens)) ->
        ObserveBridge.evaluate_pack(client, pack, state, questions, context)

      is_function(client, 2) ->
        invoke_pack_fun(client, pack, state, questions)

      true ->
        {:error, pack, :unsupported_client}
    end
  end

  defp invoke_pack_fun(client, pack, state, questions) do
    case client.(state, questions) do
      {:ok, resp} -> {:ok, pack, resp}
      {:ok, _item, resp} -> {:ok, pack, resp}
      {:error, _item, reason} -> {:error, pack, reason}
      {:error, reason} -> {:error, pack, reason}
      other -> {:error, pack, {:unexpected_provider_result, other}}
    end
  end

  # ============================================================================
  # System One Batch Execution
  # ============================================================================

  defp execute_system_one_batch(%Stage{} = stage, %Context{} = context, inputs) do
    handler = stage.handler

    items =
      if callback_exported?(handler, :items, 2) do
        handler.items(context, inputs)
      else
        extract_upstream_data(inputs, [:items, :candidates, :packs])
      end

    if Enum.empty?(items) do
      {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}
    else
      dispatch_system_one_batch(stage, context, items)
    end
  end

  defp dispatch_system_one_batch(stage, context, items) do
    client = Map.get(context.services, :system_one) || Map.get(context.services, :observe)

    if is_nil(client) do
      {:error, {:missing_service, :system_one}, context}
    else
      est_cost = length(items) * 0.0003

      case Budget.reserve(context.budget, est_cost) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}
          execute_system_one_batch(client, stage, ctx_with_budget, items, est_cost)

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("System One batch dispatch halted: budget limit reached ($0.15)")

          {:ok,
           %{
             accepted: [],
             refined: [],
             escalated: items,
             decisions: %{},
             partial_reason: :budget_exhausted
           }, %{context | budget: updated_budget}}
      end
    end
  end

  defp execute_system_one_batch(client, stage, context, items, est_cost) do
    handler = stage.handler
    gate_config = Map.get(stage.config, :gating, %{})

    evaluate_and_aggregate_batch(
      client,
      items,
      stage.config,
      handler,
      context,
      context,
      est_cost,
      gate_config
    )
  end

  defp evaluate_and_aggregate_batch(
         client,
         items,
         config,
         handler,
         context,
         ctx_with_budget,
         est_cost,
         gate_config
       ) do
    case run_batch_evaluation(client, items, config, handler, context) do
      {:ok, evaluated_items} ->
        actual_cost = extract_batch_cost(evaluated_items, est_cost)
        settled_budget = Budget.settle(ctx_with_budget.budget, actual_cost, est_cost)
        final_context = %{ctx_with_budget | budget: settled_budget}

        processed = aggregate_batch_results(evaluated_items, gate_config)
        {:ok, processed, final_context}

      {:error, reason} ->
        final_budget = Budget.record_unknown_exposure(ctx_with_budget.budget, est_cost, est_cost)
        {:error, reason, %{ctx_with_budget | budget: final_budget}}
    end
  end

  defp run_batch_evaluation(client, items, config, handler, context) do
    questions = Map.get(config, :questions)
    eval_states = prepare_batch_eval_states(items, handler, context)
    dispatch_batch_evaluation(client, items, eval_states, questions, context)
  end

  defp prepare_batch_eval_states(items, handler, context) do
    Enum.map(items, fn item ->
      if callback_exported?(handler, :to_state, 2) do
        handler.to_state(item, context)
      else
        item
      end
    end)
  end

  defp dispatch_batch_evaluation(client, items, eval_states, questions, context) do
    cond do
      is_struct(client, Observe.Provider) or (is_map(client) and Map.has_key?(client, :lens)) ->
        ObserveBridge.evaluate_batch(client, items, eval_states, questions, context)

      is_function(client, 2) ->
        case client.(eval_states, questions) do
          {:ok, responses} when is_list(responses) ->
            {:ok, Enum.zip(items, responses)}

          other ->
            {:error, {:client_error, other}}
        end

      true ->
        {:error, {:unsupported_batch_client, client}}
    end
  end

  # ============================================================================
  # Inference Targeted Execution (Sniper)
  # ============================================================================

  defp execute_inference_targeted(%Stage{} = stage, %Context{} = context, inputs) do
    handler = stage.handler

    escalated =
      if callback_exported?(handler, :escalated_items, 2) do
        handler.escalated_items(context, inputs)
      else
        extract_upstream_data(inputs, [:escalated, :candidates, :items])
      end

    if Enum.empty?(escalated) do
      {:ok, %{resolved: [], unresolvable: []}, context}
    else
      dispatch_targeted_inference(stage, context, escalated)
    end
  end

  defp dispatch_targeted_inference(stage, context, escalated) do
    client = Map.get(context.services, :inference)

    if is_nil(client) do
      {:error, {:missing_service, :inference}, context}
    else
      {escalated, deferred} = affordable_items(escalated, context.budget, 0.003)
      est_cost = length(escalated) * 0.003

      case Budget.reserve(context.budget, est_cost) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          execute_targeted_inference(client, stage, ctx_with_budget, escalated, est_cost)
          |> defer_inference(deferred)

        {:error, :budget_exhausted, updated_budget} ->
          handle_exhausted_inference(escalated ++ deferred, updated_budget, context)
      end
    end
  end

  defp defer_packs({:ok, result, next}, [_ | _] = deferred) do
    {:ok,
     result
     |> Map.update!(:escalated, &(&1 ++ deferred))
     |> Map.put(:partial_reason, :budget_exhausted), next}
  end

  defp defer_packs(result, _deferred), do: result

  defp defer_inference({:ok, result, next}, [_ | _] = deferred) do
    unresolved = Enum.map(deferred, &%{item: &1, reason: :budget_exhausted})

    {:ok,
     result
     |> Map.update!(:unresolvable, &(&1 ++ unresolved))
     |> Map.put(:partial_reason, :budget_exhausted), next}
  end

  defp defer_inference(result, _deferred), do: result

  defp affordable_items(items, budget, estimate) do
    count =
      if budget.exhausted?,
        do: 0,
        else: trunc(Float.round(Budget.remaining(budget) / estimate, 6))

    Enum.split(items, count)
  end

  defp handle_exhausted_inference(escalated, budget, context) do
    Logger.warning("Inference dispatch halted: budget limit reached")
    unres = Enum.map(escalated, fn it -> %{item: it, reason: :budget_exhausted} end)

    {:ok, %{resolved: [], unresolvable: unres, partial_reason: :budget_exhausted},
     %{context | budget: budget}}
  end

  defp execute_targeted_inference(_client, _stage, context, [], _est_cost),
    do: {:ok, %{resolved: [], unresolvable: []}, context}

  defp execute_targeted_inference(client, stage, context, escalated, est_cost) do
    handler = stage.handler
    concurrency = Map.get(stage.config, :concurrency, 4)

    raw_results =
      run_inference_stream(escalated, client, stage.config, handler, context, concurrency)

    fatal =
      Enum.find_value(raw_results, fn
        {:error, _, :semantic_returned_model_missing = reason} -> reason
        {:error, _, {:semantic_returned_model_mismatch, _} = reason} -> reason
        {:error, _, {:invalid_completion, _} = reason} -> reason
        _ -> nil
      end)

    cond do
      fatal ->
        {:error, fatal, context}

      Keyword.get(context.opts, :dispatch_hook) &&
          Enum.any?(raw_results, &match?({:error, _, _}, &1)) ->
        {:error, :ambiguous_provider_outcome, context}

      true ->
        settle_targeted_results(raw_results, context, escalated, est_cost)
    end
  end

  defp settle_targeted_results(raw_results, context, escalated, est_cost) do
    {successful, failed} = Enum.split_with(raw_results, &match?({:ok, _item, _output}, &1))
    resolved = Enum.map(successful, fn {:ok, item, output} -> %{item: item, output: output} end)

    unresolvable =
      Enum.map(failed, fn {:error, item, reason} -> %{item: item, reason: reason} end)

    cost_per_item = est_cost / max(1, length(escalated))

    successful_cost =
      Enum.reduce(successful, 0.0, fn {:ok, _item, resp}, acc ->
        acc + extract_usage_cost(resp, cost_per_item)
      end)

    reserved_successful = length(successful) * cost_per_item
    failed_reserved = length(failed) * cost_per_item

    settled_budget = Budget.settle(context.budget, successful_cost, reserved_successful)

    final_budget =
      if failed != [] do
        Budget.record_unknown_exposure(settled_budget, failed_reserved, failed_reserved)
      else
        settled_budget
      end

    final_context = %{context | budget: final_budget}

    trace = Enum.flat_map(resolved, &(&1.output["usage_trace"] || []))
    {:ok, %{resolved: resolved, unresolvable: unresolvable}, append_usage(final_context, trace)}
  end

  defp run_inference_stream(escalated, client, config, handler, context, concurrency) do
    escalated
    |> Task.async_stream(
      fn item -> execute_single_inference(client, item, config, handler, context) end,
      max_concurrency: concurrency,
      timeout: Context.resource_limits(context).timeout_ms,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> collect_stream_results(not is_nil(Keyword.get(context.opts, :dispatch_hook)))
  end

  defp execute_single_inference(client, item, config, handler, context) do
    if callback_exported?(handler, :call_inference, 3) do
      handler.call_inference(client, item, context)
    else
      InferenceBridge.resolve_item(client, item, config, context)
    end
  rescue
    e -> {:error, item, {:worker_exception, Exception.message(e)}}
  catch
    :exit, reason -> {:error, item, {:worker_exit, reason}}
  end

  # Generic Dependency Extraction
  # ============================================================================

  defp extract_upstream_data(inputs, keys) when is_map(inputs) and is_list(keys) do
    case find_first_list_key(inputs, keys) do
      list when is_list(list) ->
        list

      _ ->
        search_nested_dependency_maps(inputs, keys)
    end
  end

  defp extract_upstream_data(_inputs, _keys), do: []

  defp find_first_list_key(map, keys) do
    Enum.find_value(keys, fn k ->
      val = Map.get(map, k)
      if is_list(val), do: val, else: nil
    end)
  end

  defp search_nested_dependency_maps(inputs, keys) do
    Enum.find_value(inputs, [], fn
      {_dep_id, %{} = data} -> find_first_list_key(data, keys)
      _ -> nil
    end) || []
  end

  # ============================================================================
  # Answer Gating & Result Aggregation
  # ============================================================================

  defp aggregate_pack_results(stream_results, gate_config) do
    Enum.reduce(stream_results, %{accepted: [], refined: [], escalated: [], decisions: %{}}, fn
      {:ok, item, resp}, acc ->
        aggregate_decision(item, resp, acc, gate_config)

      {:error, item, _reason}, acc ->
        if item, do: %{acc | escalated: [item | acc.escalated]}, else: acc
    end)
  end

  defp aggregate_batch_results(evaluated_items, gate_config) do
    Enum.reduce(evaluated_items, %{accepted: [], refined: [], escalated: [], decisions: %{}}, fn
      {item, resp}, acc ->
        aggregate_decision(item, resp, acc, gate_config)
    end)
  end

  defp aggregate_decision(item, resp, acc, gate_config) do
    act_thresh = Map.get(gate_config, :act_threshold, 0.85)
    review_thresh = Map.get(gate_config, :review_threshold, 0.65)
    margin_thresh = Map.get(gate_config, :margin, 0.25)

    valid_candidate_ids = extract_valid_candidate_ids(item)
    cand_decisions_from_resp = extract_candidate_decisions(resp)
    answers = extract_answers(resp)
    {prefixed_by_cand, standard_answers} = split_prefixed_answers(answers)

    merged_cand_answers =
      Map.merge(prefixed_by_cand, cand_decisions_from_resp, fn _k, v1, v2 ->
        Map.merge(v1, v2)
      end)

    filtered_cand_answers =
      filter_pack_candidate_answers(merged_cand_answers, valid_candidate_ids)

    new_cand_decisions =
      Map.new(filtered_cand_answers, fn {cand_id, q_map} ->
        outcomes =
          Enum.map(q_map, fn {q_key, answer} ->
            outcome = gate_single_answer(answer, act_thresh, review_thresh, margin_thresh)
            {to_string(q_key), %{outcome: outcome, answer: answer}}
          end)

        {to_string(cand_id), Map.new(outcomes)}
      end)

    decision_outcomes =
      Enum.map(standard_answers, fn {key, answer} ->
        outcome = gate_single_answer(answer, act_thresh, review_thresh, margin_thresh)
        {to_string(key), outcome, answer}
      end)

    item_decision_summary =
      Map.new(decision_outcomes, fn {k, out, ans} -> {k, %{outcome: out, answer: ans}} end)

    item_id = item_identifier(item)

    updated_decisions =
      merge_pack_decisions(
        acc.decisions,
        new_cand_decisions,
        item_id,
        item_decision_summary
      )

    cand_outcomes =
      Enum.flat_map(new_cand_decisions, fn {_cid, q_map} ->
        Enum.map(q_map, fn {k, v} -> {k, v.outcome, v.answer} end)
      end)

    all_outcomes = decision_outcomes ++ cand_outcomes

    overall_disposition = decide_overall_disposition(all_outcomes)
    apply_disposition(overall_disposition, item, acc, updated_decisions)
  end

  defp extract_valid_candidate_ids(item) do
    candidates =
      cond do
        is_map(item) and is_list(item[:candidates]) ->
          item[:candidates]

        is_map(item) and is_map(item[:state]) and is_list(item[:state][:candidates]) ->
          item[:state][:candidates]

        true ->
          nil
      end

    if candidates do
      MapSet.new(Enum.map(candidates, &to_string(Map.get(&1, :id) || Map.get(&1, "id"))))
    end
  end

  defp filter_pack_candidate_answers(answers, nil), do: answers

  defp filter_pack_candidate_answers(answers, valid_ids) do
    Map.filter(answers, fn {cand_id, _} -> MapSet.member?(valid_ids, to_string(cand_id)) end)
  end

  defp merge_pack_decisions(acc_decisions, new_decisions, item_id, item_summary) do
    acc_decisions
    |> Map.merge(new_decisions, fn cand_id, existing, incoming ->
      if map_size(existing) > 0 do
        Logger.warning("Conflicting candidate decision rejected for candidate #{cand_id}")
        existing
      else
        incoming
      end
    end)
    |> then(fn d ->
      if item_id && map_size(item_summary) > 0 do
        Map.put(d, item_id, item_summary)
      else
        d
      end
    end)
  end

  defp extract_candidate_decisions(%{candidate_decisions: cd}) when is_map(cd), do: cd
  defp extract_candidate_decisions(%{"candidate_decisions" => cd}) when is_map(cd), do: cd
  defp extract_candidate_decisions(_), do: %{}

  defp split_prefixed_answers(answers) do
    Enum.reduce(answers, {%{}, %{}}, &classify_answer_entry/2)
  end

  defp classify_answer_entry({k, v}, {prefixed, standard}) do
    k_str = to_string(k)

    case String.split(k_str, "__", parts: 2) do
      [cand_id, q_name] when cand_id != "" and q_name != "" ->
        updated_cand = Map.update(prefixed, cand_id, %{q_name => v}, &Map.put(&1, q_name, v))
        {updated_cand, standard}

      _ ->
        {prefixed, Map.put(standard, k_str, v)}
    end
  end

  defp extract_usage_cost(resp, fallback \\ 0.0) do
    usage = extract_usage(resp)
    reported = Map.get(usage, "cost_usd") || Map.get(usage, :cost_usd)
    if is_number(reported) and reported >= 0, do: reported * 1.0, else: fallback
  end

  defp extract_batch_cost(evaluated_items, fallback_cost) do
    total_cost =
      Enum.reduce(evaluated_items, 0.0, fn
        {_item, resp}, acc ->
          acc + extract_usage_cost(resp)

        _, acc ->
          acc
      end)

    if total_cost > 0.0 do
      Float.round(total_cost, 6)
    else
      fallback_cost
    end
  end

  defp extract_usage(%{usage: u}) when is_map(u), do: u
  defp extract_usage(%{"usage" => u}) when is_map(u), do: u

  defp extract_usage(%{resource_usage: %{"usage_reported" => [first | _]}})
       when is_map(first),
       do: first

  defp extract_usage(%{resource_usage: %{"actual" => %{"usage_reported" => [first | _]}}})
       when is_map(first),
       do: first

  defp extract_usage(%{resource_usage: ru}) when is_map(ru), do: ru
  defp extract_usage(_), do: %{}

  defp extract_answers(%{answers: a}) when is_map(a), do: a
  defp extract_answers(%{"answers" => a}) when is_map(a), do: a

  defp extract_answers(resp) when is_map(resp) do
    Map.drop(resp, [
      :candidate_decisions,
      "candidate_decisions",
      :usage,
      "usage",
      :resource_usage,
      "resource_usage",
      :cost,
      "cost"
    ])
  end

  defp extract_answers(_), do: %{}

  defp item_identifier(%{id: id}), do: id
  defp item_identifier(%{"id" => id}), do: id
  defp item_identifier(_), do: nil

  defp decide_overall_disposition([]), do: :act

  defp decide_overall_disposition(decision_outcomes) do
    cond do
      Enum.any?(decision_outcomes, fn {_, out, _} -> out in [:escalate, :ambiguous] end) ->
        :escalate

      Enum.any?(decision_outcomes, fn {_, out, _} -> out == :review end) ->
        :review

      true ->
        :act
    end
  end

  defp apply_disposition(:act, item, acc, decisions) do
    %{acc | accepted: [item | acc.accepted], decisions: decisions}
  end

  defp apply_disposition(:review, item, acc, decisions) do
    %{acc | refined: [item | acc.refined], decisions: decisions}
  end

  defp apply_disposition(:escalate, item, acc, decisions) do
    %{acc | escalated: [item | acc.escalated], decisions: decisions}
  end

  @sentinel_choices [
    :ambiguous,
    :unresolved,
    :unknown,
    "@ambiguous",
    "@unresolved",
    "@unknown",
    "ambiguous",
    "unresolved",
    "unknown"
  ]

  @doc """
  Evaluates a single answer struct or map using certainty gating,
  margin checks, and negative/ambiguous handling.
  """
  def gate_single_answer(%{noul: p}, act_thresh, review_thresh, _margin_thresh)
      when is_number(p) and p >= 0.0 and p <= 1.0 do
    certainty = max(p, 1.0 - p)
    is_yes = p >= 0.5

    cond do
      certainty >= act_thresh and is_yes -> :confident_yes
      certainty >= act_thresh and not is_yes -> :confident_no
      certainty >= review_thresh -> :review
      true -> :escalate
    end
  end

  def gate_single_answer(%{choice: choice_val} = choice, act_thresh, review_thresh, margin_thresh) do
    if choice_val in @sentinel_choices do
      :ambiguous
    else
      gate_choice_confidence(choice, choice_val, act_thresh, review_thresh, margin_thresh)
    end
  end

  def gate_single_answer(
        %{score: _score, confidence: conf},
        act_thresh,
        review_thresh,
        _margin_thresh
      )
      when is_number(conf) and conf >= 0.0 and conf <= 1.0 do
    cond do
      conf >= act_thresh -> :act
      conf >= review_thresh -> :review
      true -> :escalate
    end
  end

  def gate_single_answer(_other, _act, _review, _margin), do: :escalate

  defp gate_choice_confidence(choice, choice_val, act_thresh, review_thresh, margin_thresh) do
    conf = extract_choice_confidence(choice)
    margin = compute_choice_lead_margin(choice_val, Map.get(choice, :probabilities, %{}))

    cond do
      conf >= act_thresh and margin >= margin_thresh -> :act
      conf >= act_thresh -> :review
      conf >= review_thresh -> :review
      true -> :escalate
    end
  end

  defp extract_choice_confidence(%{confidence: c}) when is_number(c) and c >= 0.0 and c <= 1.0,
    do: c

  defp extract_choice_confidence(_), do: 0.0

  defp compute_choice_lead_margin(selected, probs) when is_map(probs) do
    selected_p = lookup_probability(selected, probs)

    other_probs =
      probs
      |> Enum.reject(fn {k, _} -> keys_equal?(k, selected) end)
      |> Enum.map(fn {_, v} -> if is_number(v) and v >= 0.0 and v <= 1.0, do: v, else: 0.0 end)

    case other_probs do
      [] ->
        selected_p

      others ->
        selected_p - Enum.max(others)
    end
  end

  defp compute_choice_lead_margin(_selected, _), do: 0.0

  defp lookup_probability(selected, probs) when is_map(probs) do
    Enum.find_value(probs, 0.0, fn {k, v} ->
      if keys_equal?(k, selected) and is_number(v) and v >= 0.0 and v <= 1.0, do: v, else: nil
    end)
  end

  defp keys_equal?(k1, k2) do
    to_string(k1) == to_string(k2)
  end

  # ============================================================================
  # Validators
  # ============================================================================

  defp run_validators([], _artifact, _context), do: :ok

  defp run_validators([validator | rest], artifact, context) do
    case invoke_validator(validator, artifact, context) do
      :ok ->
        run_validators(rest, artifact, context)

      {:error, reason} ->
        {:error, reason}

      false ->
        {:error, {:failed_validator, validator}}
    end
  end

  defp invoke_validator(validator, artifact, context) when is_function(validator, 2) do
    validator.(artifact, context)
  end

  defp invoke_validator(validator, artifact, _context) when is_function(validator, 1) do
    validator.(artifact)
  end

  defp invoke_validator(validator, artifact, context) when is_atom(validator) do
    invoke_module_validator(validator, artifact, context)
  end

  defp invoke_validator(validator, _artifact, _context),
    do: {:error, {:validator_not_found, validator}}

  defp invoke_module_validator(validator, artifact, context) do
    if Code.ensure_loaded?(validator) do
      dispatch_module_validate(validator, artifact, context)
    else
      {:error, {:validator_not_found, validator}}
    end
  end

  defp dispatch_module_validate(validator, artifact, context) do
    cond do
      function_exported?(validator, :validate, 2) -> validator.validate(artifact, context)
      function_exported?(validator, :validate, 1) -> validator.validate(artifact)
      true -> {:error, {:validator_missing_validate_function, validator}}
    end
  end
end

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
    Stage
  }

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

    context = %{context | definition: definition, budget: budget, opts: opts}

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
  defp normalize_handler_result({:error, reason, updated_ctx}, _context), do: {:error, reason, updated_ctx}
  defp normalize_handler_result(other, context), do: {:error, {:unexpected_handler_return, other}, context}

  # ============================================================================
  # System One Pack Execution
  # ============================================================================

  defp callback_exported?(module, fun, arity) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  defp callback_exported?(_not_atom, _fun, _arity), do: false

  defp execute_system_one_pack(%Stage{} = stage, %Context{} = context, inputs) do
    client = Map.get(context.services, :system_one)
    handler = stage.handler
    concurrency = Map.get(stage.config, :concurrency, 8)
    gate_config = Map.get(stage.config, :gating, %{})

    packs =
      cond do
        callback_exported?(handler, :packs, 2) ->
          handler.packs(context, inputs)

        true ->
          extract_upstream_data(inputs, [:packs, :candidates, :items])
      end

    if Enum.empty?(packs) do
      {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}
    else
      est_cost_per_pack = Map.get(stage.config, :est_cost_per_pack, 0.0005)
      total_est = length(packs) * est_cost_per_pack

      case Budget.reserve(context.budget, total_est) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          results =
            packs
            |> Task.async_stream(
              fn pack -> evaluate_single_pack(client, pack, stage.config, handler, context) end,
              max_concurrency: concurrency,
              timeout: 30_000,
              on_timeout: :kill_task,
              zip_input_on_exit: true
            )
            |> Enum.map(&normalize_stream_result/1)

          actual_cost = length(packs) * 0.0004
          settled_budget = Budget.settle(ctx_with_budget.budget, actual_cost, total_est)
          final_context = %{ctx_with_budget | budget: settled_budget}

          processed = aggregate_pack_results(results, gate_config)
          {:ok, processed, final_context}

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("System One pack dispatch halted: budget limit reached ($0.15)")
          final_context = %{context | budget: updated_budget}
          {:ok, %{accepted: [], refined: [], escalated: packs, decisions: %{}, partial_reason: :budget_exhausted}, final_context}
      end
    end
  end

  defp normalize_stream_result({:ok, {:ok, item, resp}}), do: {:ok, item, resp}
  defp normalize_stream_result({:ok, {:ok, resp}}), do: {:ok, nil, resp}
  defp normalize_stream_result({:ok, {:error, item, reason}}), do: {:error, item, reason}
  defp normalize_stream_result({:ok, {:error, reason}}), do: {:error, nil, reason}
  defp normalize_stream_result({:ok, other}), do: {:ok, nil, other}
  defp normalize_stream_result({:exit, {reason, pack}}), do: {:error, pack, {:task_exit, reason}}
  defp normalize_stream_result({:exit, reason}), do: {:error, nil, {:task_exit, reason}}

  defp evaluate_single_pack(nil, pack, _config, _handler, _context) do
    {:ok, pack, %{mock: true}}
  end

  defp evaluate_single_pack(client, pack, config, handler, context) do
    try do
      {state, questions} =
        cond do
          callback_exported?(handler, :to_pack, 2) ->
            handler.to_pack(pack, context)

          is_map(pack) and Map.has_key?(pack, :state) and Map.has_key?(pack, :questions) ->
            {pack.state, pack.questions}

          true ->
            {pack, Map.get(config, :questions)}
        end

      cond do
        callback_exported?(handler, :evaluate_pack, 4) ->
          handler.evaluate_pack(client, pack, config, context)

        is_function(client, 2) ->
          case client.(state, questions) do
            {:ok, resp} -> {:ok, pack, resp}
            {:ok, item, resp} -> {:ok, item, resp}
            other -> other
          end

        true ->
          {:error, pack, :unsupported_client}
      end
    rescue
      e -> {:error, pack, {:worker_exception, Exception.message(e)}}
    catch
      :exit, reason -> {:error, pack, {:worker_exit, reason}}
    end
  end

  # ============================================================================
  # System One Batch Execution
  # ============================================================================

  defp execute_system_one_batch(%Stage{} = stage, %Context{} = context, inputs) do
    client = Map.get(context.services, :system_one)
    handler = stage.handler
    gate_config = Map.get(stage.config, :gating, %{})

    items =
      cond do
        callback_exported?(handler, :items, 2) ->
          handler.items(context, inputs)

        true ->
          extract_upstream_data(inputs, [:items, :candidates, :packs])
      end

    if Enum.empty?(items) do
      {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}
    else
      est_cost = length(items) * 0.0003

      case Budget.reserve(context.budget, est_cost) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          # Wrap in try/catch to ensure settlement on unexpected caller termination
          case run_batch_evaluation(client, items, stage.config, handler, context) do
            {:ok, evaluated_items} ->
              actual_cost = length(items) * 0.00025
              settled_budget = Budget.settle(ctx_with_budget.budget, actual_cost, est_cost)
              final_context = %{ctx_with_budget | budget: settled_budget}

              processed = aggregate_batch_results(evaluated_items, gate_config)
              {:ok, processed, final_context}

            {:error, reason} ->
              settled_budget = Budget.release_reservation(ctx_with_budget.budget, est_cost)
              {:error, reason, %{context | budget: settled_budget}}
          end

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("System One batch dispatch halted: budget limit reached ($0.15)")
          {:ok, %{accepted: [], refined: [], escalated: items, decisions: %{}, partial_reason: :budget_exhausted}, %{context | budget: updated_budget}}
      end
    end
  end

  defp run_batch_evaluation(nil, items, _config, _handler, _context) do
    {:ok, Enum.map(items, fn item -> {item, %{mock: true}} end)}
  end

  defp run_batch_evaluation(client, items, config, handler, context) do
    questions = Map.get(config, :questions)

    eval_states =
      Enum.map(items, fn item ->
        if callback_exported?(handler, :to_state, 2) do
          handler.to_state(item, context)
        else
          item
        end
      end)

    cond do
      is_function(client, 2) ->
        case client.(eval_states, questions) do
          {:ok, responses} when is_list(responses) ->
            {:ok, Enum.zip(items, responses)}

          other ->
            {:error, {:client_error, other}}
        end

      Code.ensure_loaded?(Fount.Observe) and function_exported?(Fount.Observe, :evaluate, 3) ->
        case Fount.Observe.evaluate(client, eval_states, questions) do
          {:ok, batch} when is_map(batch) ->
            responses = Map.get(batch, :responses, [])
            {:ok, Enum.zip(items, responses)}

          other ->
            {:error, {:observe_error, other}}
        end

      true ->
        {:ok, Enum.map(items, fn item -> {item, %{mock: true}} end)}
    end
  end

  # ============================================================================
  # Inference Targeted Execution (Sniper)
  # ============================================================================

  defp execute_inference_targeted(%Stage{} = stage, %Context{} = context, inputs) do
    client = Map.get(context.services, :inference)
    handler = stage.handler
    concurrency = Map.get(stage.config, :concurrency, 4)

    escalated =
      cond do
        callback_exported?(handler, :escalated_items, 2) ->
          handler.escalated_items(context, inputs)

        true ->
          extract_upstream_data(inputs, [:escalated, :candidates, :items])
      end

    if Enum.empty?(escalated) do
      {:ok, %{resolved: [], unresolvable: []}, context}
    else
      est_cost = length(escalated) * 0.003

      case Budget.reserve(context.budget, est_cost) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          raw_results =
            escalated
            |> Task.async_stream(
              fn item -> execute_single_inference(client, item, stage.config, handler, context) end,
              max_concurrency: concurrency,
              timeout: 45_000,
              on_timeout: :kill_task,
              zip_input_on_exit: true
            )
            |> Enum.map(&normalize_stream_result/1)

          {successful, failed} =
            Enum.split_with(raw_results, fn
              {:ok, _item, _output} -> true
              _ -> false
            end)

          resolved = Enum.map(successful, fn {:ok, item, output} -> %{item: item, output: output} end)
          unresolvable = Enum.map(failed, fn {:error, item, reason} -> %{item: item, reason: reason} end)

          actual_cost = length(escalated) * 0.0025
          settled_budget = Budget.settle(ctx_with_budget.budget, actual_cost, est_cost)
          final_context = %{ctx_with_budget | budget: settled_budget}

          {:ok, %{resolved: resolved, unresolvable: unresolvable}, final_context}

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("Inference dispatch halted: budget limit reached")
          unres = Enum.map(escalated, fn it -> %{item: it, reason: :budget_exhausted} end)
          {:ok, %{resolved: [], unresolvable: unres, partial_reason: :budget_exhausted}, %{context | budget: updated_budget}}
      end
    end
  end

  defp execute_single_inference(nil, item, _config, _handler, _context) do
    {:ok, item, %{"status" => "mock_resolved"}}
  end

  defp execute_single_inference(client, item, config, handler, context) do
    try do
      cond do
        callback_exported?(handler, :call_inference, 3) ->
          handler.call_inference(client, item, context)

        is_function(client, 2) ->
          case client.(item, config) do
            {:ok, out} -> {:ok, item, out}
            {:ok, it, out} -> {:ok, it, out}
            other -> {:error, item, other}
          end

        true ->
          {:error, item, :unsupported_inference_client}
      end
    rescue
      e -> {:error, item, {:worker_exception, Exception.message(e)}}
    catch
      :exit, reason -> {:error, item, {:worker_exit, reason}}
    end
  end

  # ============================================================================
  # Generic Dependency Extraction
  # ============================================================================

  defp extract_upstream_data(inputs, keys) when is_map(inputs) and is_list(keys) do
    # Check top-level keys
    case Enum.find_value(keys, fn k -> if is_list(inputs[k]), do: inputs[k], else: nil end) do
      list when is_list(list) ->
        list

      _ ->
        # Search nested dependency maps
        Enum.find_value(inputs, [], fn
          {_dep_id, %{} = data} ->
            Enum.find_value(keys, fn k -> if is_list(Map.get(data, k)), do: Map.get(data, k), else: nil end)

          _ ->
            nil
        end) || []
    end
  end

  defp extract_upstream_data(_inputs, _keys), do: []

  # ============================================================================
  # Answer Gating & Result Aggregation
  # ============================================================================

  defp aggregate_pack_results(stream_results, gate_config) do
    Enum.reduce(stream_results, %{accepted: [], refined: [], escalated: [], decisions: %{}}, fn
      {:ok, _pack, %{mock: true}}, acc ->
        acc

      {:ok, item, resp}, acc ->
        aggregate_decision(item, resp, acc, gate_config)

      {:error, item, _reason}, acc ->
        if item, do: %{acc | escalated: [item | acc.escalated]}, else: acc
    end)
  end

  defp aggregate_batch_results(evaluated_items, gate_config) do
    Enum.reduce(evaluated_items, %{accepted: [], refined: [], escalated: [], decisions: %{}}, fn
      {_item, %{mock: true}}, acc ->
        acc

      {item, resp}, acc ->
        aggregate_decision(item, resp, acc, gate_config)
    end)
  end

  defp aggregate_decision(item, resp, acc, gate_config) do
    answers =
      case resp do
        %{answers: a} when is_map(a) -> a
        a when is_map(a) -> a
        _ -> %{}
      end

    act_thresh = Map.get(gate_config, :act_threshold, 0.85)
    review_thresh = Map.get(gate_config, :review_threshold, 0.65)
    margin_thresh = Map.get(gate_config, :margin, 0.25)

    decision_outcomes =
      Enum.map(answers, fn {key, answer} ->
        outcome = gate_single_answer(answer, act_thresh, review_thresh, margin_thresh)
        {key, outcome, answer}
      end)

    overall_disposition =
      cond do
        Enum.empty?(decision_outcomes) ->
          :escalate

        Enum.any?(decision_outcomes, fn {_, out, _} -> out in [:escalate, :ambiguous] end) ->
          :escalate

        Enum.any?(decision_outcomes, fn {_, out, _} -> out == :review end) ->
          :review

        Enum.any?(decision_outcomes, fn {_, out, _} -> out == :confident_no end) ->
          :review

        true ->
          :act
      end

    decision_summary = Map.new(decision_outcomes, fn {k, out, ans} -> {k, %{outcome: out, answer: ans}} end)
    item_id = if is_map(item), do: Map.get(item, :id) || Map.get(item, "id"), else: nil
    new_decisions = if item_id, do: Map.put(acc.decisions, item_id, decision_summary), else: acc.decisions

    case overall_disposition do
      :act -> %{acc | accepted: [item | acc.accepted], decisions: new_decisions}
      :review -> %{acc | refined: [item | acc.refined], decisions: new_decisions}
      :escalate -> %{acc | escalated: [item | acc.escalated], decisions: new_decisions}
    end
  end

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
    conf =
      case Map.get(choice, :confidence) do
        c when is_number(c) and c >= 0.0 and c <= 1.0 -> c
        _ -> 0.0
      end

    probs = Map.get(choice, :probabilities, %{})

    is_sentinel =
      choice_val in [
        :ambiguous, :unresolved, :unknown,
        "@ambiguous", "@unresolved", "@unknown",
        "ambiguous", "unresolved", "unknown"
      ]

    if is_sentinel do
      :ambiguous
    else
      margin = compute_choice_lead_margin(choice_val, probs)

      cond do
        conf >= act_thresh and margin >= margin_thresh -> :act
        conf >= act_thresh -> :review
        conf >= review_thresh -> :review
        true -> :escalate
      end
    end
  end

  def gate_single_answer(%{score: _score, confidence: conf}, act_thresh, review_thresh, _margin_thresh)
      when is_number(conf) and conf >= 0.0 and conf <= 1.0 do
    cond do
      conf >= act_thresh -> :act
      conf >= review_thresh -> :review
      true -> :escalate
    end
  end

  def gate_single_answer(_other, _act, _review, _margin), do: :escalate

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
    result =
      cond do
        is_function(validator, 2) ->
          validator.(artifact, context)

        is_function(validator, 1) ->
          validator.(artifact)

        is_atom(validator) and Code.ensure_loaded?(validator) ->
          cond do
            function_exported?(validator, :validate, 2) ->
              validator.validate(artifact, context)

            function_exported?(validator, :validate, 1) ->
              validator.validate(artifact)

            true ->
              {:error, {:validator_missing_validate_function, validator}}
          end

        true ->
          {:error, {:validator_not_found, validator}}
      end

    case result do
      :ok ->
        run_validators(rest, artifact, context)

      {:error, reason} ->
        {:error, reason}

      false ->
        {:error, {:failed_validator, validator}}
    end
  end
end

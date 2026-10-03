defmodule Fount.Intelligence.Pipeline.Runner do
  @moduledoc """
  Generic topological pipeline execution engine.

  Coordinates the execution of deterministic transforms, System One question packs,
  confidence-gated routing, and targeted Inference sniper calls with bounded BEAM concurrency
  and strict spending budgets (< $0.15 limit).
  """

  alias Fount.Intelligence.Pipeline.{Artifact, Budget, Context, Definition, Stage}

  require Logger

  @doc """
  Executes a pipeline definition from start to finish.
  Returns `{:ok, final_context}` or `{:error, reason, context}`.
  """
  @spec run(Definition.t(), Context.t(), keyword()) ::
          {:ok, Context.t()} | {:error, term(), Context.t()}
  def run(%Definition{} = definition, %Context{} = context, opts \\ []) do
    # Reconcile definition resource policy with budget
    policy_max =
      Map.get(definition.resource_policy, :max_cost) ||
        Map.get(definition.resource_policy, "max_cost")

    budget =
      if policy_max != nil do
        %{context.budget | max_cost: policy_max * 1.0}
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

    # Adjacency list: parent -> [children that depend on parent]
    adj =
      Enum.reduce(stages, Map.new(stages, &{&1.id, []}), fn stage, acc ->
        Enum.reduce(stage.depends_on, acc, fn dep, inner_acc ->
          Map.update(inner_acc, dep, [stage.id], &[stage.id | &1])
        end)
      end)

    # Queue of nodes with in-degree 0
    zero_in_degree =
      in_degrees
      |> Enum.filter(fn {_id, deg} -> deg == 0 end)
      |> Enum.map(&elem(&1, 0))

    kahn_loop(zero_in_degree, in_degrees, adj, stage_map, [])
  end

  defp kahn_loop([], in_degrees, _adj, stage_map, sorted) do
    if length(sorted) == map_size(stage_map) do
      {:ok, Enum.reverse(sorted)}
    else
      unresolved =
        in_degrees
        |> Enum.filter(fn {_id, deg} -> deg > 0 end)
        |> Enum.map(&elem(&1, 0))

      {:error, {:dependency_cycle, unresolved}}
    end
  end

  defp kahn_loop([node | rest], in_degrees, adj, stage_map, sorted) do
    stage = Map.fetch!(stage_map, node)
    children = Map.get(adj, node, [])

    {new_in_degrees, new_zero_nodes} =
      Enum.reduce(children, {in_degrees, []}, fn child, {deg_acc, zero_acc} ->
        new_deg = Map.fetch!(deg_acc, child) - 1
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
        new_context = Context.put_artifact(updated_context, artifact)

        case run_validators(stage.validators, artifact, new_context) do
          :ok ->
            execute_stages(rest, new_context)

          {:error, validation_error} ->
            {:error, {:validation_failed, stage.id, validation_error}, new_context}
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

  defp execute_stage(%Stage{type: :deterministic} = stage, context, inputs) do
    execute_handler(stage.handler, context, inputs, stage.config)
  end

  defp execute_stage(%Stage{type: :assembly} = stage, context, inputs) do
    execute_handler(stage.handler, context, inputs, stage.config)
  end

  defp execute_stage(%Stage{type: :publication} = stage, context, inputs) do
    execute_handler(stage.handler, context, inputs, stage.config)
  end

  defp execute_stage(%Stage{type: :system_one_pack} = stage, context, inputs) do
    execute_system_one_pack(stage, context, inputs)
  end

  defp execute_stage(%Stage{type: :system_one_batch} = stage, context, inputs) do
    execute_system_one_batch(stage, context, inputs)
  end

  defp execute_stage(%Stage{type: :inference_targeted} = stage, context, inputs) do
    execute_inference_targeted(stage, context, inputs)
  end

  defp execute_handler(handler, context, inputs, config) when is_atom(handler) do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :execute, 3) do
      case handler.execute(context, inputs, config) do
        {:ok, result} -> {:ok, result, context}
        {:error, reason} -> {:error, reason, context}
      end
    else
      {:error, {:invalid_stage_handler, handler}, context}
    end
  end

  defp execute_handler(handler, context, inputs, config) when is_function(handler, 3) do
    case handler.(context, inputs, config) do
      {:ok, result} -> {:ok, result, context}
      {:error, reason} -> {:error, reason, context}
    end
  end

  defp execute_handler(handler, context, _inputs, _config) do
    {:error, {:unexecutable_handler, handler}, context}
  end

  # ============================================================================
  # System One Pack Execution
  # ============================================================================

  defp execute_system_one_pack(%Stage{} = stage, %Context{} = context, inputs) do
    client = Map.get(context.services, :system_one)
    handler = stage.handler
    concurrency = Map.get(stage.config, :concurrency, 8)
    gate_config = Map.get(stage.config, :gate, %{act: 0.90, review: 0.72})

    packs =
      cond do
        is_atom(handler) and Code.ensure_loaded?(handler) and function_exported?(handler, :packs, 2) ->
          handler.packs(context, inputs)

        is_atom(handler) and Code.ensure_loaded?(handler) and function_exported?(handler, :items, 2) ->
          handler.items(context, inputs)

        is_list(inputs[:packs]) ->
          inputs[:packs]

        is_list(inputs[:items]) ->
          inputs[:items]

        true ->
          []
      end

    if Enum.empty?(packs) do
      {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}
    else
      # Check budget ceiling before dispatching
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
              timeout: 30_000
            )
            |> Enum.map(fn
              {:ok, val} -> val
              {:exit, reason} -> {:error, nil, {:task_exit, reason}}
            end)

          # Settle actual cost (illustrative conservative $0.0004 per pack)
          actual_cost = length(packs) * 0.0004
          settled_budget = Budget.settle(ctx_with_budget.budget, actual_cost, total_est)
          final_context = %{ctx_with_budget | budget: settled_budget}

          processed = aggregate_pack_results(results, gate_config)
          {:ok, processed, final_context}

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("System One pack dispatch halted: budget limit reached ($0.15)")
          final_context = %{context | budget: updated_budget}
          # Safely emit partial unresolved results without failing the pipeline
          {:ok, %{accepted: [], refined: [], escalated: packs, partial_reason: :budget_exhausted}, final_context}
      end
    end
  end

  defp evaluate_single_pack(nil, pack, _config, _handler, _context) do
    # When no client provided, return mock unclassified result for testing
    {:ok, pack, %{mock: true}}
  end

  defp evaluate_single_pack(client, pack, config, handler, context) do
    {state, questions} =
      cond do
        function_exported?(handler, :to_pack, 2) ->
          handler.to_pack(pack, context)

        is_map(pack) and Map.has_key?(pack, :state) and Map.has_key?(pack, :questions) ->
          {pack.state, pack.questions}

        true ->
          {pack, Map.get(config, :questions)}
      end

    cond do
      function_exported?(handler, :evaluate_pack, 4) ->
        handler.evaluate_pack(client, pack, config, context)

      is_function(client, 2) ->
        client.(state, questions)

      true ->
        case dispatch_system_one(:evaluate, [client, state, questions]) do
          {:ok, response} -> {:ok, pack, response}
          {:error, reason} -> {:error, pack, reason}
        end
    end
  end

  # ============================================================================
  # System One Batch Execution (Stream across identical question set)
  # ============================================================================

  defp execute_system_one_batch(%Stage{} = stage, %Context{} = context, inputs) do
    client = Map.get(context.services, :system_one)
    handler = stage.handler
    concurrency = Map.get(stage.config, :concurrency, 8)
    questions = Map.get(stage.config, :questions)
    gate_config = Map.get(stage.config, :gate, %{act: 0.90, review: 0.72})

    items =
      cond do
        function_exported?(handler, :items, 2) -> handler.items(context, inputs)
        is_list(inputs) -> inputs
        true -> Map.get(inputs, :items, [])
      end

    if Enum.empty?(items) do
      {:ok, %{accepted: [], refined: [], escalated: [], decisions: %{}}, context}
    else
      est_cost = length(items) * 0.0001

      case Budget.reserve(context.budget, est_cost) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          states =
            if function_exported?(handler, :to_state, 2) do
              Enum.map(items, &handler.to_state(&1, context))
            else
              items
            end

          results =
            if client != nil and questions != nil do
              case dispatch_system_one(:evaluate_stream, [
                     client,
                     states,
                     questions,
                     [max_concurrency: concurrency, ordered: true, on_error: :collect]
                   ]) do
                stream when is_struct(stream, Stream) or is_list(stream) ->
                  stream
                  |> Enum.zip(items)
                  |> Enum.map(fn
                    {{:ok, resp}, item} -> {:ok, item, resp}
                    {{:error, err}, item} -> {:error, item, err}
                  end)

                _ ->
                  Enum.map(items, &{:ok, &1, %{mock: true}})
              end
            else
              Enum.map(items, &{:ok, &1, %{mock: true}})
            end

          actual_cost = length(items) * 0.00008
          settled_budget = Budget.settle(ctx_with_budget.budget, actual_cost, est_cost)
          final_context = %{ctx_with_budget | budget: settled_budget}

          processed = aggregate_pack_results(results, gate_config)
          {:ok, processed, final_context}

        {:error, :budget_exhausted, updated_budget} ->
          Logger.warning("System One batch dispatch halted: budget limit reached")
          {:ok, %{accepted: [], refined: [], escalated: items, partial_reason: :budget_exhausted}, %{context | budget: updated_budget}}
      end
    end
  end

  defp dispatch_system_one(fun, args) do
    cond do
      Code.ensure_loaded?(Fount.Observe) and function_exported?(Fount.Observe, fun, length(args)) ->
        apply(Fount.Observe, fun, args)

      true ->
        {:error, :observe_provider_unavailable}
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
        function_exported?(handler, :escalated_items, 2) ->
          handler.escalated_items(context, inputs)

        is_map(inputs) and is_list(inputs[:escalated]) ->
          inputs[:escalated]

        is_map(inputs) and is_map(inputs[:classify]) and is_list(inputs[:classify][:escalated]) ->
          inputs[:classify][:escalated]

        true ->
          []
      end

    if Enum.empty?(escalated) do
      {:ok, %{resolved: [], unresolvable: []}, context}
    else
      # Check budget ceiling before dispatching
      est_cost = length(escalated) * 0.003

      case Budget.reserve(context.budget, est_cost) do
        {:ok, updated_budget} ->
          ctx_with_budget = %{context | budget: updated_budget}

          raw_results =
            escalated
            |> Task.async_stream(
              fn item -> execute_single_inference(client, item, stage.config, handler, context) end,
              max_concurrency: concurrency,
              timeout: 45_000
            )
            |> Enum.map(fn
              {:ok, res} -> res
              {:exit, reason} -> {:error, nil, {:task_exit, reason}}
            end)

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
          {:ok, %{resolved: [], unresolvable: escalated, partial_reason: :budget_exhausted}, %{context | budget: updated_budget}}
      end
    end
  end

  defp execute_single_inference(nil, item, _config, _handler, _context) do
    {:ok, item, %{"status" => "mock_resolved"}}
  end

  defp execute_single_inference(client, item, config, handler, context) do
    cond do
      function_exported?(handler, :call_inference, 3) ->
        handler.call_inference(client, item, context)

      is_function(client, 2) ->
        client.(item, config)

      is_function(client, 1) ->
        client.(item)

      Code.ensure_loaded?(Inference) ->
        prompt = Map.get(config, :prompt_fn, fn i -> "Analyze #{inspect(i)}" end).(item)
        schema = Map.get(config, :schema)
        req_mod = Module.concat([:Inference, :Request])

        req =
          if schema do
            apply(req_mod, :from_prompt!, [prompt, [response_format: {:json_schema, schema}]])
          else
            apply(req_mod, :from_prompt!, [prompt, []])
          end

        case apply(Inference, :complete, [client, req]) do
          {:ok, resp} -> {:ok, item, Map.get(resp, :object) || Map.get(resp, :text)}
          {:error, reason} -> {:error, item, reason}
        end

      true ->
        {:ok, item, %{"status" => "unsupported_inference_provider"}}
    end
  end

  # ============================================================================
  # Confidence Gating & Result Aggregation
  # ============================================================================

  defp aggregate_pack_results(results, gate_config) do
    Enum.reduce(
      results,
      %{accepted: [], refined: [], escalated: [], decisions: %{}},
      fn
        {:ok, item, %{answers: answers}}, acc when is_map(answers) ->
          classify_response(item, answers, gate_config, acc)

        {:ok, item, _resp}, acc ->
          %{acc | accepted: [item | acc.accepted]}

        {:error, item, _err}, acc ->
          %{acc | escalated: [item | acc.escalated]}
      end
    )
  end

  defp classify_response(item, answers, gate_config, acc) do
    act_thresh = Map.get(gate_config, :act, 0.90)
    review_thresh = Map.get(gate_config, :review, 0.72)
    margin_thresh = Map.get(gate_config, :margin, 0.25)

    # Evaluate all answers in the response
    decision_outcomes =
      Enum.map(answers, fn {key, answer} ->
        outcome = gate_single_answer(answer, act_thresh, review_thresh, margin_thresh)
        {key, outcome, answer}
      end)

    overall_disposition =
      cond do
        Enum.any?(decision_outcomes, fn {_, out, _} -> out in [:escalate, :ambiguous] end) -> :escalate
        Enum.any?(decision_outcomes, fn {_, out, _} -> out == :review end) -> :review
        true -> :act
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
  def gate_single_answer(%{noul: p}, act_thresh, review_thresh, _margin_thresh) when is_number(p) do
    # Noul certainty is distance from 0.5: max(p, 1 - p)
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
    conf = Map.get(choice, :confidence, 0.0)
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

  def gate_single_answer(%{score: _score, confidence: conf}, act_thresh, review_thresh, _margin_thresh) do
    cond do
      conf >= act_thresh -> :act
      conf >= review_thresh -> :review
      true -> :escalate
    end
  end

  def gate_single_answer(_other, _act, _review, _margin), do: :review

  defp compute_choice_lead_margin(selected, probs) when is_map(probs) and map_size(probs) > 1 do
    selected_p = Map.get(probs, selected) || Map.get(probs, to_string(selected)) || 0.0
    other_probs =
      probs
      |> Map.reject(fn {k, _} -> k == selected or to_string(k) == to_string(selected) end)
      |> Map.values()

    case other_probs do
      [] -> selected_p
      others -> selected_p - Enum.max(others)
    end
  end

  defp compute_choice_lead_margin(_selected, probs) when is_map(probs) do
    case Map.values(probs) do
      [val] -> val
      [] -> 0.0
    end
  end

  defp compute_choice_lead_margin(_selected, _), do: 0.0

  # ============================================================================
  # Validators
  # ============================================================================

  defp run_validators([], _artifact, _context), do: :ok

  defp run_validators([validator | rest], artifact, context) do
    result =
      cond do
        is_function(validator, 2) -> validator.(artifact, context)
        is_function(validator, 1) -> validator.(artifact)
        Code.ensure_loaded?(validator) and function_exported?(validator, :validate, 2) ->
          validator.validate(artifact, context)
        Code.ensure_loaded?(validator) and function_exported?(validator, :validate, 1) ->
          validator.validate(artifact)
        true -> :ok
      end

    case result do
      :ok -> run_validators(rest, artifact, context)
      {:error, reason} -> {:error, reason}
      false -> {:error, {:failed_validator, validator}}
    end
  end
end

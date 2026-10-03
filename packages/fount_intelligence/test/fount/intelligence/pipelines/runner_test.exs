defmodule Fount.Intelligence.Pipeline.RunnerTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Budget, Context, Definition, Runner, Stage}

  describe "topological_sort/1" do
    test "correctly sorts linear dependencies" do
      s1 = Stage.new!(id: :a, type: :deterministic, handler: fn _, _, _ -> {:ok, 1} end)
      s2 = Stage.new!(id: :b, type: :deterministic, handler: fn _, _, _ -> {:ok, 2} end, depends_on: [:a])
      s3 = Stage.new!(id: :c, type: :deterministic, handler: fn _, _, _ -> {:ok, 3} end, depends_on: [:b])

      assert {:ok, sorted} = Runner.topological_sort([s3, s1, s2])
      assert Enum.map(sorted, & &1.id) == [:a, :b, :c]
    end

    test "correctly sorts branching diamond dependencies" do
      s_in = Stage.new!(id: :input, type: :deterministic, handler: fn _, _, _ -> {:ok, :raw} end)
      s_left = Stage.new!(id: :left, type: :deterministic, handler: fn _, _, _ -> {:ok, :l} end, depends_on: [:input])
      s_right = Stage.new!(id: :right, type: :deterministic, handler: fn _, _, _ -> {:ok, :r} end, depends_on: [:input])
      s_out = Stage.new!(id: :join, type: :deterministic, handler: fn _, _, _ -> {:ok, :j} end, depends_on: [:left, :right])

      assert {:ok, sorted} = Runner.topological_sort([s_out, s_right, s_left, s_in])
      ids = Enum.map(sorted, & &1.id)

      assert hd(ids) == :input
      assert List.last(ids) == :join
      assert :left in ids and :right in ids
    end

    test "detects dependency cycles" do
      s1 = Stage.new!(id: :a, type: :deterministic, handler: fn _, _, _ -> {:ok, 1} end, depends_on: [:b])
      s2 = Stage.new!(id: :b, type: :deterministic, handler: fn _, _, _ -> {:ok, 2} end, depends_on: [:a])

      assert {:error, {:dependency_cycle, cycle}} = Runner.topological_sort([s1, s2])
      assert :a in cycle and :b in cycle
    end
  end

  describe "gate_single_answer/4" do
    test "Noul distinguishes Confident Yes from Confident No" do
      # Confident Yes: p = 0.95 -> confidence = 0.95, yes? = true
      noul_yes = %SystemOneSDK.NoulAnswer{noul: 0.95, id: :speaker}
      assert Runner.gate_single_answer(noul_yes, 0.90, 0.70, 0.20) == :confident_yes

      # Confident No: p = 0.03 -> confidence = 0.97, yes? = false
      noul_no = %SystemOneSDK.NoulAnswer{noul: 0.03, id: :speaker}
      assert Runner.gate_single_answer(noul_no, 0.90, 0.70, 0.20) == :confident_no

      # Uncertain: p = 0.55 -> confidence = 0.55
      noul_uncertain = %SystemOneSDK.NoulAnswer{noul: 0.55, id: :speaker}
      assert Runner.gate_single_answer(noul_uncertain, 0.90, 0.70, 0.20) == :escalate
    end

    test "Choice checks margin and ambiguous sentinel" do
      # Decisive choice with wide margin
      choice_clean = %SystemOneSDK.ChoiceAnswer{
        choice: :speech,
        confidence: 0.94,
        probabilities: %{speech: 0.94, printed: 0.06},
        id: :role
      }
      assert Runner.gate_single_answer(choice_clean, 0.90, 0.70, 0.25) == :act

      # High confidence but narrow margin
      choice_narrow = %SystemOneSDK.ChoiceAnswer{
        choice: :speech,
        confidence: 0.91,
        probabilities: %{speech: 0.51, printed: 0.40, other: 0.09},
        id: :role
      }
      assert Runner.gate_single_answer(choice_narrow, 0.90, 0.70, 0.25) == :review

      # Ambiguous sentinel routes to :ambiguous
      choice_ambig = %SystemOneSDK.ChoiceAnswer{
        choice: :ambiguous,
        confidence: 0.95,
        probabilities: %{ambiguous: 0.95, speech: 0.05},
        id: :role
      }
      assert Runner.gate_single_answer(choice_ambig, 0.90, 0.70, 0.25) == :ambiguous
    end
  end

  describe "Budget ledger" do
    test "enforces max_cost cap" do
      budget = Budget.new(max_cost: 0.10)
      assert Budget.remaining(budget) == 0.10

      assert {:ok, b1} = Budget.reserve(budget, 0.04)
      assert Float.round(Budget.remaining(b1), 4) == 0.06

      assert {:ok, b2} = Budget.reserve(b1, 0.05)
      assert Float.round(Budget.remaining(b2), 4) == 0.01

      # Over budget reservation is rejected
      assert {:error, :budget_exhausted, b3} = Budget.reserve(b2, 0.02)
      assert b3.exhausted? == true
    end

    test "settle updates actual cost and releases reservation" do
      budget = Budget.new(max_cost: 0.10)
      {:ok, b1} = Budget.reserve(budget, 0.05)

      # Actual was only $0.02
      b2 = Budget.settle(b1, 0.02, 0.05)
      assert b2.settled_cost == 0.02
      assert b2.reserved_cost == 0.0
      assert Budget.remaining(b2) == 0.08
    end
  end

  describe "Multi-stage pipeline execution" do
    test "executes deterministic stages and flows artifacts" do
      s1 = Stage.new!(
        id: :intake,
        type: :deterministic,
        handler: fn _ctx, _inputs, _cfg ->
          {:ok, %{cues: ["JOHN", "SARAH", "WORK ORDER:"]}}
        end
      )

      s2 = Stage.new!(
        id: :filter,
        type: :deterministic,
        depends_on: [:intake],
        handler: fn _ctx, inputs, _cfg ->
          cues = inputs[:intake][:cues]
          filtered = Enum.reject(cues, &String.contains?(&1, ":"))
          {:ok, %{characters: filtered}}
        end
      )

      s3 = Stage.new!(
        id: :assemble,
        type: :assembly,
        depends_on: [:filter],
        handler: fn _ctx, inputs, _cfg ->
          chars = inputs[:filter][:characters]
          {:ok, %{cast_count: length(chars), names: chars}}
        end
      )

      defn = Definition.new!(
        id: :test_pipeline,
        version: 1,
        stages: [s1, s2, s3]
      )

      ctx = Context.new()

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      assert %Artifact{} = final_artifact = Map.get(final_ctx.artifacts, :assemble)
      assert final_artifact.data == %{cast_count: 2, names: ["JOHN", "SARAH"]}
      assert is_binary(final_artifact.content_hash)
    end

    test "halts remote calls safely if budget exhausted and preserves partial results" do
      stage = Stage.new!(
        id: :expensive_batch,
        type: :system_one_pack,
        config: %{est_cost_per_pack: 0.10},
        handler: TestPackHandler
      )

      defn = Definition.new!(id: :budget_test, version: 1, stages: [stage])

      # Context with $0.05 max budget
      ctx = Context.new(max_cost: 0.05)

      assert {:ok, final_ctx} = Runner.run(defn, ctx)

      # Stage should emit partial_reason: :budget_exhausted without crashing
      artifact = Map.get(final_ctx.artifacts, :expensive_batch)
      assert artifact.data.partial_reason == :budget_exhausted
    end
  end
end

defmodule TestPackHandler do
  @behaviour Fount.Intelligence.Pipeline.StageHandler

  def execute(_ctx, _inputs, _cfg), do: {:ok, %{}}
  def items(_ctx, _inputs), do: [%{id: 1}, %{id: 2}]
end

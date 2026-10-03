defmodule TestPackHandler do
  @behaviour Fount.Intelligence.Pipeline.StageHandler

  def execute(_ctx, _inputs, _cfg), do: {:ok, %{}}
  def packs(_ctx, _inputs), do: [%{id: 1}, %{id: 2}]
end

defmodule Fount.Intelligence.Pipeline.RunnerTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Budget, Context, Definition, Runner, Stage}

  describe "topological_sort/1" do
    test "correctly sorts linear dependencies" do
      s1 = Stage.new!(id: :a, type: :deterministic, handler: fn _, _, _ -> {:ok, 1} end)

      s2 =
        Stage.new!(
          id: :b,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, 2} end,
          depends_on: [:a]
        )

      s3 =
        Stage.new!(
          id: :c,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, 3} end,
          depends_on: [:b]
        )

      assert {:ok, sorted} = Runner.topological_sort([s3, s1, s2])
      assert Enum.map(sorted, & &1.id) == [:a, :b, :c]
    end

    test "correctly sorts branching diamond dependencies" do
      s_in = Stage.new!(id: :input, type: :deterministic, handler: fn _, _, _ -> {:ok, :raw} end)

      s_left =
        Stage.new!(
          id: :left,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, :l} end,
          depends_on: [:input]
        )

      s_right =
        Stage.new!(
          id: :right,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, :r} end,
          depends_on: [:input]
        )

      s_out =
        Stage.new!(
          id: :join,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, :j} end,
          depends_on: [:left, :right]
        )

      assert {:ok, sorted} = Runner.topological_sort([s_out, s_right, s_left, s_in])
      ids = Enum.map(sorted, & &1.id)

      assert hd(ids) == :input
      assert List.last(ids) == :join
      assert :left in ids and :right in ids
    end

    test "detects dependency cycles" do
      s1 =
        Stage.new!(
          id: :a,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, 1} end,
          depends_on: [:b]
        )

      s2 =
        Stage.new!(
          id: :b,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, 2} end,
          depends_on: [:a]
        )

      assert {:error, {:dependency_cycle, cycle}} = Runner.topological_sort([s1, s2])
      assert :a in cycle and :b in cycle
    end
  end

  @tag timeout: 2_000
  test "configured task deadlines bound both provider lanes" do
    blocked_client = fn _, _ ->
      receive do
        :release -> {:ok, %{}}
      end
    end

    for type <- [:system_one_pack, :inference_targeted] do
      input =
        Stage.new!(
          id: :input,
          type: :deterministic,
          handler: fn _, _, _ -> {:ok, %{candidates: [%{id: "cue", text: "GUARD"}]}} end
        )

      remote = Stage.new!(id: :remote, type: type, depends_on: [:input], handler: TestPackHandler)

      definition =
        Definition.new!(
          id: :bounded_provider,
          version: 1,
          stages: [input, remote],
          resource_policy: %{timeout_ms: 20}
        )

      context = Context.new(services: %{system_one: blocked_client, inference: blocked_client})
      assert {:ok, result} = Runner.run(definition, context)

      case type do
        :system_one_pack ->
          assert length(result.artifacts.remote.data.escalated) == 2

        :inference_targeted ->
          assert [%{reason: {:task_exit, :timeout}}] = result.artifacts.remote.data.unresolvable
      end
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

      # Singleton where selected choice is missing from probability map is rejected
      choice_mismatch = %{choice: :a, confidence: 0.95, probabilities: %{b: 0.95}}
      assert Runner.gate_single_answer(choice_mismatch, 0.90, 0.70, 0.25) == :review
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

    test "handles exact decimal caps without float precision errors" do
      budget = Budget.new(max_cost: 0.30)
      assert {:ok, b1} = Budget.reserve(budget, 0.10)
      assert {:ok, b2} = Budget.reserve(b1, 0.10)

      # In raw IEEE 754, 0.1 + 0.1 + 0.1 > 0.3; with normalized precision, exactly 0.3 is accepted!
      assert {:ok, b3} = Budget.reserve(b2, 0.10)
      assert b3.reserved_cost == 0.30
      # Next reservation is properly rejected
      assert {:error, :budget_exhausted, _} = Budget.reserve(b3, 0.01)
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
      s1 =
        Stage.new!(
          id: :intake,
          type: :deterministic,
          handler: fn _ctx, _inputs, _cfg ->
            {:ok, %{cues: ["JOHN", "SARAH", "WORK ORDER:"]}}
          end
        )

      s2 =
        Stage.new!(
          id: :filter,
          type: :deterministic,
          depends_on: [:intake],
          handler: fn _ctx, inputs, _cfg ->
            cues = inputs[:intake][:cues]
            filtered = Enum.reject(cues, &String.contains?(&1, ":"))
            {:ok, %{characters: filtered}}
          end
        )

      s3 =
        Stage.new!(
          id: :assemble,
          type: :assembly,
          depends_on: [:filter],
          handler: fn _ctx, inputs, _cfg ->
            chars = inputs[:filter][:characters]
            {:ok, %{cast_count: length(chars), names: chars}}
          end
        )

      defn =
        Definition.new!(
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
      stage =
        Stage.new!(
          id: :expensive_batch,
          type: :system_one_pack,
          config: %{est_cost_per_pack: 0.10},
          handler: TestPackHandler
        )

      defn = Definition.new!(id: :budget_test, version: 1, stages: [stage])

      # Context with $0.05 max budget and available service
      ctx = Context.new(max_cost: 0.05, services: %{system_one: fn _s, _q -> {:ok, %{}} end})

      assert {:ok, final_ctx} = Runner.run(defn, ctx)

      # Stage should emit partial_reason: :budget_exhausted without crashing
      artifact = Map.get(final_ctx.artifacts, :expensive_batch)
      assert artifact.data.partial_reason == :budget_exhausted
    end

    test "fails validation when validator fails and does NOT retain invalid artifact in context" do
      failing_validator = fn _artifact, _context -> {:error, :schema_mismatch} end

      stage =
        Stage.new!(
          id: :validated_stage,
          type: :deterministic,
          handler: fn _ctx, _inputs, _cfg -> {:ok, %{bad_data: 123}} end,
          validators: [failing_validator]
        )

      defn = Definition.new!(id: :val_test, version: 1, stages: [stage])
      ctx = Context.new()

      assert {:error, {:validation_failed, :validated_stage, :schema_mismatch}, returned_ctx} =
               Runner.run(defn, ctx)

      # Verify invalid artifact is NOT in context artifacts
      assert Map.get(returned_ctx.artifacts, :validated_stage) == nil
    end

    test "reports error when validator module does not exist" do
      stage =
        Stage.new!(
          id: :missing_val_stage,
          type: :deterministic,
          handler: fn _ctx, _inputs, _cfg -> {:ok, %{data: 1}} end,
          validators: [NonExistentValidatorModule]
        )

      defn = Definition.new!(id: :val_missing_test, version: 1, stages: [stage])
      ctx = Context.new()

      assert {:error,
              {:validation_failed, :missing_val_stage,
               {:validator_not_found, NonExistentValidatorModule}}, _} =
               Runner.run(defn, ctx)
    end

    test "survives worker crashes in async pack stream without killing caller" do
      crashing_client = fn _state, _questions ->
        raise "Simulated worker crash"
      end

      stage =
        Stage.new!(
          id: :crash_pack_stage,
          type: :system_one_pack,
          config: %{est_cost_per_pack: 0.001},
          handler: TestPackHandler
        )

      defn = Definition.new!(id: :crash_test, version: 1, stages: [stage])
      ctx = Context.new(services: %{system_one: crashing_client})

      # Caller process survives!
      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      artifact = Map.get(final_ctx.artifacts, :crash_pack_stage)
      # Crashed packs were safely routed to escalated
      assert length(artifact.data.escalated) == 2
    end

    test "fails with actionable error when required service is missing" do
      stage =
        Stage.new!(
          id: :remote_stage,
          type: :system_one_pack,
          config: %{est_cost_per_pack: 0.001},
          handler: TestPackHandler
        )

      defn = Definition.new!(id: :missing_svc_test, version: 1, stages: [stage])
      ctx = Context.new(services: %{})

      assert {:error, {:stage_failed, :remote_stage, {:missing_service, :system_one}}, final_ctx} =
               Runner.run(defn, ctx)

      # Reservation is released upon failure
      assert final_ctx.budget.reserved_cost == 0.0
    end
  end
end

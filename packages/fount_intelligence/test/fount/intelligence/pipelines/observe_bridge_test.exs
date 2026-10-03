defmodule Fount.Intelligence.Pipeline.ObserveBridgeTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Context, Dispatch, ObserveBridge}
  alias Fount.Intelligence.Pipelines.PrintedText
  alias Fount.Observe.{Distribution, Observation, Question, Sandbox}

  test "durable dispatch serializes real PrintedText span structs losslessly" do
    source = "INT. OFFICE - DAY\n\n!INSERT: WORK ORDER\n\n!AUTHORIZED STAFF ONLY\n"

    screenplay =
      source |> Fount.parse!() |> Fount.Screenplay.from_document(cast_resolution: :manual)

    parent = self()

    hook = fn phase, attrs ->
      send(parent, {phase, attrs})
      :ok
    end

    context =
      Context.new(
        source: source,
        opts: [screenplay: screenplay, dispatch_hook: hook]
      )

    assert {:ok, extracted} =
             PrintedText.extract_non_characters(context, %{}, %{})

    [pack | _] =
      PrintedText.packs(context, %{extract_non_characters: extracted})

    {state, questions} = PrintedText.to_pack(pack, context)

    assert {:ok, ^pack, %{answers: %{}}} =
             Dispatch.call(context, pack, state, questions, fn ->
               {:ok, pack, %{answers: %{}}}
             end)

    assert_receive {:before, attrs}

    assert attrs.request_snapshot["state"]["evidence"]["source_span"]["byte_start"] ==
             pack.candidate.source_span.byte_start

    assert attrs.request_snapshot["state"]["evidence"]["source_span"]["byte_end"] ==
             pack.candidate.source_span.byte_end

    assert_receive {:after, _}
    assert_receive {:validation, _}
  end

  describe "unpack_distribution/1" do
    test "unpacks choice distribution" do
      dist = %Distribution{
        kind: :choice,
        selected: "speech",
        confidence: 0.95,
        values: [{"speech", 0.95}, {"printed", 0.05}]
      }

      unpacked = ObserveBridge.unpack_distribution(dist)
      assert unpacked.choice == "speech"
      assert unpacked.confidence == 0.95
      assert unpacked.probabilities == %{"speech" => 0.95, "printed" => 0.05}
    end

    test "unpacks noul distribution" do
      dist = %Distribution{
        kind: :noul,
        confidence: 0.90,
        values: [{"true", 0.85}, {"false", 0.15}]
      }

      unpacked = ObserveBridge.unpack_distribution(dist)
      assert unpacked.noul == 0.85
    end

    test "unpacks score distribution" do
      dist = %Distribution{
        kind: :score,
        scalar: 0.75,
        confidence: 0.88,
        labels: ["high_tension"],
        values: []
      }

      unpacked = ObserveBridge.unpack_distribution(dist)
      assert unpacked.score == 0.75
      assert unpacked.confidence == 0.88
      assert unpacked.labels == ["high_tension"]
    end
  end

  describe "unpack_observations/1" do
    test "maps observation list to question-keyed map" do
      dist_role = %Distribution{
        kind: :choice,
        selected: "speech",
        confidence: 0.99,
        values: [{"speech", 0.99}]
      }

      dist_phys = %Distribution{kind: :noul, values: [{"true", 0.95}]}

      obs1 = %Observation{
        id: "role",
        kind: :choice,
        result: dist_role,
        target: %{},
        sensor_id: "test"
      }

      obs2 = %Observation{
        id: "physical",
        kind: :noul,
        result: dist_phys,
        target: %{},
        sensor_id: "test"
      }

      answers = ObserveBridge.unpack_observations([obs1, obs2])
      assert Map.has_key?(answers, "role")
      assert Map.has_key?(answers, "physical")
      assert answers["role"].choice == "speech"
      assert answers["physical"].noul == 0.95
    end
  end

  describe "evaluate_pack and evaluate_batch with Sandbox provider" do
    setup do
      provider = Sandbox.new!(%{"pack-1" => %{"visible" => 0.85}})

      screenplay =
        Fount.Screenplay.from_document(Fount.parse!("INT. ROOM - DAY\n\nMara enters.\n"))

      {:ok, provider: provider, context: Context.new(opts: [screenplay: screenplay])}
    end

    test "evaluates single pack with Fount.Observe.Provider", %{
      provider: provider,
      context: context
    } do
      pack = %{id: "pack-1"}
      state = %{passage: "Mara enters."}
      questions = [visible: Question.noul("Is behavior visible?")]

      assert {:ok, ^pack, resp} =
               ObserveBridge.evaluate_pack(provider, pack, state, questions, context)

      assert is_map(resp.answers)
      assert Map.has_key?(resp.answers, "visible")
      assert resp.answers["visible"].noul == 0.85
    end

    test "evaluates batch with Fount.Observe.Provider", %{provider: provider, context: context} do
      items = [%{id: "pack-1"}]
      eval_states = [%{passage: "Mara enters."}]
      questions = [visible: Question.noul("Is behavior visible?")]

      assert {:ok, evaluated} =
               ObserveBridge.evaluate_batch(provider, items, eval_states, questions, context)

      assert [{item, resp}] = evaluated
      assert item.id == "pack-1"
      assert resp.answers["visible"].noul == 0.85
    end
  end
end

defmodule Fount.Intelligence.Pipelines.CastTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.Cast

  describe "definition/1" do
    test "constructs valid pipeline definition with 5 stages" do
      defn = Cast.definition()
      assert defn.id == :cast_pipeline
      assert length(defn.stages) == 5

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      ids = Enum.map(sorted, & &1.id)

      assert ids == [
               :extract_candidates,
               :pack_candidates,
               :classify_candidates,
               :resolve_candidates,
               :assemble_cast
             ]
    end
  end

  describe "injected decision resolution" do
    @portable_fountain """
    INT. LAB - DAY

    DR. SMITH
    The serum is unstable.

    ALARM SOUND
    Warning, containment failure.

    DR. SMITH
    We must evacuate.
    """

    test "system one decisions alter candidate classification" do
      defn = Cast.definition(target_pack_size: 10)

      # Injected mock System One that classifies ALARM SOUND as printed/sound direction
      mock_system_one = fn state, _questions ->
        candidate_decisions =
          Map.new(state.candidates, fn c ->
            role =
              if c.text == "ALARM SOUND" do
                %{choice: :printed, confidence: 0.96, probabilities: %{printed: 0.96, speech: 0.04}}
              else
                %{choice: :speech, confidence: 0.98, probabilities: %{speech: 0.98, printed: 0.02}}
              end

            {c.id, %{"role" => role}}
          end)

        {:ok, state, %{candidate_decisions: candidate_decisions}}
      end

      ctx = Context.new(source: @portable_fountain, services: %{system_one: mock_system_one})

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      assemble_data = final_ctx.artifacts[:assemble_cast].data

      # "ALARM SOUND" without colon should be classified as printed document via model decision!
      printed_names = Enum.map(assemble_data.printed_documents, & &1.text)
      assert "ALARM SOUND" in printed_names

      # Only DR. SMITH should be a canonical character
      char_names = Enum.map(assemble_data.characters, & &1.display_name)
      assert "DR. SMITH" in char_names
      refute "ALARM SOUND" in char_names
    end

    @multi_cue_fountain """
    INT. LOADING DOCK - NIGHT

    EVAN
    Check the door lock.

    WORK ORDER
    Order 441 - Do Not Enter.

    MIRA (O.S.)
    I can hear footsteps outside.

    MIRA
    Never mind, it was the wind.
    """

    test "multi-cue pack returns distinct decisions per cue ID, handles O.S. presence, and flags omitted cue as unresolved" do
      defn = Cast.definition(target_pack_size: 10)

      # System One mock that evaluates candidate cues with candidate-specific decisions,
      # but OMITS the decision for the second MIRA cue.
      mock_system_one = fn state, _questions ->
        evan_cand = Enum.find(state.candidates, &(&1.text == "EVAN"))
        work_order_cand = Enum.find(state.candidates, &(&1.text == "WORK ORDER"))
        mira_os_cand = Enum.find(state.candidates, &(&1.text == "MIRA" and &1.ext == "(O.S.)"))
        _mira_norm_cand = Enum.find(state.candidates, &(&1.text == "MIRA" and &1.ext in [nil, ""]))

        # Build candidate-specific decision map
        candidate_decisions = %{}

        candidate_decisions =
          if evan_cand do
            Map.put(candidate_decisions, evan_cand.id, %{
              "role" => %{choice: :speech, confidence: 0.99, probabilities: %{speech: 0.99, printed: 0.01}},
              "physical" => %{noul: 0.95},
              "delivery" => %{choice: :direct, confidence: 0.98, probabilities: %{direct: 0.98}}
            })
          else
            candidate_decisions
          end

        candidate_decisions =
          if work_order_cand do
            Map.put(candidate_decisions, work_order_cand.id, %{
              "role" => %{choice: :printed, confidence: 0.97, probabilities: %{printed: 0.97, speech: 0.03}},
              "physical" => %{noul: 0.10},
              "delivery" => %{choice: :direct, confidence: 0.90, probabilities: %{direct: 0.90}}
            })
          else
            candidate_decisions
          end

        candidate_decisions =
          if mira_os_cand do
            Map.put(candidate_decisions, mira_os_cand.id, %{
              "role" => %{choice: :speech, confidence: 0.98, probabilities: %{speech: 0.98, printed: 0.02}},
              # O.S. cue: physical presence is CONFIDENTLY NO (noul 0.05),
              # which is valid O.S. dialogue, NOT uncertainty!
              "physical" => %{noul: 0.05},
              "delivery" => %{choice: :off_screen, confidence: 0.95, probabilities: %{off_screen: 0.95}}
            })
          else
            candidate_decisions
          end

        # NOTE: mira_norm_cand is INTENTIONALLY OMITTED from decisions!
        {:ok, state, %{candidate_decisions: candidate_decisions}}
      end

      ctx = Context.new(source: @multi_cue_fountain, services: %{system_one: mock_system_one})

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      assemble_art = final_ctx.artifacts[:assemble_cast]
      result = assemble_art.data

      # 1. Candidate decisions are attached by exact candidate ID:
      # EVAN is classified as speech
      assert Enum.any?(result.characters, &(&1.display_name == "EVAN"))

      # WORK ORDER is classified as printed text, NOT a speaker
      assert Enum.any?(result.printed_documents, &(&1.text == "WORK ORDER"))
      refute Enum.any?(result.characters, &(&1.display_name == "WORK ORDER"))

      # MIRA (O.S.) is classified as speech with presence: false, delivery: off_screen
      mira_os_occ = Enum.find(result.occurrences, &(&1.extension == "(O.S.)"))
      assert mira_os_occ != nil
      assert mira_os_occ.role == :speaker
      assert mira_os_occ.presence == false
      assert mira_os_occ.delivery == :off_screen

      # 2. Omitted cue (second MIRA) must NOT silently default to speaker:
      # It must be recorded in unresolved with reason :unassessed_candidate
      candidates = final_ctx.artifacts[:extract_candidates].data.candidates
      omitted_cand = Enum.find(candidates, &(&1.text == "MIRA" and &1.extension in [nil, ""]))
      assert omitted_cand != nil

      assert result.coverage.complete == false
      assert Enum.any?(result.unresolved, fn unres ->
        unres.candidate_id == omitted_cand.id and unres.reason in [:unassessed_candidate, :missing_decision]
      end)
    end
  end
end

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
        # Find candidate with text "ALARM SOUND"
        alarm_cand = Enum.find(state.candidates, &(&1.text == "ALARM SOUND"))
        smith_cand = Enum.find(state.candidates, &(&1.text == "DR. SMITH"))

        answers =
          if alarm_cand do
            %{
              "role" => %SystemOneSDK.ChoiceAnswer{
                choice: :printed,
                confidence: 0.96,
                probabilities: %{printed: 0.96, speech: 0.04},
                id: :role
              }
            }
          else
            %{
              "role" => %SystemOneSDK.ChoiceAnswer{
                choice: :speech,
                confidence: 0.98,
                probabilities: %{speech: 0.98, printed: 0.02},
                id: :role
              }
            }
          end

        # Map decisions to candidates
        item = alarm_cand || smith_cand
        {:ok, item, %{answers: answers}}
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
  end
end

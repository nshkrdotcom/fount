defmodule Fount.Intelligence.Pipelines.PrintedTextTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.PrintedText

  describe "definition/1" do
    test "constructs valid pipeline definition with 3 stages" do
      defn = PrintedText.definition()
      assert defn.id == :printed_text_pipeline
      assert length(defn.stages) == 3

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      ids = Enum.map(sorted, & &1.id)
      assert ids == [:extract_non_characters, :classify_entities, :assemble_entities]
    end
  end

end

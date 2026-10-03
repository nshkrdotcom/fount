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

end

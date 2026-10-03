defmodule Fount.Intelligence.Pipelines.ScreenplayImportTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.ScreenplayImport

  describe "definition/1" do
    test "constructs valid 15-stage unified pipeline definition with valid DAG" do
      defn = ScreenplayImport.definition()
      assert defn.id == :screenplay_import_pipeline
      assert defn.version == 2
      assert length(defn.stages) == 15

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      ids = Enum.map(sorted, & &1.id)

      # Verify stage ordering
      assert hd(ids) in [:extract_candidates, :extract_headings, :extract_non_characters]
      assert List.last(ids) == :assemble_master_import

      assert Enum.find_index(ids, &(&1 == :assemble_cast)) <
               Enum.find_index(ids, &(&1 == :generate_pairs))

      assert Enum.find_index(ids, &(&1 == :assemble_identities)) <
               Enum.find_index(ids, &(&1 == :assemble_master_import))
    end
  end

end

defmodule Fount.Intelligence.Pipelines.LocationsTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.Locations

  describe "definition/1" do
    test "constructs valid 3-stage pipeline" do
      defn = Locations.definition()
      assert defn.id == :locations_pipeline
      assert length(defn.stages) == 3

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      assert Enum.map(sorted, & &1.id) == [
               :extract_headings,
               :canonicalize_locations,
               :assemble_locations
             ]
    end
  end

end

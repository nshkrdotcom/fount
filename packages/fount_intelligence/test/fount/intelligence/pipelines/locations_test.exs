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

  describe "portable slugline parsing test" do
    @portable_fountain """
    EST. CITY SKYLINE - DAY

    A helicopter sweeps across the bay.

    INT./EXT. CAR - NIGHT (LATER)

    Rain on the windshield.

    INT. NORTH STATION - PLATFORM - LATE NIGHT (2030)

    The train slows to a halt.

    INT. LAB (EAST - WEST) - MORNING

    White lights flicker.
    """

    test "handles complex settings, parenthesized modifiers, dates, and sub-locations" do
      defn = Locations.definition()
      ctx = Context.new(source: @portable_fountain)

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_locations].data

      assert result.heading_count == 4
      assert result.coverage.complete == true

      headings_by_text = Map.new(result.headings, &{&1.full_text, &1})

      # 1. EST. CITY SKYLINE - DAY
      est = Map.fetch!(headings_by_text, "EST. CITY SKYLINE - DAY")
      assert est.setting == "EST"
      assert est.time_of_day == "DAY"
      assert est.place_entity_id != nil

      # 2. INT./EXT. CAR - NIGHT (LATER)
      ie = Map.fetch!(headings_by_text, "INT./EXT. CAR - NIGHT (LATER)")
      assert ie.setting == "INT/EXT"
      assert ie.primary_place == "CAR"

      # 3. INT. NORTH STATION - PLATFORM - LATE NIGHT (2030)
      station = Map.fetch!(headings_by_text, "INT. NORTH STATION - PLATFORM - LATE NIGHT (2030)")
      assert station.setting == "INT"
      assert station.primary_place == "NORTH STATION"
      assert station.sub_location == "PLATFORM"
      assert station.date_or_era == "2030"

      # 4. INT. LAB (EAST - WEST) - MORNING
      lab = Map.fetch!(headings_by_text, "INT. LAB (EAST - WEST) - MORNING")
      assert lab.setting == "INT"
      assert lab.primary_place == "LAB (EAST - WEST)"
    end
  end
end

defmodule Fount.Intelligence.Pipelines.IdentityTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.{Cast, Identity}

  describe "definition/1" do
    test "constructs valid 3-stage identity pipeline" do
      defn = Identity.definition()
      assert defn.id == :identity_pipeline
      assert length(defn.stages) == 3

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      assert Enum.map(sorted, & &1.id) == [:generate_pairs, :verify_pairs, :assemble_identities]
    end
  end

  describe "portable identity constraint test" do
    test "negative constraint prevents merging co-occurring characters" do
      # Two characters with token containment who speak in the same scene
      char_a = %{
        entity_id: "entity:character:john_doe",
        display_name: "JOHN DOE",
        occurrence_count: 5,
        occurrence_ids: ["occ1", "occ2"],
        evidence: %{}
      }

      char_b = %{
        entity_id: "entity:character:doe",
        display_name: "DOE",
        occurrence_count: 3,
        occurrence_ids: ["occ3"],
        evidence: %{}
      }

      # Both speak in scene 1 -> co-occurring
      occurrences = [
        %{character_name: "JOHN DOE", scene_ordinal: 1},
        %{character_name: "DOE", scene_ordinal: 1}
      ]

      cast_data = %{characters: [char_a, char_b], occurrences: occurrences}

      defn = Identity.definition()
      ctx =
        Context.new()
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      # Because they co-occur in scene 1, they are classified as family_relative, NOT merged!
      assert result.total_canonical_characters == 2
      names = Enum.map(result.canonical_characters, & &1.display_name)
      assert "JOHN DOE" in names and "DOE" in names
    end

    test "numbered characters with different digits are never merged" do
      char1 = %{entity_id: "e1", display_name: "GUARD #1", occurrence_count: 2, occurrence_ids: [], evidence: %{}}
      char2 = %{entity_id: "e2", display_name: "GUARD #2", occurrence_count: 2, occurrence_ids: [], evidence: %{}}

      cast_data = %{characters: [char1, char2], occurrences: []}

      defn = Identity.definition()
      ctx = Context.new() |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      # 0 pairs generated for numbered roles
      assert result.verified_pair_count == 0
      assert result.total_canonical_characters == 2
    end
  end
end

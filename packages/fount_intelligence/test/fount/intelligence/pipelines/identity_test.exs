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

      occurrences = [
        %{character_name: "JOHN DOE", scene_ordinal: 1},
        %{character_name: "DOE", scene_ordinal: 1}
      ]

      cast_data = %{characters: [char_a, char_b], occurrences: occurrences}

      defn = Identity.definition()

      ctx =
        Context.new(services: test_services())
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      assert result.total_canonical_characters == 2
      names = Enum.map(result.canonical_characters, & &1.display_name)
      assert "JOHN DOE" in names and "DOE" in names
    end

    test "numbered characters with different digits are never merged" do
      char1 = %{
        entity_id: "e1",
        display_name: "GUARD #1",
        occurrence_count: 2,
        occurrence_ids: [],
        evidence: %{}
      }

      char2 = %{
        entity_id: "e2",
        display_name: "GUARD #2",
        occurrence_count: 2,
        occurrence_ids: [],
        evidence: %{}
      }

      cast_data = %{characters: [char1, char2], occurrences: []}

      defn = Identity.definition()

      ctx =
        Context.new(services: test_services())
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      assert result.verified_pair_count == 0
      assert result.total_canonical_characters == 2
    end

    test "cannot-link constraint blocks bridge merge between GUARD #1 and GUARD #2 via GUARD" do
      # GUARD #1 (2 turns), GUARD (5 turns), GUARD #2 (1 turn)
      g1 = %{
        entity_id: "e1",
        display_name: "GUARD #1",
        occurrence_count: 2,
        occurrence_ids: ["g1_1", "g1_2"],
        evidence: %{}
      }

      g = %{
        entity_id: "eg",
        display_name: "GUARD",
        occurrence_count: 5,
        occurrence_ids: ["g_1", "g_2"],
        evidence: %{}
      }

      g2 = %{
        entity_id: "e2",
        display_name: "GUARD #2",
        occurrence_count: 1,
        occurrence_ids: ["g2_1"],
        evidence: %{}
      }

      cast_data = %{characters: [g1, g, g2], occurrences: []}

      defn = Identity.definition()

      ctx =
        Context.new(services: test_services())
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      # GUARD #1 and GUARD #2 can NEVER end up in the same canonical component!
      # One may merge with GUARD, but the other cannot!
      for char <- result.canonical_characters do
        all_names = [char.display_name | char.aliases]
        refute "GUARD #1" in all_names and "GUARD #2" in all_names
      end
    end

    test "temporal endpoint ordering handles OLD LOGAN and LOGAN correctly" do
      old_l = %{
        entity_id: "e_old",
        display_name: "OLD LOGAN",
        occurrence_count: 3,
        occurrence_ids: ["o1"],
        evidence: %{}
      }

      logan = %{
        entity_id: "e_logan",
        display_name: "LOGAN",
        occurrence_count: 10,
        occurrence_ids: ["l1"],
        evidence: %{}
      }

      cast_data = %{characters: [old_l, logan], occurrences: []}

      defn = Identity.definition()

      ctx =
        Context.new(services: test_services())
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      # Both characters remain distinct nodes
      assert result.total_canonical_characters == 2

      # Temporal link correctly identifies LOGAN as base and OLD LOGAN as version
      [link] = result.temporal_version_links
      assert link.base_name == "LOGAN"
      assert link.version_name == "OLD LOGAN"
    end
  end

  defp test_services do
    mock_system_one = fn state, _questions ->
      if is_map(state) and Map.has_key?(state, :candidates) do
        {:ok, state, %{candidate_decisions: evaluate_test_candidates(state.candidates)}}
      else
        fixture_identity_answer(state)
      end
    end

    mock_inference = fn item, _cfg ->
      {:ok, item, %{"role" => "speech", "status" => "resolved"}}
    end

    %{system_one: mock_system_one, inference: mock_inference}
  end

  defp fixture_identity_answer(state) do
    relation =
      if state.relationship_hypothesis == :alias_candidate,
        do: :identical,
        else: state.relationship_hypothesis

    {:ok, state,
     %{
       answers: %{
         "same_person" => %{
           noul: if(relation in [:family_relative, :distinct_different], do: 0.01, else: 0.99)
         },
         "relationship" => %{
           choice: relation,
           confidence: 0.99,
           probabilities: %{relation => 0.99}
         }
       }
     }}
  end

  defp evaluate_test_candidates(candidates) do
    Map.new(candidates, &build_test_candidate_entry/1)
  end

  defp build_test_candidate_entry(c) do
    text = c[:text] || c["text"] || ""
    ext = c[:ext] || c["ext"] || ""
    id = c[:id] || c["id"]

    role_choice = if printed_test_candidate?(text), do: :printed, else: :speech
    is_os = String.contains?(ext, "O.S.")
    is_vo = String.contains?(ext, "V.O.")
    delivery_choice = test_delivery_choice(is_os, is_vo)
    physical_noul = if is_os or is_vo, do: 0.05, else: 0.95

    decisions = %{
      "role" => %{
        choice: role_choice,
        confidence: 0.99,
        probabilities: %{role_choice => 0.99}
      },
      "physical" => %{noul: physical_noul},
      "delivery" => %{
        choice: delivery_choice,
        confidence: 0.98,
        probabilities: %{delivery_choice => 0.98}
      }
    }

    {id, decisions}
  end

  defp printed_test_candidate?(text) do
    String.contains?(text, [":", " / ", "CHARGE"]) or byte_size(text) > 35 or
      Enum.any?(
        ["COUNT ", "ON THE ", "ON EVAN'S", "WORK ORDER", "CHYRON", "INSERT", "TITLE"],
        &String.starts_with?(text, &1)
      )
  end

  defp test_delivery_choice(true, _), do: :off_screen
  defp test_delivery_choice(_, true), do: :voice_over
  defp test_delivery_choice(_, _), do: :direct
end

defmodule Fount.Intelligence.Pipelines.IdentityTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, ResourceLimits, Runner}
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
        %{entity_id: char_a.entity_id, character_name: "JOHN DOE", scene_ordinal: 1},
        %{entity_id: char_b.entity_id, character_name: "DOE", scene_ordinal: 1}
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

      assert result.verified_pair_count == 1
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
      assert link.base_entity_id == "e_logan"
      assert link.version_entity_id == "e_old"
    end
  end

  describe "Phase 5: Demolition of static role lists and heuristic bypasses in identity" do
    test "identity.ex contains zero hardcoded generic role word lists and no generic_repeat_pairs" do
      identity_source = File.read!("lib/fount/intelligence/pipelines/identity.ex")
      refute identity_source =~ "GUARD COP NURSE"
      refute identity_source =~ "~w(GUARD"
      refute identity_source =~ "generic_repeat_pairs"
    end

    test "numbered roles are proposed to model and verified as distinct (no regex ignore)" do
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

      # Verified by model, not ignored by regex heuristic
      assert result.verified_pair_count == 1
      assert result.total_canonical_characters == 2
    end

    test "same-name characters across scenes are proposed for model verification" do
      char1 = %{
        entity_id: "p1",
        display_name: "DOCTOR",
        occurrence_count: 1,
        occurrence_ids: ["occ_1"],
        evidence: %{}
      }

      char2 = %{
        entity_id: "p2",
        display_name: "DOCTOR",
        occurrence_count: 1,
        occurrence_ids: ["occ_2"],
        evidence: %{}
      }

      cast_data = %{characters: [char1, char2], occurrences: []}
      defn = Identity.definition()

      ctx =
        Context.new(services: test_services())
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      # Proposed and verified, not discarded by u1 == u2 -> :ignore
      assert result.verified_pair_count == 1
    end

    test "triangle contradiction produces unresolved conflict and incomplete coverage" do
      char_a = %{
        entity_id: "c_a",
        display_name: "OFFICER A",
        occurrence_count: 5,
        occurrence_ids: ["occ_a"],
        evidence: %{}
      }

      char_b = %{
        entity_id: "c_b",
        display_name: "OFFICER",
        occurrence_count: 3,
        occurrence_ids: ["occ_b"],
        evidence: %{}
      }

      char_c = %{
        entity_id: "c_c",
        display_name: "OFFICER C",
        occurrence_count: 2,
        occurrence_ids: ["occ_c"],
        evidence: %{}
      }

      mock_system_one = fn state, _questions ->
        names = [state.name_a, state.name_b]

        # A = B (identical), B = C (identical), but A != C (distinct_different)
        rel =
          cond do
            "OFFICER A" in names and "OFFICER" in names -> :same_person
            "OFFICER" in names and "OFFICER C" in names -> :same_person
            true -> :distinct_people
          end

        {:ok, state,
         %{
           answers: %{
             "same_person" => %{
               noul: if(rel == :same_person, do: 0.99, else: 0.01)
             },
             "relationship" => %{
               choice: rel,
               confidence: 0.99,
               probabilities: %{rel => 0.99}
             }
           }
         }}
      end

      services = %{
        system_one: mock_system_one,
        inference: fn item, _cfg -> {:ok, item, %{}} end
      }

      cast_data = %{characters: [char_a, char_b, char_c], occurrences: []}
      defn = Identity.definition()

      ctx =
        Context.new(services: services)
        |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast_data))

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_identities].data

      assert result.conflicts != []
      assert result.coverage.complete == false
      assert Enum.any?(result.conflicts, &(&1.reason == :cannot_link_contradiction))
    end
  end

  test "accepted same-person decisions can merge aliases in the same scene" do
    a = %{
      entity_id: "a",
      display_name: "NOVA",
      occurrence_count: 1,
      occurrence_ids: ["oa"],
      evidence: %{}
    }

    b = %{
      entity_id: "b",
      display_name: "DR. NOVA",
      occurrence_count: 1,
      occurrence_ids: ["ob"],
      evidence: %{}
    }

    pair = %{
      id: "ab",
      char_a: a,
      char_b: b,
      relationship_hypothesis: :alias_candidate,
      co_occurring: true
    }

    decisions = %{
      pair.id => %{
        "same_person" => %{outcome: :confident_yes, answer: %{noul: 0.99}},
        "relationship" => %{outcome: :act, answer: %{choice: "same_person"}}
      }
    }

    assert {:ok, result} =
             Identity.assemble_identities(
               Context.new(),
               %{
                 generate_pairs: %{
                   characters: [a, b],
                   occurrences: [],
                   pairs: [pair],
                   co_occurrences: MapSet.new([{"a", "b"}])
                 },
                 verify_pairs: %{decisions: decisions}
               },
               %{}
             )

    assert result.total_canonical_characters == 1
    assert result.coverage.complete
  end

  test "contradictory components remain separate regardless of edge order" do
    chars =
      for id <- ["a", "b", "c"],
          do: %{
            entity_id: id,
            display_name: id,
            occurrence_count: 1,
            occurrence_ids: [id],
            evidence: %{}
          }

    [a, b, c] = chars
    ab = %{id: "ab", char_a: a, char_b: b}
    bc = %{id: "bc", char_a: b, char_b: c}

    for edges <- [[ab, bc], [bc, ab]] do
      {clusters, conflicts} = Identity.build_clusters(chars, edges, MapSet.new([{"a", "c"}]))
      assert length(clusters) == 3
      assert Enum.sort(Enum.map(clusters, & &1.member_ids)) == [["a"], ["b"], ["c"]]
      assert Enum.any?(conflicts, &(&1.reason == :cannot_link_contradiction))
    end
  end

  test "missing and duplicate provisional bindings fail before proposal dispatch" do
    c = %{entity_id: "one", display_name: "TECH", evidence: %{}}

    for {characters, occurrences, error} <- [
          {[%{c | entity_id: nil}], [], :missing_provisional_entity_id},
          {[c, c], [], :duplicate_provisional_entity_id},
          {[c], [%{scene_ordinal: 1, character_name: "TECH"}], :unbound_character_occurrence}
        ] do
      assert {:error, ^error} =
               Identity.generate_pairs(
                 Context.new(),
                 %{cast: %{characters: characters, occurrences: occurrences}},
                 %{}
               )
    end
  end

  test "proposal caps preserve exact deferred counts and incomplete coverage" do
    chars =
      for id <- ["a", "b", "c", "d"],
          do: %{entity_id: id, display_name: "TECH", evidence: %{}, occurrence_count: 1}

    ctx =
      Context.new(
        opts: [
          resource_limits: ResourceLimits.new(max_pair_proposals: 1)
        ]
      )

    assert {:ok, generated} =
             Identity.generate_pairs(ctx, %{cast: %{characters: chars, occurrences: []}}, %{})

    assert length(generated.pairs) == 1
    assert generated.total_pairs == 6
    assert generated.unassessed_pairs_count == 5

    assert length(Enum.uniq(generated.unassessed_pairs ++ Enum.map(generated.pairs, & &1.id))) ==
             6

    assert {:ok, result} = Identity.assemble_identities(ctx, %{generate_pairs: generated}, %{})
    refute result.coverage.complete
    assert result.coverage.unassessed_pairs_count == 5
    assert result.name_to_entity_id == %{}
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
           noul:
             if(relation in [:family_relative, :distinct_different, :distinct_people],
               do: 0.01,
               else: 0.99
             )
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

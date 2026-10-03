defmodule Fount.Intelligence.Pipelines.Phase5RegressionTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, ObserveBridge, ResourceLimits, Runner}
  alias Fount.Intelligence.Pipelines.{Identity, PrintedText, ScreenplayImport}
  alias Fount.Observe.{Error, Sandbox}

  test "merging repeated prose mentions preserves independently addressable occurrences" do
    source = "INT. ROOM - DAY\n\nNOVA and NOVA wait.\n"
    ctx = Context.new(source: source, services: services(0.99, :same_person))

    assert {:ok, final} = Runner.run(ScreenplayImport.definition(include_prose: true), ctx)
    cast = final.artifacts.assemble_cast.data
    master = final.artifacts.assemble_master_import.data
    [character] = master.characters
    assert length(master.speaker_occurrences) == 2

    assert Enum.sort(Enum.map(master.speaker_occurrences, & &1.occurrence_id)) ==
             Enum.sort(Enum.map(cast.occurrences, & &1.occurrence_id))

    assert character.occurrence_ids == Enum.sort(Enum.map(cast.occurrences, & &1.occurrence_id))
    assert Enum.all?(master.speaker_occurrences, &(&1.entity_id == character.entity_id))

    assert {:ok, canonical} = ScreenplayImport.run(source, services: services(0.99, :same_person))
    mentions = Enum.filter(canonical["occurrences"], &(&1["role"] == "mentioned"))
    assert length(Enum.uniq_by(mentions, & &1["local_id"])) == 2

    assert Enum.map(mentions, fn m ->
             [e] = m["evidence"]
             {e["byte_start"], e["byte_end"], e["quote"]}
           end) == [{17, 21, "NOVA"}, {26, 30, "NOVA"}]
  end

  test "all incompatible accepted sameness and relationship answers remain unresolved" do
    for {probability, relation} <- [
          {0.99, :distinct_people},
          {0.99, :family_relative},
          {0.01, :same_person},
          {0.01, :temporal_version}
        ] do
      result = identity_result([character("a"), character("b")], probability, relation)
      refute result.coverage.complete
      assert result.total_canonical_characters == 2
      assert result.verified_pair_count == 0
      assert result.temporal_version_links == []
      assert result.family_relative_links == []
      assert [pair_id] = result.coverage.unresolved_pairs

      assert [%{reason: :contradictory_pair_answers, pair_id: ^pair_id, decisions: decisions}] =
               result.conflicts

      assert decisions["same_person"].outcome in [:confident_yes, :confident_no]
      assert decisions["relationship"].outcome == :act
    end
  end

  test "temporal relationships preserve equal-label endpoints without inventing direction" do
    for ids <- [["a", "b"], ["b", "a"]] do
      result = identity_result(Enum.map(ids, &character/1), 0.99, :temporal_version)
      assert [%{entity_a: a, entity_b: b, direction: :unresolved}] = result.temporal_version_links
      assert [a, b] == ids
      refute a == b
      refute result.coverage.complete
      assert result.coverage.unresolved_pair_count == 1
    end
  end

  test "temporal edges cannot collapse through accepted same-person paths" do
    chars = Enum.map(["a", "b", "c"], &character/1)

    svc = fn state, _ ->
      relation =
        if [state.entity_id_a, state.entity_id_b] == ["a", "c"],
          do: :temporal_version,
          else: :same_person

      answer(0.99, relation)
    end

    ctx =
      Context.new(services: %{system_one: svc})
      |> Context.put_artifact(
        Artifact.new(:assemble_cast, "cast_v1", %{characters: chars, occurrences: []})
      )

    assert {:ok, final} = Runner.run(Identity.definition(), ctx)
    result = final.artifacts.assemble_identities.data
    assert result.total_canonical_characters == 3
    assert [%{entity_a: "a", entity_b: "c"}] = result.temporal_version_links
    refute result.coverage.complete
  end

  test "Jaro-Winkler proposals include near names above the specified threshold" do
    chars = [
      %{character("a") | display_name: "MARIEL"},
      %{character("b") | display_name: "MARIAN"}
    ]

    assert {:ok, generated} =
             Identity.generate_pairs(
               Context.new(),
               %{cast: %{characters: chars, occurrences: []}},
               %{}
             )

    assert [%{char_a: %{entity_id: "b"}, char_b: %{entity_id: "a"}}] = generated.pairs
  end

  test "canonical coverage retains all 45 obligations and a reproducible deferred inventory" do
    source = "INT. ROOM - DAY\n\n" <> Enum.map_join(1..10, "\n", fn _ -> "TECH\nWait.\n" end)

    opts = [
      services: services(0.99, :same_person),
      resource_limits: ResourceLimits.new(max_pair_proposals: 1)
    ]

    assert {:ok, result} = ScreenplayImport.run(source, opts)
    coverage = result["coverage"]["identity"]
    assert coverage["total_pairs"] == 45
    assert coverage["selected_pair_count"] == 1
    assert coverage["assessed_pair_count"] == 1
    assert coverage["resolved_pair_count"] == 1
    assert coverage["unresolved_pair_count"] == 0
    assert coverage["unassessed_pairs_count"] == 44
    assert coverage["deferred_reason"] == "pair_proposal_limit"
    assert coverage["unassessed_pairs_sampled"]
    assert length(coverage["unassessed_pairs"]) == 32
    deferred = Identity.deferred_pair_ids(coverage["proposal_inventory"]) |> Enum.to_list()
    assert length(deferred) == 44
    assert length(Enum.uniq(deferred)) == 44
    assert Enum.take(deferred, 32) == coverage["unassessed_pairs"]

    assert [%{"reason_code" => "unsupported_scope", "explanation" => explanation}] =
             result["unresolved"]

    assert explanation =~ "44 identity obligations"
  end

  test "standalone Identity requests bind to the supplied revision and exact endpoint evidence" do
    source = "INT. ROOM - DAY\n\nNOVA and NOVA wait.\n"
    screenplay = Fount.Screenplay.from_document(Fount.parse!(source), cast_resolution: :manual)

    ctx =
      Context.new(
        source: source,
        opts: [screenplay: screenplay],
        services: services(0.99, :same_person)
      )

    assert {:ok, cast_ctx} = Runner.run(ScreenplayImport.definition(include_prose: true), ctx)
    cast = cast_ctx.artifacts.assemble_cast.data

    standalone =
      Context.new(source: source, opts: [screenplay: screenplay])
      |> Context.put_artifact(Artifact.new(:assemble_cast, "cast_v1", cast))

    assert {:ok, generated} = Identity.generate_pairs(standalone, %{}, %{})
    [pack] = Identity.packs(standalone, %{generate_pairs: generated})
    {state, questions} = Identity.to_pack(pack, standalone)
    assert {:ok, request} = ObserveBridge.build_request(pack.id, state, standalone, pack)
    assert request.target.screenplay_id == screenplay.id
    assert request.target.revision_id == screenplay.revision.id
    assert length(request.evidence) == 2

    assert Enum.map(request.evidence, & &1.target.span) == [
             %{"byte_start" => 0, "byte_end" => 4},
             %{"byte_start" => 9, "byte_end" => 13}
           ]

    assert Enum.all?(request.evidence, fn e ->
             e.screenplay_id == screenplay.id and e.revision_id == screenplay.revision.id and
               e.excerpt == "NOVA"
           end)

    provider =
      Sandbox.new!(%{
        pack.id => %{
          "same_person" => 0.99,
          "relationship" => %{
            "choice" => "same_person",
            "confidence" => 0.99,
            "probabilities" => %{
              "same_person" => 0.99,
              "distinct_people" => 0.01,
              "temporal_version" => 0.0,
              "family_relative" => 0.0,
              "ambiguous" => 0.0
            }
          }
        }
      })

    assert {:ok, ^pack, response} =
             ObserveBridge.evaluate_pack(provider, pack, state, questions, standalone)

    assert response.answers["same_person"].noul == 0.99

    assert {:error, ^pack, :missing_source_binding} =
             ObserveBridge.evaluate_pack(provider, pack, state, questions, Context.new())

    [first, second] = pack.evidence_candidates

    invalid = %{
      pack
      | evidence_candidates: [
          %{first | evidence: %{first.evidence | element_id: "missing"}},
          second
        ]
    }

    assert {:error, ^invalid, %Error{class: :invalid_target}} =
             ObserveBridge.evaluate_pack(provider, invalid, state, questions, standalone)
  end

  test "shared Observe bridge preserves real printed candidate element binding" do
    source = "INT. ROOM - DAY\r\n\r\nOn the table:\r\n  INSERT: TOKEN\r\n"
    screenplay = Fount.Screenplay.from_document(Fount.parse!(source))
    ctx = Context.new(source: source, opts: [screenplay: screenplay])
    assert {:ok, extracted} = PrintedText.extract_non_characters(ctx, %{}, %{})
    [pack] = PrintedText.packs(ctx, %{extract_non_characters: extracted})
    {state, _questions} = PrintedText.to_pack(pack, ctx)
    assert {:ok, request} = ObserveBridge.build_request(pack.id, state, ctx, pack)
    assert [ref] = request.evidence
    assert ref.target.id == pack.candidate.element_id
    assert ref.excerpt == "INSERT: TOKEN"
  end

  defp character(id),
    do: %{
      entity_id: id,
      display_name: "TECH",
      occurrence_count: 1,
      occurrence_ids: ["occ:" <> id],
      evidence: %{}
    }

  defp identity_result(chars, probability, relation) do
    ctx =
      Context.new(services: services(probability, relation))
      |> Context.put_artifact(
        Artifact.new(:assemble_cast, "cast_v1", %{characters: chars, occurrences: []})
      )

    assert {:ok, final} = Runner.run(Identity.definition(), ctx)
    final.artifacts.assemble_identities.data
  end

  # Only external answers are supplied; extraction, gating, assembly and validation run unchanged.
  defp services(probability, relation) do
    %{
      system_one: fn state, _ ->
        if Map.has_key?(state, :candidates) do
          {:ok,
           %{
             candidate_decisions:
               Map.new(state.candidates, fn c ->
                 role = if Map.get(c, :kind) == :prose, do: :mentioned, else: :speech

                 {c.id,
                  %{
                    "role" => %{choice: role, confidence: 0.99, probabilities: %{role => 0.99}},
                    "physical" => %{noul: if(role == :mentioned, do: 0.01, else: 0.99)},
                    "delivery" => %{
                      choice: :direct,
                      confidence: 0.99,
                      probabilities: %{direct: 0.99}
                    }
                  }}
               end)
           }}
        else
          answer(probability, relation)
        end
      end
    }
  end

  defp answer(probability, relation),
    do:
      {:ok,
       %{
         answers: %{
           "same_person" => %{noul: probability},
           "relationship" => %{
             choice: relation,
             confidence: 0.99,
             probabilities: %{relation => 0.99}
           }
         }
       }}
end

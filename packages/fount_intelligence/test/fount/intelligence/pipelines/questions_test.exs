defmodule Fount.Intelligence.Pipelines.QuestionsTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipelines.Cast, as: CastPipeline
  alias Fount.Intelligence.Pipelines.Identity, as: IdentityPipeline
  alias Fount.Intelligence.Pipelines.Questions.{Cast, Identity, PrintedText}
  alias Fount.Observe.Question

  describe "Questions.Cast" do
    test "prepared question definitions pass strict validation" do
      questions = Cast.questions()
      assert {:ok, pairs} = Question.validate_many(questions)
      assert is_list(pairs)
    end

    test "role question contains decoupled roles including speech, presence, mentioned, non_person, ambiguous" do
      questions = Cast.questions()
      {_key, role_q} = Enum.find(questions, fn {k, _} -> k == "role" end)

      labels = Question.domain(role_q)
      assert "speech" in labels
      assert "presence" in labels
      assert "mentioned" in labels
      assert "non_person" in labels
      assert "ambiguous" in labels
    end

    test "presence question decouples physical location from dialogue delivery mode" do
      questions = Cast.questions()
      {_key, presence_q} = Enum.find(questions, fn {k, _} -> k == "presence" end)

      labels = Question.domain(presence_q)
      assert "present" in labels
      assert "absent" in labels
      assert "unknown" in labels
    end

    test "delivery question includes direct, off_screen, voice_over, filtered, and unknown" do
      questions = Cast.questions()
      {_key, delivery_q} = Enum.find(questions, fn {k, _} -> k == "delivery" end)

      labels = Question.domain(delivery_q)
      assert "direct" in labels
      assert "off_screen" in labels
      assert "voice_over" in labels
      assert "filtered" in labels
      assert "unknown" in labels
    end

    test "candidate_questions binds to candidate and generates role, presence, and delivery" do
      cand = %{id: "cand_42", text: "OFFICER K", kind: :cue, ext: "(O.S.)"}
      qs = Cast.candidate_questions(cand)

      keys = Enum.map(qs, &elem(&1, 0))
      assert "role" in keys
      assert "presence" in keys
      assert "physical" in keys
      assert "delivery" in keys

      assert {:ok, _} = Question.validate_many(qs)
    end

    test "pack_questions prefixes all question keys strictly with candidate ID" do
      candidates = [
        %{id: "cand_1", text: "SARAH", kind: :cue, ext: ""},
        %{id: "cand_2", text: "DETECTIVE", kind: :prose, ext: ""}
      ]

      pack_qs = Cast.pack_questions(candidates)
      keys = Enum.map(pack_qs, &elem(&1, 0))

      assert "cand_1__role" in keys
      assert "cand_1__presence" in keys
      assert "cand_1__physical" in keys
      assert "cand_1__delivery" in keys

      assert "cand_2__role" in keys
      assert "cand_2__presence" in keys
      assert "cand_2__physical" in keys
      assert "cand_2__delivery" in keys

      assert {:ok, _} = Question.validate_many(pack_qs)
    end

    test "pack_questions raises on missing candidate ID" do
      assert_raise ArgumentError, ~r/Missing candidate ID/, fn ->
        Cast.pack_questions([%{text: "NO_ID"}])
      end
    end

    test "deterministic fingerprint is non-empty binary" do
      fp = Cast.fingerprint()
      assert is_binary(fp)
      assert String.length(fp) == 64
    end

    test "accepted O.S. presence evaluates to true without syntactic override" do
      candidate = %{id: "c_os", text: "GUARD", kind: :cue, ext: "(O.S.)"}

      decisions = %{
        "role" => %{outcome: :act, answer: %{choice: "speech"}},
        "presence" => %{outcome: :act, answer: %{choice: "present"}},
        "delivery" => %{outcome: :act, answer: %{choice: "off_screen"}}
      }

      assert CastPipeline.candidate_presence(decisions, candidate.ext, nil) == true
      assert CastPipeline.candidate_delivery(decisions, candidate.ext, nil, true) == :off_screen
    end

    test "unknown presence decision preserves nil/unknown without forcing false" do
      candidate = %{id: "c_unk", text: "SHADOW", kind: :cue, ext: ""}

      decisions = %{
        "role" => %{outcome: :act, answer: %{choice: "speech"}},
        "presence" => %{outcome: :act, answer: %{choice: "unknown"}},
        "delivery" => %{outcome: :act, answer: %{choice: "direct"}}
      }

      assert CastPipeline.candidate_presence(decisions, candidate.ext, nil) == nil
    end
  end

  describe "Questions.PrintedText" do
    test "module exists and prepared question definitions pass strict validation" do
      questions = PrintedText.questions()
      assert {:ok, pairs} = Question.validate_many(questions)
      assert is_list(pairs)
    end

    test "category question criteria includes printed_document, screen_text, prop, organization, action_description, ambiguous" do
      questions = PrintedText.questions()
      {_key, category_q} = Enum.find(questions, fn {k, _} -> k == "category" end)

      labels = Question.domain(category_q)
      assert "printed_document" in labels
      assert "screen_text" in labels
      assert "prop" in labels
      assert "organization" in labels
      assert "action_description" in labels
      assert "ambiguous" in labels
    end

    test "pack_questions prefixes all keys with candidate ID" do
      candidates = [
        %{id: "insert_1", text: "TITLE: PARIS 1940", kind: :action_insert},
        %{id: "insert_2", text: "ON COMPUTER SCREEN: ACCESS DENIED", kind: :screen_text}
      ]

      pack_qs = PrintedText.pack_questions(candidates)
      keys = Enum.map(pack_qs, &elem(&1, 0))

      assert "insert_1__category" in keys
      assert "insert_2__category" in keys
      assert {:ok, _} = Question.validate_many(pack_qs)
    end

    test "pack_questions raises on missing candidate ID" do
      assert_raise ArgumentError, ~r/Missing candidate ID/, fn ->
        PrintedText.pack_questions([%{text: "NO_ID"}])
      end
    end

    test "category_to_canonical_kind maps categories to canonical kinds or unassessed/excluded" do
      assert PrintedText.category_to_canonical_kind("printed_document") == {:ok, "document_text"}
      assert PrintedText.category_to_canonical_kind("screen_text") == {:ok, "document_text"}
      assert PrintedText.category_to_canonical_kind("prop") == {:ok, "prop"}
      assert PrintedText.category_to_canonical_kind("organization") == {:ok, "organization"}

      assert PrintedText.category_to_canonical_kind("action_description") ==
               {:excluded, :action_description}

      assert PrintedText.category_to_canonical_kind("ambiguous") ==
               {:unresolved, :ambiguous_printed_category}
    end

    test "category_to_presentation returns detailed presentation metadata" do
      assert {:ok, "document_text", %{category: :printed_document, presentation: :document}} =
               PrintedText.category_to_presentation("printed_document")

      assert {:ok, "document_text", %{category: :screen_text, presentation: :screen}} =
               PrintedText.category_to_presentation("screen_text")

      assert {:ok, "prop", %{category: :prop, presentation: :physical_prop}} =
               PrintedText.category_to_presentation("prop")
    end

    test "deterministic fingerprint is non-empty binary" do
      fp = PrintedText.fingerprint()
      assert is_binary(fp)
      assert String.length(fp) == 64
    end
  end

  describe "Questions.Identity" do
    test "relationship choices include same_person, distinct_people, temporal_version, ambiguous" do
      questions = Identity.questions()
      {_key, rel_q} = Enum.find(questions, fn {k, _} -> k == "relationship" end)

      labels = Question.domain(rel_q)
      assert "same_person" in labels
      assert "distinct_people" in labels
      assert "temporal_version" in labels
      assert "family_relative" in labels
      assert "ambiguous" in labels
    end

    test "pair_questions and pack_questions associate strictly with pair ID and reference provisional IDs" do
      pair = %{
        id: "pair_101",
        char_a: %{id: "prov_char_1", display_name: "EVAN", entity_id: "entity:char:1"},
        char_b: %{id: "prov_char_2", display_name: "YOUNG EVAN", entity_id: "entity:char:2"}
      }

      pair_qs = Identity.pair_questions(pair)
      assert is_list(pair_qs)
      assert {:ok, _} = Question.validate_many(pair_qs)

      pack_qs = Identity.pack_questions([pair])
      keys = Enum.map(pack_qs, &elem(&1, 0))
      assert "pair_101__same_person" in keys
      assert "pair_101__relationship" in keys
      assert {:ok, _} = Question.validate_many(pack_qs)
    end

    test "pair_questions raises on missing provisional entity ID" do
      assert_raise ArgumentError, ~r/Missing provisional entity ID/, fn ->
        Identity.pair_questions(%{
          id: "p_err",
          char_a: %{display_name: "EVAN"},
          char_b: %{display_name: "OTHER"}
        })
      end
    end

    test "contradictory affirmative same_person and distinct_people choices route to ambiguous" do
      pair = %{
        id: "p_conflict",
        char_a: %{entity_id: "e1", display_name: "A"},
        char_b: %{entity_id: "e2", display_name: "B"},
        co_occurring: false,
        relationship_hypothesis: :alias_candidate
      }

      decisions = %{
        "p_conflict" => %{
          "same_person" => %{outcome: :act, answer: %{noul: 0.95}},
          "relationship" => %{outcome: :act, answer: %{choice: "distinct_people"}}
        }
      }

      assert IdentityPipeline.resolve_pair_rel(pair, decisions) == :ambiguous
    end

    test "same-name constraint isolation: A1!=B cannot-link does not prevent A2=B merge" do
      char_a1 = %{entity_id: "entity:char:guard_1", display_name: "GUARD", occurrence_count: 5}
      char_a2 = %{entity_id: "entity:char:guard_2", display_name: "GUARD", occurrence_count: 3}
      char_b = %{entity_id: "entity:char:officer", display_name: "OFFICER", occurrence_count: 4}

      # Pair 1: GUARD #1 and OFFICER verified distinct
      # Pair 2: GUARD #2 and OFFICER verified identical
      identical_pairs = [
        %{char_a: char_a2, char_b: char_b, id: "pair_a2_b"}
      ]

      cannot_links =
        MapSet.new([
          # Only char_a1 and char_b cannot link
          IdentityPipeline.ordered_pair(char_a1.entity_id, char_b.entity_id)
        ])

      {clusters, conflicts} =
        IdentityPipeline.build_clusters([char_a1, char_a2, char_b], identical_pairs, cannot_links)

      assert conflicts == []
      # GUARD #2 and OFFICER merged into one cluster
      merged = Enum.find(clusters, fn c -> "entity:char:guard_2" in c.member_ids end)
      assert merged != nil
      assert "entity:char:officer" in merged.member_ids
      refute "entity:char:guard_1" in merged.member_ids
    end

    test "cannot-link contradiction between accepted same_person edges records conflict and marks coverage incomplete" do
      char_a = %{entity_id: "e:a", display_name: "A", occurrence_count: 1}
      char_b = %{entity_id: "e:b", display_name: "B", occurrence_count: 1}
      char_c = %{entity_id: "e:c", display_name: "C", occurrence_count: 1}

      # Accepted: A=B and B=C
      identical_pairs = [
        %{char_a: char_a, char_b: char_b, id: "pair_ab"},
        %{char_a: char_b, char_b: char_c, id: "pair_bc"}
      ]

      # Accepted: A!=C (cannot-link)
      cannot_links = MapSet.new([IdentityPipeline.ordered_pair("e:a", "e:c")])

      {_clusters, conflicts} =
        IdentityPipeline.build_clusters([char_a, char_b, char_c], identical_pairs, cannot_links)

      assert length(conflicts) == 1
      assert hd(conflicts).reason == :cannot_link_contradiction
    end

    test "accepted temporal_version on ordinary proposal does not raise KeyError and remaps entity IDs" do
      char_a = %{entity_id: "e:evan", display_name: "EVAN", occurrence_count: 10}
      char_b = %{entity_id: "e:young", display_name: "YOUNG EVAN", occurrence_count: 2}

      # Ordinary pair without pre-computed base_name/version_name
      pair = %{
        id: "p_temp",
        char_a: char_a,
        char_b: char_b,
        co_occurring: false,
        relationship_hypothesis: :alias_candidate
      }

      decisions = %{
        "p_temp" => %{
          "same_person" => %{outcome: :act, answer: %{noul: 0.90}},
          "relationship" => %{outcome: :act, answer: %{choice: "temporal_version"}}
        }
      }

      inputs = %{
        generate_pairs: %{
          characters: [char_a, char_b],
          occurrences: [],
          pairs: [pair],
          unassessed_pairs: [],
          co_occurrences: MapSet.new()
        },
        verify_pairs: %{decisions: decisions}
      }

      assert {:ok, result} = IdentityPipeline.assemble_identities(%{}, inputs, %{})
      assert length(result.temporal_version_links) == 1
      link = hd(result.temporal_version_links)
      assert link.entity_a == "e:evan"
      assert link.entity_b == "e:young"
      assert link.direction == :unresolved
      refute result.coverage.complete
    end

    test "deterministic fingerprint is non-empty binary" do
      fp = Identity.fingerprint()
      assert is_binary(fp)
      assert String.length(fp) == 64
    end
  end
end

defmodule Fount.Intelligence.Pipelines.QuestionsTest do
  use ExUnit.Case, async: true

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
      {_key, presence_q} = Enum.find(questions, fn {k, _} -> k in ["presence", "physical"] end)

      # Presence must have explicit domain representing present, absent, or unknown
      labels = Question.domain(presence_q)
      assert "present" in labels or "true" in labels
      assert "absent" in labels or "false" in labels
      assert "unknown" in labels or presence_q.kind == :noul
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
      assert "presence" in keys or "physical" in keys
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
      assert "cand_1__presence" in keys or "cand_1__physical" in keys
      assert "cand_1__delivery" in keys

      assert "cand_2__role" in keys
      assert "cand_2__presence" in keys or "cand_2__physical" in keys
      assert "cand_2__delivery" in keys

      assert {:ok, _} = Question.validate_many(pack_qs)
    end

    test "deterministic fingerprint is non-empty binary" do
      fp = Cast.fingerprint()
      assert is_binary(fp)
      assert String.length(fp) == 64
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
      assert "same_person" in labels or "identical" in labels
      assert "distinct_people" in labels or "distinct_different" in labels
      assert "temporal_version" in labels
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

    test "deterministic fingerprint is non-empty binary" do
      fp = Identity.fingerprint()
      assert is_binary(fp)
      assert String.length(fp) == 64
    end
  end
end

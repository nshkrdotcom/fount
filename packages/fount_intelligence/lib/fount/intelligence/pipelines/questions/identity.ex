defmodule Fount.Intelligence.Pipelines.Questions.Identity do
  @moduledoc """
  Pre-compiled System One questions for character identity, alias, and relationship verification.
  Addresses provisional character entity IDs and scene contexts.
  """

  alias Fount.Observe.Question
  alias Fount.Writing.CanonicalJSON

  @doc "Builds the compiled question set for character identity verification."
  def prepared do
    questions()
  end

  @doc "Returns the question definitions."
  def questions do
    [
      {"same_person",
       Question.noul(
         "Do these two character designations refer to the exact same dramatic person/individual? Equal labels do not prove identity; shared scene context does not prove distinctness. Decide from the supplied occurrence evidence."
       )},
      {"relationship",
       Question.choice(
         "What is the identity relationship between these two character designations?",
         [
           {"same_person",
            "The exact same character referred to by full name, nickname, or abbreviation."},
           {"distinct_people",
            "Completely separate, distinct characters or different members of a generic group."},
           {"temporal_version",
            "The same character portrayed at a different age or point in time (a younger and an older portrayal)."},
           {"family_relative",
            "Relatives or family members sharing a surname or household (shared surnames alone do not establish kinship)."},
           {"ambiguous", "Context is insufficient or contradictory to determine relationship."}
         ]
       )}
    ]
  end

  @doc "Returns pair-specific questions for a proposed candidate pair."
  def pair_questions(pair) when is_map(pair) do
    [
      {"same_person", same_person_question(pair)},
      {"relationship", relationship_question(pair)}
    ]
  end

  @doc "Builds same_person question for a pair."
  def same_person_question(pair) when is_map(pair) do
    name_a = pair_char_name(pair, :char_a, "A")
    name_b = pair_char_name(pair, :char_b, "B")
    id_a = pair_char_id(pair, :char_a)
    id_b = pair_char_id(pair, :char_b)

    prompt =
      "Do provisional entity [#{id_a}] '#{name_a}' and provisional entity [#{id_b}] '#{name_b}' refer to the exact same dramatic person/individual? Equal labels do not prove identity; shared scene context does not prove distinctness. Decide from the supplied occurrence evidence."

    Question.noul(prompt)
  end

  @doc "Builds relationship question for a pair."
  def relationship_question(pair) when is_map(pair) do
    name_a = pair_char_name(pair, :char_a, "A")
    name_b = pair_char_name(pair, :char_b, "B")
    id_a = pair_char_id(pair, :char_a)
    id_b = pair_char_id(pair, :char_b)

    prompt =
      "What is the identity relationship between provisional entity [#{id_a}] '#{name_a}' and provisional entity [#{id_b}] '#{name_b}'?"

    Question.choice(prompt, [
      {"same_person",
       "The exact same character referred to by full name, nickname, or abbreviation."},
      {"distinct_people",
       "Completely separate, distinct characters or different members of a generic group."},
      {"temporal_version",
       "The same character portrayed at a different age or point in time (a younger and an older portrayal)."},
      {"family_relative",
       "Relatives or family members sharing a surname or household (shared surnames alone do not establish kinship)."},
      {"ambiguous", "Context is insufficient or contradictory to determine relationship."}
    ])
  end

  @doc "Builds pack questions mapped strictly by pair ID prefix (e.g. pair_123__same_person)."
  def pack_questions(pairs) when is_list(pairs) do
    Enum.flat_map(pairs, fn p ->
      pair_id = to_string(p.id)

      [
        {"#{pair_id}__same_person", same_person_question(p)},
        {"#{pair_id}__relationship", relationship_question(p)}
      ]
    end)
  end

  defp pair_char_name(pair, key, fallback) do
    char = Map.get(pair, key) || %{}
    Map.get(char, :display_name) || Map.get(char, "display_name") || fallback
  end

  defp pair_char_id(pair, key) do
    char = Map.get(pair, key) || %{}

    id =
      Map.get(char, :entity_id) || Map.get(char, "entity_id") || Map.get(char, :id) ||
        Map.get(char, "id")

    if is_binary(id) and id != "" do
      id
    else
      raise ArgumentError,
            "Missing provisional entity ID for #{inspect(key)} in #{inspect(pair)}"
    end
  end

  @doc "Returns the static fingerprint of the identity question suite."
  def fingerprint do
    questions()
    |> Map.new(fn {key, q} -> {to_string(key), Question.specification(q)} end)
    |> CanonicalJSON.hash()
  end
end

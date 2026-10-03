defmodule Fount.Intelligence.Pipelines.Questions.Identity do
  @moduledoc """
  Pre-compiled System One questions for character identity, alias, and relationship verification.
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
         "Do these two character designations refer to the exact same dramatic person/individual?"
       )},
      {"relationship",
       Question.choice(
         "What is the identity relationship between these two character designations?",
         [
           {"identical",
            "The exact same character referred to by full name, nickname, or abbreviation."},
           {"temporal_version",
            "The same character portrayed at a different age or point in time (e.g. Young Evan vs Evan)."},
           {"family_relative",
            "Relatives or family members sharing a surname or household (e.g. Evan Ward vs Dr. Ward)."},
           {"distinct_different",
            "Completely separate, distinct characters or different members of a generic group."},
           {"ambiguous", "Context is insufficient or contradictory to determine relationship."}
         ]
       )}
    ]
  end

  @doc "Returns the static fingerprint of the identity question suite."
  def fingerprint do
    questions()
    |> Enum.map(fn {key, q} -> {key, Question.specification(q)} end)
    |> CanonicalJSON.hash()
  end
end

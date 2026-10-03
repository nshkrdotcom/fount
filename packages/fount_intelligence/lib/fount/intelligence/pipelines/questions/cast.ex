defmodule Fount.Intelligence.Pipelines.Questions.Cast do
  @moduledoc """
  Pre-compiled System One questions for cast classification.
  """

  alias Fount.Observe.Question
  alias Fount.Writing.CanonicalJSON

  @doc "Builds the compiled question set for cue role classification."
  def prepared do
    questions()
  end

  @doc "Returns the question definitions."
  def questions do
    [
      {"role",
       Question.choice(
         "Classify the dramatic function of this screenplay candidate element in its immediate scene context.",
         [
           {"speech", "A character delivering spoken dialogue."},
           {"printed",
            "On-screen printed text: sign, insert, letter, title card, or screen display."},
           {"direction", "Technical instruction, camera direction, sound cue, or transition."},
           {"ambiguous", "Context is insufficient or contradictory to determine role."}
         ]
       )},
      {"physical",
       Question.noul(
         "Is the named entity physically present in the physical scene location (not a voice-over, off-screen telephone voice, or mental memory)?"
       )},
      {"delivery",
       Question.choice(
         "What is the dialogue delivery mode?",
         [
           {"direct", "Spoken directly aloud within the scene."},
           {"off_screen", "Spoken off-screen by someone nearby (O.S.)."},
           {"voice_over", "Spoken as voice-over or narration (V.O.)."},
           {"filtered", "Transmitted via telephone, radio, or electronic speaker filter."}
         ]
       )}
    ]
  end

  @doc "Returns the static fingerprint of the question suite."
  def fingerprint do
    questions()
    |> Enum.map(fn {key, q} -> {key, Question.specification(q)} end)
    |> CanonicalJSON.hash()
  end
end

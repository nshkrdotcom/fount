defmodule Fount.Intelligence.Pipelines.Questions.Cast do
  @moduledoc """
  Pre-compiled System One questions for cast classification.
  """

  @doc "Builds the compiled and fingerprinted Prepared question set for cue role classification."
  def prepared do
    SystemOneSDK.prepare!([
      {"role",
       SystemOneSDK.choice(
         "Classify the dramatic function of this screenplay candidate element in its immediate scene context.",
         [
           {"speech", "A character delivering spoken dialogue."},
           {"printed", "On-screen printed text: sign, insert, letter, title card, or screen display."},
           {"direction", "Technical instruction, camera direction, sound cue, or transition."},
           {"ambiguous", "Context is insufficient or contradictory to determine role."}
         ]
       )},
      {"physical",
       SystemOneSDK.noul(
         "Is the named entity physically present in the physical scene location (not a voice-over, off-screen telephone voice, or mental memory)?"
       )},
      {"delivery",
       SystemOneSDK.choice(
         "What is the dialogue delivery mode?",
         [
           {"direct", "Spoken directly aloud within the scene."},
           {"off_screen", "Spoken off-screen by someone nearby (O.S.)."},
           {"voice_over", "Spoken as voice-over or narration (V.O.)."},
           {"filtered", "Transmitted via telephone, radio, or electronic speaker filter."}
         ]
       )}
    ])
  end

  @doc "Returns the static fingerprint of the prepared question suite."
  def fingerprint do
    SystemOneSDK.Prepared.fingerprint(prepared())
  end
end

defmodule Fount.Intelligence.Pipelines.Questions.Cast do
  @moduledoc """
  Pre-compiled System One questions for cast classification.
  Decouples role, physical presence, and dialogue delivery mode.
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
           {"presence",
            "The entire candidate names a person or role physically present in action; never printed text or a sentence fragment containing a person and a verb."},
           {"mentioned",
            "The entire candidate names a person or role referred to without physical presence; never a partial sentence."},
           {"non_person",
            "An object, vehicle, place, organization, or fragment of ordinary action; not a person and not printed text."},
           {"ambiguous", "Context is insufficient or contradictory to determine role."}
         ]
       )},
      {"presence",
       Question.choice(
         "Is the named entity physically present in the immediate scene setting/location (in the room or physical space of action, regardless of whether speaking on-camera or off-camera)?",
         [
           {"present",
            "The character is physically situated in the immediate scene room/location."},
           {"absent",
            "The character is absent from the immediate scene location (e.g. remote phone/radio voice, external voice-over narrator, memory)."},
           {"unknown", "Scene context is insufficient to determine physical presence."}
         ]
       )},
      {"delivery",
       Question.choice(
         "What is the dialogue delivery mode?",
         [
           {"direct", "Spoken directly aloud within the scene."},
           {"off_screen", "Spoken off-screen by someone nearby (O.S.)."},
           {"voice_over", "Spoken as voice-over or narration (V.O.)."},
           {"filtered", "Transmitted via telephone, radio, or electronic speaker filter."},
           {"unknown",
            "Dialogue delivery mode is unknown, ambiguous, or candidate is not speaking dialogue."}
         ]
       )}
    ]
  end

  @doc "Returns candidate-specific questions for a candidate cue."
  def candidate_questions(candidate) do
    [
      {"role", role_question(candidate)},
      {"presence", presence_question(candidate)},
      {"physical", physical_question(candidate)},
      {"delivery", delivery_question(candidate)}
    ]
  end

  @doc "Builds role question for candidate."
  def role_question(candidate) do
    text = candidate_text(candidate)
    ext = candidate_extension(candidate)

    prompt =
      "Classify candidate '#{text}' #{ext} in its immediate source context. " <>
        candidate_basis(candidate)

    Question.choice(prompt, [
      {"speech", "A character delivering spoken dialogue."},
      {"printed", "On-screen printed text: sign, insert, letter, title card, or screen display."},
      {"direction", "Technical instruction, camera direction, sound cue, or transition."},
      {"presence",
       "The entire candidate names a person or role physically present in action; never printed text or a sentence fragment containing a person and a verb."},
      {"mentioned",
       "The entire candidate names a person or role referred to without physical presence; never a partial sentence."},
      {"non_person",
       "An object, vehicle, place, organization, or fragment of ordinary action; not a person and not printed text."},
      {"ambiguous", "Context is insufficient or contradictory to determine role."}
    ])
  end

  @doc "Builds physical presence choice question for candidate."
  def presence_question(candidate) do
    text = candidate_text(candidate)

    prompt =
      "Is '#{text}' physically present in the immediate scene setting/location (in the room or physical space of action, regardless of whether speaking on-camera or off-camera)?"

    Question.choice(prompt, [
      {"present", "The character is physically situated in the immediate scene room/location."},
      {"absent",
       "The character is absent from the immediate scene location (e.g. remote phone/radio voice, external voice-over narrator, memory)."},
      {"unknown", "Scene context is insufficient to determine physical presence."}
    ])
  end

  @doc "Builds backward-compatible physical question (noul) for candidate."
  def physical_question(candidate) do
    text = candidate_text(candidate)

    prompt =
      "Is '#{text}' physically present in the immediate scene location (in the physical room or setting where action occurs, not a remote telephone/radio caller or voice-over narrator)?"

    Question.noul(prompt)
  end

  @doc "Builds delivery mode question for candidate."
  def delivery_question(candidate) do
    text = candidate_text(candidate)
    ext = candidate_extension(candidate)
    prompt = "What is the dialogue delivery mode for '#{text}' #{ext}?"

    Question.choice(prompt, [
      {"direct", "Spoken directly aloud within the scene."},
      {"off_screen", "Spoken off-screen by someone nearby (O.S.)."},
      {"voice_over", "Spoken as voice-over or narration (V.O.)."},
      {"filtered", "Transmitted via telephone, radio, or electronic speaker filter."},
      {"unknown",
       "Dialogue delivery mode is unknown, ambiguous, or candidate is not speaking dialogue."}
    ])
  end

  @doc "Builds pack questions mapped strictly by candidate ID prefix (e.g. c_123__role)."
  def pack_questions(candidates) when is_list(candidates) do
    Enum.flat_map(candidates, fn c ->
      id = candidate_id(c)

      [
        {"#{id}__role", role_question(c)},
        {"#{id}__presence", presence_question(c)},
        {"#{id}__physical", physical_question(c)},
        {"#{id}__delivery", delivery_question(c)}
      ]
    end)
  end

  defp candidate_id(%{id: id}) when not is_nil(id) and id != "", do: to_string(id)
  defp candidate_id(%{"id" => id}) when not is_nil(id) and id != "", do: to_string(id)
  defp candidate_id(c), do: raise(ArgumentError, "Missing candidate ID: #{inspect(c)}")

  defp candidate_text(%{text: t}) when is_binary(t), do: t
  defp candidate_text(%{"text" => t}) when is_binary(t), do: t
  defp candidate_text(_), do: "CUE"

  defp candidate_basis(%{kind: :prose}),
    do:
      "This candidate is a name or phrase inside action prose, not a dialogue cue. " <>
        "Use surrounding source context to distinguish printed words, physical presence, and a person merely mentioned. Text being typed, read from a document, or shown on a screen is printed, including screenplay text within the story."

  defp candidate_basis(_),
    do:
      "This candidate is a literal character cue; use its following dialogue and adjacent action."

  defp candidate_extension(%{extension: e}) when is_binary(e) and e != "", do: e
  defp candidate_extension(%{ext: e}) when is_binary(e) and e != "", do: e
  defp candidate_extension(%{"ext" => e}) when is_binary(e) and e != "", do: e
  defp candidate_extension(_), do: ""

  @doc "Returns the static fingerprint of the question suite."
  def fingerprint do
    questions()
    |> Map.new(fn {key, q} -> {to_string(key), Question.specification(q)} end)
    |> CanonicalJSON.hash()
  end
end

defmodule Fount.Intelligence.Pipelines.Questions.PrintedText do
  @moduledoc """
  Pre-compiled System One questions for printed text, documents, props,
  and organizational entities.
  """

  alias Fount.Observe.Question
  alias Fount.Writing.CanonicalJSON

  @doc "Builds the compiled question set for printed text classification."
  def prepared do
    questions()
  end

  @doc "Returns the question definitions."
  def questions do
    [
      {"category",
       Question.choice(
         "Classify this printed text, screen display, insert, or candidate in its immediate scene context.",
         [
           {"printed_document",
            "A physical document, letter, file, paper, manuscript, sign, or printed title card."},
           {"screen_text",
            "Text displayed on an electronic screen, computer monitor, phone display, television, or digital interface."},
           {"prop",
            "A physical object or prop in the scene that is not primarily text (e.g. a vehicle, weapon, furniture)."},
           {"organization",
            "A named company, agency, institution, or collective body mentioned in text."},
           {"action_description",
            "Ordinary scene action or narrative description, not an on-screen document or title card."},
           {"ambiguous", "Context is insufficient or contradictory to determine category."}
         ]
       )}
    ]
  end

  @doc "Returns candidate-specific questions for a candidate."
  def candidate_questions(candidate) do
    [
      {"category", category_question(candidate)}
    ]
  end

  @doc "Builds category question for a candidate."
  def category_question(candidate) do
    text = candidate_text(candidate)
    scene_ctx = Map.get(candidate, :scene_context) || Map.get(candidate, "scene_context")

    prompt =
      if is_binary(scene_ctx) and scene_ctx != "" do
        "Classify candidate '#{text}' in its immediate scene context (#{scene_ctx}). Distinguish physical documents, screen displays, physical props, and organizations from ordinary action description."
      else
        "Classify candidate '#{text}' in its immediate scene context. Distinguish physical documents, screen displays, physical props, and organizations from ordinary action description."
      end

    Question.choice(prompt, [
      {"printed_document",
       "A physical document, letter, file, paper, manuscript, sign, or printed title card."},
      {"screen_text",
       "Text displayed on an electronic screen, computer monitor, phone display, television, or digital interface."},
      {"prop",
       "A physical object or prop in the scene that is not primarily text (e.g. a vehicle, weapon, furniture)."},
      {"organization",
       "A named company, agency, institution, or collective body mentioned in text."},
      {"action_description",
       "Ordinary scene action or narrative description, not an on-screen document or title card."},
      {"ambiguous", "Context is insufficient or contradictory to determine category."}
    ])
  end

  @doc "Builds pack questions mapped strictly by candidate ID prefix (e.g. cand_123__category)."
  def pack_questions(candidates) when is_list(candidates) do
    Enum.map(candidates, fn c ->
      id = candidate_id(c)
      {"#{id}__category", category_question(c)}
    end)
  end

  @doc "Maps a category decision to its canonical entity kind or status."
  @spec category_to_canonical_kind(String.t() | atom()) ::
          {:ok, String.t()} | {:excluded, atom()} | {:unresolved, atom()}
  def category_to_canonical_kind(category) do
    case normalize_category(category) do
      "printed_document" -> {:ok, "document_text"}
      "screen_text" -> {:ok, "document_text"}
      "prop" -> {:ok, "prop"}
      "organization" -> {:ok, "organization"}
      "action_description" -> {:excluded, :action_description}
      "ambiguous" -> {:unresolved, :ambiguous_printed_category}
      _ -> {:unresolved, :unknown_category}
    end
  end

  @doc "Maps a category decision to canonical kind and detailed presentation metadata."
  @spec category_to_presentation(String.t() | atom()) ::
          {:ok, String.t(), map()} | {:excluded, atom()} | {:unresolved, atom()}
  def category_to_presentation(category) do
    case normalize_category(category) do
      "printed_document" ->
        {:ok, "document_text", %{category: :printed_document, presentation: :document}}

      "screen_text" ->
        {:ok, "document_text", %{category: :screen_text, presentation: :screen}}

      "prop" ->
        {:ok, "prop", %{category: :prop, presentation: :physical_prop}}

      "organization" ->
        {:ok, "organization", %{category: :organization, presentation: :collective_body}}

      "action_description" ->
        {:excluded, :action_description}

      "ambiguous" ->
        {:unresolved, :ambiguous_printed_category}

      _ ->
        {:unresolved, :unknown_category}
    end
  end

  defp normalize_category(c) when is_atom(c), do: Atom.to_string(c)
  defp normalize_category(c) when is_binary(c), do: String.downcase(String.trim(c))
  defp normalize_category(_), do: "ambiguous"

  defp candidate_id(%{id: id}) when not is_nil(id) and id != "", do: to_string(id)
  defp candidate_id(%{"id" => id}) when not is_nil(id) and id != "", do: to_string(id)
  defp candidate_id(c), do: raise(ArgumentError, "Missing candidate ID: #{inspect(c)}")

  defp candidate_text(%{text: t}) when is_binary(t), do: t
  defp candidate_text(%{"text" => t}) when is_binary(t), do: t
  defp candidate_text(%{clean_text: t}) when is_binary(t), do: t
  defp candidate_text(%{"clean_text" => t}) when is_binary(t), do: t
  defp candidate_text(_), do: "ITEM"

  @doc "Returns the static fingerprint of the printed text question suite."
  def fingerprint do
    questions()
    |> Map.new(fn {key, q} -> {to_string(key), Question.specification(q)} end)
    |> CanonicalJSON.hash()
  end
end

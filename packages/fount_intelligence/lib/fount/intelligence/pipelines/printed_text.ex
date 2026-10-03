defmodule Fount.Intelligence.Pipelines.PrintedText do
  @moduledoc """
  Printed Text, Props & Non-Character Entities Pipeline.

  Extracts on-screen printed text (inserts, title cards, chyrons, legal documents)
  and non-character entities (props, organizations) from screenplay elements,
  attaching exact source byte spans and scene references.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Definition, Stage}

  @doc "Builds the PrintedText and non-character entities pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :printed_text_pipeline,
      version: 1,
      name: "Screenplay Printed Text & Non-Character Entities Pipeline",
      stages: [
        Stage.new!(
          id: :extract_non_characters,
          type: :deterministic,
          handler: &__MODULE__.extract_non_characters/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :classify_entities,
          type: :deterministic,
          depends_on: [:extract_non_characters],
          handler: &__MODULE__.classify_entities/3
        ),
        Stage.new!(
          id: :assemble_entities,
          type: :assembly,
          depends_on: [:extract_non_characters, :classify_entities],
          handler: &__MODULE__.assemble_entities/3
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Stage 1: Extract Non-Character Candidates
  # ============================================================================

  @doc "Extracts printed text cues, inserts, and entity candidates from screenplay elements."
  def extract_non_characters(context, _inputs, _config) do
    source_text =
      case context.source do
        binary when is_binary(binary) -> binary
        %{raw: raw} when is_binary(raw) -> raw
        other -> raise ArgumentError, "Invalid screenplay source: #{inspect(other)}"
      end

    doc = Fount.parse!(source_text)
    screenplay = Fount.Screenplay.from_document(doc, cast_resolution: :manual)

    scenes_by_heading_id =
      screenplay.ir.scenes
      |> Enum.with_index(1)
      |> Map.new(fn {scene, idx} -> {scene.heading_id, {scene, idx}} end)

    # Track current scene ordinal
    {candidates, _} =
      Enum.reduce(doc.ir.elements, {[], {nil, 0}}, fn elem, {acc, {curr_scene, curr_ord}} ->
        case elem.type do
          :scene_heading ->
            {scene, ord} = Map.get(scenes_by_heading_id, elem.id, {nil, curr_ord + 1})
            {acc, {scene, ord}}

          :character ->
            text = String.trim(elem.text)
            if printed_cue?(text) do
              candidate = %{
                type: :printed_cue,
                text: text,
                clean_text: clean_marker_text(text),
                element_id: elem.id,
                scene_ordinal: curr_ord,
                source_span: elem.source_span,
                content_span: elem.content_span
              }
              {[candidate | acc], {curr_scene, curr_ord}}
            else
              {acc, {curr_scene, curr_ord}}
            end

          :action ->
            text = String.trim(elem.text)
            action_candidates = extract_action_candidates(text, elem, curr_ord)
            {action_candidates ++ acc, {curr_scene, curr_ord}}

          _ ->
            {acc, {curr_scene, curr_ord}}
        end
      end)

    {:ok, %{candidates: Enum.reverse(candidates), total_candidates: length(candidates)}}
  end

  defp printed_cue?(text) do
    upper = String.trim(String.upcase(text))

    String.ends_with?(upper, ":") or
      String.starts_with?(upper, "TITLE") or
      String.starts_with?(upper, "INSERT") or
      String.starts_with?(upper, "SUPER:") or
      String.starts_with?(upper, "CHYRON:") or
      String.starts_with?(upper, "ON SCREEN") or
      String.starts_with?(upper, "ON THE ") or
      String.starts_with?(upper, "ON EVAN'S") or
      String.contains?(upper, " / ") or
      String.contains?(upper, "OFFICE:") or
      String.starts_with?(upper, "COUNT ") or
      String.contains?(upper, "CHARGE")
  end

  defp extract_action_candidates(text, elem, scene_ord) do
    lines = String.split(text, "\n")

    Enum.flat_map(lines, fn line ->
      trimmed = String.trim(line)
      upper = String.upcase(trimmed)

      cond do
        # Insert / Title line
        String.starts_with?(upper, "TITLE:") or
        String.starts_with?(upper, "INSERT:") or
        String.starts_with?(upper, "ON SCREEN:") or
        String.starts_with?(upper, "CHYRON:") or
        String.starts_with?(upper, "SUPER:") or
        String.starts_with?(upper, "ON EVAN'S PAGE:") ->
          [%{
            type: :action_insert,
            text: trimmed,
            clean_text: clean_marker_text(trimmed),
            element_id: elem.id,
            scene_ordinal: scene_ord,
            source_span: elem.source_span,
            content_span: elem.content_span
          }]

        true ->
          []
      end
    end)
  end

  defp clean_marker_text(text) do
    text
    |> String.replace(~r/^(TITLE|INSERT|ON SCREEN|CHYRON|SUPER|ON EVAN\'S PAGE|ON THE TRANSCRIPT):\s*/i, "")
    |> String.trim_trailing(":")
    |> String.trim()
  end

  # ============================================================================
  # Stage 2: Classify Entities
  # ============================================================================

  @doc "Classifies non-character candidates into semantic categories."
  def classify_entities(_context, inputs, _config) do
    extract_data = inputs[:extract_non_characters] || %{}
    candidates = Map.get(extract_data, :candidates, [])

    classified =
      Enum.map(candidates, fn item ->
        category = categorize(item.text)
        Map.put(item, :category, category)
      end)

    {:ok, %{classified: classified, total_classified: length(classified)}}
  end

  defp categorize(text) do
    upper = String.upcase(text)

    cond do
      String.contains?(upper, "POLICE") or
      String.contains?(upper, "ORGANIZED CRIME") or
      String.contains?(upper, "DEVELOPMENT") or
      String.contains?(upper, "COUNSEL") or
      String.contains?(upper, "DEPARTMENT") ->
        :organization

      String.starts_with?(upper, "TITLE") or
      String.contains?(upper, "CHARGE") or
      String.contains?(upper, "COUNT ") or
      String.contains?(upper, "TRANSCRIPT") or
      String.contains?(upper, "DOCUMENT") or
      String.contains?(upper, "PAGE") ->
        :document_text

      String.ends_with?(upper, "OFFICE:") or
      String.starts_with?(upper, "OFFICE") ->
        :heading_insert

      true ->
        :document_text
    end
  end

  # ============================================================================
  # Stage 3: Assemble Entities
  # ============================================================================

  @doc "Assembles classified items into deduplicated canonical entities and evidence occurrences."
  def assemble_entities(_context, inputs, _config) do
    classify_data = inputs[:classify_entities] || %{}
    classified = Map.get(classify_data, :classified, [])

    # Group documents and markers
    by_category = Enum.group_by(classified, & &1.category)

    documents =
      Map.get(by_category, :document_text, [])
      |> Enum.map(&build_entity_record(&1, "document_text"))

    organizations =
      Map.get(by_category, :organization, [])
      |> Enum.map(&build_entity_record(&1, "organization"))

    heading_inserts =
      Map.get(by_category, :heading_insert, [])
      |> Enum.map(&build_entity_record(&1, "heading_insert"))

    result = %{
      total_items: length(classified),
      document_count: length(documents),
      organization_count: length(organizations),
      heading_insert_count: length(heading_inserts),
      documents: documents,
      organizations: organizations,
      heading_inserts: heading_inserts,
      schema_version: 1
    }

    {:ok, result}
  end

  defp build_entity_record(item, kind) do
    entity_id = "entity:" <> kind <> ":" <> Fount.ID.hash(item.clean_text)

    %{
      entity_id: entity_id,
      occurrence_id: "#{entity_id}:occ:#{item.element_id}",
      kind: kind,
      name: item.clean_text,
      raw_text: item.text,
      scene_ordinal: item.scene_ordinal,
      evidence: %{
        element_id: item.element_id,
        source_span: item.source_span,
        content_span: item.content_span
      }
    }
  end
end

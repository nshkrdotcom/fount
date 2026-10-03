defmodule Fount.Semantics.SourceInventory do
  @moduledoc """
  Provider-free source facts for one exact screenplay revision.

  Literal cues and headings are occurrences, not confirmed people or production
  locations. Canonical cast identity is reported separately so an imported cue
  can never become an identity merely because the parser recognized Fountain
  syntax.
  """

  alias Fount.ID
  alias Fount.Query
  alias Fount.SceneHeading
  alias Fount.Screenplay
  alias Fount.Source.Span

  @schema_version "source_inventory_v2"

  @spec build(Screenplay.t()) :: map()
  def build(%Screenplay{} = screenplay) do
    scenes = screenplay.ir.scenes |> Enum.with_index(1) |> Map.new(fn {scene, n} -> {scene.id, n} end)

    context = cue_context_index(screenplay)
    blocks = Map.new(Query.dialogue_blocks(screenplay), &{&1.cue_id, &1})

    cues =
      screenplay
      |> Query.elements(:character)
      |> Enum.map(&cue(screenplay, &1, scenes, context, blocks))

    headings =
      screenplay
      |> Query.elements(:scene_heading)
      |> Enum.map(&heading(screenplay, &1, scenes))

    %{
      schema_version: @schema_version,
      parser_version: "fountain_syntax_v1",
      inventory_policy_version: "source_inventory_policy_v2",
      screenplay_id: screenplay.id,
      revision_id: screenplay.revision.id,
      character_cues: cues,
      scene_headings: headings,
      canonical_cast: canonical_cast(screenplay),
      import_audit: import_audit(screenplay, cues),
      counts: %{
        literal_character_cues: length(cues),
        literal_scene_headings: length(headings),
        canonical_cast: map_size(screenplay.cast)
      }
    }
  end

  defp import_audit(screenplay, cues) do
    groups = Enum.frequencies_by(cues, & &1.literal)

    %{
      version: "import_audit_v1",
      parser_version: "fountain_syntax_v1",
      inventory_policy_version: "source_inventory_policy_v2",
      semantic_status: "not_assessed",
      semantic_confidence: "unknown",
      source_sha256: audit_source_hash(screenplay),
      visible_source_sha256: screenplay |> Screenplay.to_fountain() |> ID.hash(),
      span_basis: "visible_fountain_revision",
      source_format: if(screenplay.import, do: to_string(screenplay.import.format), else: "fountain"),
      cue_occurrences: length(cues),
      distinct_cue_spellings: map_size(groups),
      repeated_cue_groups: groups,
      suspected_document_cues: Enum.filter(cues, &suspected_document_cue?/1),
      decisions: Enum.map(Query.elements(screenplay), &parser_decision(&1, screenplay.import)),
      limitations: [
        "Fountain syntax recognition does not prove a person identity.",
        "Repeated spelling is a cue group, not evidence that occurrences are the same person.",
        "Raw-source semantic extraction and self-review are required to assess missed people and printed text."
      ]
    }
  end

  defp audit_source_hash(%{import: %{bytes: bytes, revision_id: imported}, revision: revision})
       when imported == nil or imported == revision.id,
       do: ID.hash(bytes)

  defp audit_source_hash(screenplay), do: screenplay.revision.content_hash

  defp suspected_document_cue?(cue) do
    not cue.forced and
      (String.ends_with?(cue.literal, ":") or String.length(cue.literal) > 40 or
         Regex.match?(~r/\b(?:WORK ORDER|CHARGE|NETWORK|AUTHORIZED|ADDRESS HISTORY)\b/u, cue.literal))
  end

  defp parser_decision(element, import) do
    %{
      element_id: element.id,
      type: to_string(element.type),
      source_span: plain_span(element.source_span),
      content_span: plain_span(element.content_span),
      rule: parser_rule(element, import),
      semantic_confidence: "unknown",
      fdx_paragraph: fdx_paragraph(element, import)
    }
  end

  defp parser_rule(_element, %{format: :fdx}), do: "fdx_decode_then_fountain_syntax"
  defp parser_rule(%{attrs: %{forced?: true}}, _import), do: "explicit_fountain_marker"

  defp parser_rule(%{type: :character}, _import),
    do: "uppercase_letters_after_blank_before_nonblank"

  defp parser_rule(_element, _import), do: "fountain_syntax"

  def schema_version, do: @schema_version

  defp cue(screenplay, element, scenes, context, blocks) do
    scene = Query.scene_for(screenplay, element.id)
    block = Map.get(blocks, element.id)

    %{
      local_id: "character:" <> element.id,
      kind: "character",
      syntactic_type: "character",
      syntactic_role: "speaker_candidate",
      occurrence_role: "unknown",
      element_id: element.id,
      dialogue_block_id: block && block.id,
      literal: element.text,
      raw: element.raw_text,
      extension: get_in(element.attrs || %{}, [:extension]),
      forced: Map.get(element.attrs || %{}, :forced?, false),
      dual: Map.get(element.attrs || %{}, :dual?, false),
      scene_id: scene && scene.id,
      scene_ordinal: scene && scenes[scene.id],
      source_span: plain_span(element.source_span),
      content_span: plain_span(element.content_span),
      context: Map.get(context, element.id, []),
      fdx_paragraph: fdx_paragraph(element, screenplay.import),
      evidence: evidence(element)
    }
  end

  defp fdx_paragraph(element, %{format: :fdx} = import) do
    paragraphs = get_in(import, [:metadata, "paragraph_provenance"]) || []
    start = element.content_span && element.content_span.byte_start
    Enum.find(paragraphs, fn row -> is_integer(start) and start >= row["byte_start"] and start < row["byte_end"] end)
  end

  defp fdx_paragraph(_element, _import), do: nil

  defp cue_context_index(screenplay) do
    elements = screenplay |> Query.elements() |> List.to_tuple()

    elements
    |> Tuple.to_list()
    |> Enum.with_index()
    |> Map.new(fn {element, index} ->
      adjacent =
        max(index - 2, 0)..min(index + 2, tuple_size(elements) - 1)
        |> Enum.map(&elem(elements, &1))
        |> Enum.reject(&(&1.id == element.id))
        |> Enum.map(fn adjacent ->
          %{element_id: adjacent.id, type: to_string(adjacent.type), source_span: plain_span(adjacent.source_span)}
        end)

      {element.id, adjacent}
    end)
  end

  defp heading(screenplay, element, scenes) do
    scene = Query.scene_for(screenplay, element.id)
    parts = SceneHeading.parse(element.text)

    %{
      local_id: "location:" <> element.id,
      kind: "location",
      occurrence_role: "location_heading",
      element_id: element.id,
      literal: element.text,
      raw: element.raw_text,
      scene_id: scene && scene.id,
      scene_ordinal: scene && scenes[scene.id],
      source_span: plain_span(element.source_span),
      content_span: plain_span(element.content_span),
      parts: parts,
      evidence: evidence(element)
    }
  end

  defp evidence(element) do
    %{
      element_id: element.id,
      quote: element.text,
      byte_start: element.content_span && element.content_span.byte_start,
      byte_end: element.content_span && element.content_span.byte_end
    }
  end

  defp canonical_cast(screenplay) do
    screenplay.cast
    |> Map.values()
    |> Enum.map(fn character ->
      mentions = Query.character_mentions(screenplay, character.id, include_candidates: true)
      imported = Enum.filter(mentions, &(&1.producer == "writer.import"))
      authored = Enum.filter(mentions, &(&1.producer == "writer"))

      origin =
        cond do
          authored != [] -> "author_confirmed"
          imported != [] and length(imported) == length(mentions) -> "legacy_literal"
          imported != [] -> "mixed_legacy"
          true -> "author_created"
        end

      %{
        core_character_id: character.id,
        display_name: character.display_name,
        aliases: Enum.map(character.aliases || [], &Map.take(&1, [:alias, :kind])),
        origin: origin,
        review_state: if(origin == "legacy_literal", do: "unreviewed", else: "confirmed"),
        cue_element_ids:
          mentions
          |> Enum.filter(&(&1.role == :speaker_cue and &1.status == :confirmed))
          |> Enum.map(& &1.element_id)
          |> Enum.uniq()
      }
    end)
    |> Enum.sort_by(&{&1.display_name, &1.core_character_id})
  end

  defp plain_span(nil), do: nil

  defp plain_span(%Span{} = span) do
    span
    |> Map.from_struct()
    |> Map.drop([:__struct__])
  end
end

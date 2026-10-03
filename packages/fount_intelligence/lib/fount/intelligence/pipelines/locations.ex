defmodule Fount.Intelligence.Pipelines.Locations do
  @moduledoc """
  Locations & Scene Headings pipeline.

  Deconstructs screenplay sluglines into Setting (INT/EXT), Primary Place,
  Sub-location, Time of Day, and temporal modifiers, and canonicalizes
  places into location entities.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Definition, Stage}

  @doc "Builds the Locations pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :locations_pipeline,
      version: 1,
      name: "Screenplay Locations & Scene Headings Pipeline",
      stages: [
        Stage.new!(
          id: :extract_headings,
          type: :deterministic,
          handler: &__MODULE__.extract_headings/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :canonicalize_locations,
          type: :deterministic,
          depends_on: [:extract_headings],
          handler: &__MODULE__.canonicalize_locations/3
        ),
        Stage.new!(
          id: :assemble_locations,
          type: :assembly,
          depends_on: [:extract_headings, :canonicalize_locations],
          handler: &__MODULE__.assemble_locations/3
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Stage 1: Extract & Deconstruct Sluglines
  # ============================================================================

  @doc "Deconstructs all scene headings in the screenplay using Fount's core slugline parser."
  def extract_headings(context, _inputs, _config) do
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
      |> Map.new(fn {scene, idx} ->
        {scene.heading_id, {scene, idx}}
      end)

    heading_elements =
      doc.ir.elements
      |> Enum.filter(&(&1.type == :scene_heading))

    deconstructed =
      heading_elements
      |> Enum.map(fn elem ->
        scene_info = Map.get(scenes_by_heading_id, elem.id)
        deconstruct_slugline(elem, scene_info)
      end)

    {:ok, %{headings: deconstructed, total_headings: length(deconstructed)}}
  end

  defp deconstruct_slugline(elem, scene_info) do
    text = String.trim(elem.text)

    {scene, scene_ordinal} =
      case scene_info do
        {s, ord} -> {s, ord}
        _ -> {nil, nil}
      end

    # Delegate to Fount's battle-tested SceneHeading parser
    parsed = Fount.SceneHeading.parse(text)

    primary_place = parsed.parent_place || parsed.location || text
    sub_location = parsed.subplace

    setting = normalize_context(parsed.context)
    time_of_day = parsed.time_of_day || parsed.time
    temporal_modifier = parsed.relative_time || format_modifiers(parsed.modifiers)

    %{
      element_id: elem.id,
      scene_id: if(scene, do: scene.id, else: nil),
      scene_ordinal: scene_ordinal,
      full_text: text,
      setting: setting,
      raw_place: parsed.location,
      primary_place: primary_place,
      sub_location: sub_location,
      subplaces: parsed.subplaces,
      time_of_day: time_of_day,
      temporal_modifier: temporal_modifier,
      date_or_era: parsed.date_or_era,
      source_span: elem.source_span,
      content_span: elem.content_span
    }
  end

  defp normalize_context(nil), do: "UNKNOWN"

  defp normalize_context(ctx) when is_binary(ctx) do
    clean = ctx |> String.trim() |> String.replace(".", "") |> String.upcase()

    cond do
      clean in ["INT/EXT", "EXT/INT", "IE", "I/E"] -> "INT/EXT"
      String.starts_with?(clean, "INT") -> "INT"
      String.starts_with?(clean, "EXT") -> "EXT"
      true -> clean
    end
  end

  defp format_modifiers([]), do: nil

  defp format_modifiers(modifiers) when is_list(modifiers) do
    Enum.join(modifiers, ", ")
  end

  # ============================================================================
  # Stage 2: Canonicalize Locations
  # ============================================================================

  @doc "Groups deconstructed headings into canonical location entities."
  def canonicalize_locations(_context, inputs, _config) do
    headings = inputs[:extract_headings][:headings] || []

    locations =
      headings
      |> Enum.reject(&is_nil(&1.primary_place))
      |> Enum.group_by(fn h ->
        h.primary_place |> String.trim() |> String.upcase()
      end)
      |> Enum.map(fn {canonical_key, heading_group} ->
        display_name = hd(heading_group).primary_place
        entity_id = "entity:location:" <> Fount.ID.hash(canonical_key)

        settings =
          heading_group
          |> Enum.map(& &1.setting)
          |> Enum.uniq()
          |> Enum.sort()

        sub_locations =
          heading_group
          |> Enum.map(& &1.sub_location)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort()

        times =
          heading_group
          |> Enum.map(& &1.time_of_day)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort()

        heading_element_ids = Enum.map(heading_group, & &1.element_id)

        %{
          entity_id: entity_id,
          name: display_name,
          canonical_key: canonical_key,
          settings: settings,
          sub_locations: sub_locations,
          times_of_day: times,
          scene_count: length(heading_group),
          scene_ordinals:
            Enum.map(heading_group, & &1.scene_ordinal) |> Enum.reject(&is_nil/1) |> Enum.sort(),
          heading_element_ids: heading_element_ids,
          sample_element_id: hd(heading_group).element_id
        }
      end)
      |> Enum.sort_by(& &1.scene_count, :desc)

    {:ok, %{locations: locations, total_locations: length(locations)}}
  end

  # ============================================================================
  # Stage 3: Assemble Locations
  # ============================================================================

  @doc "Assembles canonical location entities and links heading occurrences."
  def assemble_locations(_context, inputs, _config) do
    headings = inputs[:extract_headings][:headings] || []
    locations = inputs[:canonicalize_locations][:locations] || []

    location_map = Map.new(locations, &{&1.canonical_key, &1.entity_id})

    linked_headings =
      Enum.map(headings, fn h ->
        key =
          if h.primary_place, do: h.primary_place |> String.trim() |> String.upcase(), else: ""

        place_id = Map.get(location_map, key)

        h
        |> Map.put(:place_entity_id, place_id)
        |> Map.put(:occurrence_id, if(place_id, do: "#{place_id}:occ:#{h.element_id}", else: nil))
      end)

    unparsed = Enum.filter(linked_headings, fn h -> is_nil(h.place_entity_id) end)

    result = %{
      locations: locations,
      location_count: length(locations),
      headings: linked_headings,
      heading_count: length(linked_headings),
      coverage: %{
        complete: Enum.empty?(unparsed),
        unparsed_headings: Enum.map(unparsed, & &1.element_id)
      }
    }

    {:ok, result}
  end
end

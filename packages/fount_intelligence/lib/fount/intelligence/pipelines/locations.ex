defmodule Fount.Intelligence.Pipelines.Locations do
  @moduledoc """
  Locations & Scene Headings pipeline.

  Deconstructs screenplay sluglines into Setting (INT/EXT), Primary Place,
  Sub-location, Time of Day, and temporal modifiers, and canonicalizes
  places into location entities.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Definition, Stage}

  @slugline_regex ~r/^(INT\.?\/?EXT\.?|EXT\.?\/?INT\.?|INT\.?|EXT\.?|I\/E\.?)\s+(.*?)(?:\s+-\s+([A-Z0-9\s]+(?:\s*\([^)]+\))?))?$/i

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

  @doc "Deconstructs all scene headings in the screenplay."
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

    {setting, raw_place, raw_time} =
      case Regex.run(@slugline_regex, text) do
        [_, s, p, t] -> {String.trim(s), String.trim(p), String.trim(t)}
        [_, s, p] -> {String.trim(s), String.trim(p), nil}
        _ -> {"UNKNOWN", text, nil}
      end

    {time_of_day, temporal_modifier} = extract_time_parts(raw_time)
    {primary_place, sub_location} = split_primary_and_sub(raw_place)

    %{
      element_id: elem.id,
      scene_id: if(scene, do: scene.id, else: nil),
      scene_ordinal: scene_ordinal,
      full_text: text,
      setting: normalize_setting(setting),
      raw_place: raw_place,
      primary_place: primary_place,
      sub_location: sub_location,
      time_of_day: time_of_day,
      temporal_modifier: temporal_modifier,
      source_span: elem.source_span,
      content_span: elem.content_span
    }
  end

  defp normalize_setting(s) do
    upper = String.upcase(s)
    cond do
      String.starts_with?(upper, "INT/EXT") or String.starts_with?(upper, "I/E") -> "INT/EXT"
      String.starts_with?(upper, "EXT/INT") -> "INT/EXT"
      String.starts_with?(upper, "INT") -> "INT"
      String.starts_with?(upper, "EXT") -> "EXT"
      true -> "UNKNOWN"
    end
  end

  defp extract_time_parts(nil), do: {nil, nil}
  defp extract_time_parts(raw_time) do
    case Regex.run(~r/^([A-Z0-9\s]+?)(?:\s*\(([^)]+)\))?$/, raw_time) do
      [_, tod, modifier] -> {String.trim(tod), String.trim(modifier)}
      [_, tod] -> {String.trim(tod), nil}
      _ -> {raw_time, nil}
    end
  end

  defp split_primary_and_sub(raw_place) do
    parts = String.split(raw_place, " - ")
    case parts do
      [primary, sub | rest] ->
        {String.trim(primary), String.trim(Enum.join([sub | rest], " - "))}

      [single] ->
        {String.trim(single), nil}

      [] ->
        {"UNKNOWN", nil}
    end
  end

  # ============================================================================
  # Stage 2: Canonicalize Locations
  # ============================================================================

  @doc "Groups headings by primary place and forms canonical location profiles."
  def canonicalize_locations(_context, inputs, _config) do
    headings = inputs[:extract_headings][:headings] || []

    locations =
      headings
      |> Enum.group_by(& &1.primary_place)
      |> Enum.map(fn {primary_name, heading_group} ->
        entity_id = "entity:location:" <> Fount.ID.hash(primary_name)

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
          name: primary_name,
          settings: settings,
          sub_locations: sub_locations,
          times_of_day: times,
          scene_count: length(heading_group),
          scene_ordinals: Enum.map(heading_group, & &1.scene_ordinal) |> Enum.reject(&is_nil/1) |> Enum.sort(),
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

    location_map = Map.new(locations, &{&1.name, &1.entity_id})

    linked_headings =
      Enum.map(headings, fn h ->
        place_id = Map.get(location_map, h.primary_place)

        h
        |> Map.put(:place_entity_id, place_id)
        |> Map.put(:occurrence_id, "#{place_id}:occ:#{h.element_id}")
      end)

    result = %{
      locations: locations,
      location_count: length(locations),
      headings: linked_headings,
      heading_count: length(linked_headings),
      coverage: %{
        complete: true,
        unparsed_headings: []
      }
    }

    {:ok, result}
  end
end

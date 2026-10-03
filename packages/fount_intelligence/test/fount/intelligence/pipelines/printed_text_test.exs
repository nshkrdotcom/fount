defmodule Fount.Intelligence.Pipelines.PrintedTextTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.PrintedText

  describe "definition/1" do
    test "constructs valid pipeline definition with 3 stages" do
      defn = PrintedText.definition()
      assert defn.id == :printed_text_pipeline
      assert length(defn.stages) == 3

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      ids = Enum.map(sorted, & &1.id)
      assert ids == [:extract_non_characters, :classify_entities, :assemble_entities]
    end
  end

  describe "portable non-character fixture test" do
    @portable_fountain """
    INT. COURTROOM - DAY

    TITLE CARD: SEPTEMBER 1998

    The judge raps his gavel.

    SUPER: DAY THREE

    COUNT ONE:
    Grand theft and interstate conspiracy.

    INSERT - POLICE REPORT

    Evan examines the smudge on the signature page.

    > SEQUENCE FINALE <

    TITLE CARD: SEPTEMBER 1998
    """

    test "extracts action inserts, titles, dialogue payloads, and deduplicates canonical entities" do
      defn = PrintedText.definition()
      ctx = Context.new(source: @portable_fountain)

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      result = final_ctx.artifacts[:assemble_entities].data

      # "TITLE CARD: SEPTEMBER 1998" appears twice -> must deduplicate to 1 canonical entity with 2 occurrences!
      sep98 = Enum.find(result.documents, &(&1.canonical_key == "SEPTEMBER 1998"))
      assert sep98 != nil
      assert sep98.occurrence_count == 2
      assert length(sep98.occurrence_ids) == 2

      # Dialogue payload for "COUNT ONE:"
      count_one_occ = Enum.find(result.occurrences, &(&1.name == "COUNT ONE"))
      assert count_one_occ != nil
      assert count_one_occ.payload_text == "Grand theft and interstate conspiracy."

      # "INSERT - POLICE REPORT"
      police_report = Enum.find(result.documents, &(&1.canonical_key == "POLICE REPORT"))
      assert police_report != nil

      # "SUPER: DAY THREE"
      day_three = Enum.find(result.documents, &(&1.canonical_key == "DAY THREE"))
      assert day_three != nil

      # Centered text "> SEQUENCE FINALE <"
      finale = Enum.find(result.documents, &(&1.canonical_key == "SEQUENCE FINALE"))
      assert finale != nil
    end
  end

  describe "Phase 1 regression reproduction: reviewed prose candidate span collapse" do
    test "reproduces collapse of distinct prose substring spans into parent element spans" do
      # Single action element with multiple distinct phrases
      source = "MUSIC / COMMUNITY / ADAPTIVE SYSTEMS."
      {:ok, screenplay} = Fount.parse(source)
      elem = hd(screenplay.ir.elements)

      ctx = Context.new(source: source, opts: [screenplay: screenplay])

      # Exact substring spans as extracted by Cast prose extraction:
      # "MUSIC" -> byte_start: 0, byte_end: 5
      # "COMMUNITY" -> byte_start: 8, byte_end: 17
      # "ADAPTIVE SYSTEMS" -> byte_start: 20, byte_end: 36
      # Parent element spans: 0..37
      cast_input = %{
        printed_documents: [
          %{
            element_id: elem.id,
            scene_ordinal: 1,
            evidence: %{
              element_id: elem.id,
              quote: "MUSIC",
              byte_start: 0,
              byte_end: 5
            }
          },
          %{
            element_id: elem.id,
            scene_ordinal: 1,
            evidence: %{
              element_id: elem.id,
              quote: "COMMUNITY",
              byte_start: 8,
              byte_end: 17
            }
          },
          %{
            element_id: elem.id,
            scene_ordinal: 1,
            evidence: %{
              element_id: elem.id,
              quote: "ADAPTIVE SYSTEMS",
              byte_start: 20,
              byte_end: 36
            }
          }
        ]
      }

      # Run extract_non_characters with cast input containing reviewed candidates
      assert {:ok, result} =
               PrintedText.extract_non_characters(ctx, %{assemble_cast: cast_input}, %{})

      candidates = result.candidates
      assert length(candidates) == 3

      # Verify that before the Phase 2 fix, reviewed_printed_candidate collapsed
      # all 3 candidates to the parent element's content_span and source_span (0..37)
      # rather than preserving their exact mention substring offsets (0..5, 8..17, 20..36).
      for c <- candidates do
        assert c.content_span.byte_start == elem.content_span.byte_start
        assert c.content_span.byte_end == elem.content_span.byte_end
        assert c.source_span.byte_start == elem.source_span.byte_start
        assert c.source_span.byte_end == elem.source_span.byte_end
      end

      # All 3 distinct candidates currently share identical content spans
      content_spans =
        Enum.map(candidates, fn c -> {c.content_span.byte_start, c.content_span.byte_end} end)

      assert length(Enum.uniq(content_spans)) == 1
    end
  end
end

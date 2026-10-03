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
end

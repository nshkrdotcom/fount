defmodule Fount.Intelligence.ImportCompletionTest do
  use ExUnit.Case, async: true
  alias Fount.Intelligence.{ImportAssessment, ImportCompletion, ImportReview}

  test "compact cue classifications materialize exact Unicode source evidence without guessing identity" do
    {chunk, binding, cues, object} = fixture()
    [first, second] = cues
    {:ok, expanded} = ImportCompletion.expand(object, chunk, binding)
    assert :ok = ImportAssessment.validate_chunk(expanded, chunk, binding)

    assert [%{"literal_element_id" => id, "role" => "speaker", "entity_id" => "maria"}] =
             expanded["occurrences"]

    assert id == first["element_id"]

    assert Enum.find(
             expanded["cue_decisions"],
             &(&1["literal_element_id"] == second["element_id"])
           )["disposition"] == "non_character"

    assert hd(expanded["occurrences"])["evidence"] == hd(object["entities"])["evidence"]

    assert ImportCompletion.schema(chunk, binding)["properties"]["cue_classifications"][
             "required"
           ] == Enum.map(cues, & &1["element_id"])
  end

  test "compact output rejects forged, missing and dangling cue identities and duplicate speaker claims" do
    {chunk, binding, [cue | _], object} = fixture()
    classifications = object["cue_classifications"]

    for bad <- [
          put_in(object, ["coverage", "processed_span_ids"], 42),
          Map.put(object, "coverage", nil),
          put_in(object, ["cue_classifications"], Map.put(classifications, "forged", "maria")),
          put_in(object, ["cue_classifications"], Map.delete(classifications, cue["element_id"])),
          put_in(object, ["cue_classifications", cue["element_id"]], "missing-person"),
          put_in(object, ["occurrences"], [
            %{"literal_element_id" => cue["element_id"], "role" => "speaker"}
          ])
        ] do
      assert {:error, :invalid_compact_completion} = ImportCompletion.expand(bad, chunk, binding)
    end
  end

  test "materialization preserves explicit semantic claims for independent review" do
    {chunk, binding, [_, printed], object} = fixture()
    # An explicit wrong person decision remains the model's auditable claim;
    # the server never decides that matching spelling means the same person.
    object = put_in(object, ["cue_classifications", printed["element_id"]], "maria")
    {:ok, expanded} = ImportCompletion.expand(object, chunk, binding)
    assert length(expanded["occurrences"]) == 2

    assert Enum.any?(
             expanded["occurrences"],
             &(&1["literal_element_id"] == printed["element_id"])
           )
  end

  test "omitted payload cues stay unassessed and cannot claim a person" do
    {chunk, binding, cues, object} = fixture()

    object =
      object
      |> Map.put("entities", [])
      |> Map.put("coverage", %{
        "processed_span_ids" => [],
        "omitted" => [%{"span_id" => "span-1", "reason" => "insufficient_evidence"}]
      })
      |> Map.put(
        "cue_classifications",
        Map.new(cues, &{&1["element_id"], "@insufficient_evidence"})
      )

    assert {:ok, expanded} = ImportCompletion.expand(object, chunk, binding)
    assert expanded["cue_decisions"] == []
    assert expanded["occurrences"] == []
    bad = put_in(object, ["cue_classifications", hd(cues)["element_id"]], "@printed_text")
    assert {:error, :invalid_compact_completion} = ImportCompletion.expand(bad, chunk, binding)
  end

  test "printed cue evidence remains document text and can justify a review correction" do
    {chunk, binding, [_, printed], object} = fixture()
    [span] = chunk["spans"]
    {start, _} = :binary.match(span["text"], "A document reads:")
    finish = printed["content_byte_end"]

    evidence = [
      %{
        "span_id" => span["span_id"],
        "byte_start" => start,
        "byte_end" => finish,
        "quote" => binary_part(span["text"], start, finish - start)
      }
    ]

    document = %{
      "local_id" => "document",
      "kind" => "document_text",
      "label" => "COUNT ONE:",
      "aliases" => [],
      "certainty" => "supported",
      "confidence" => nil,
      "evidence" => evidence
    }

    occurrence = %{
      "local_id" => "printed-occ",
      "entity_id" => "document",
      "role" => "printed_text",
      "literal_element_id" => printed["element_id"],
      "certainty" => "supported",
      "evidence" => evidence
    }

    object =
      object
      |> Map.update!("entities", &(&1 ++ [document]))
      |> Map.put("occurrences", [occurrence])

    assert {:ok, expanded} = ImportCompletion.expand(object, chunk, binding)
    assert :ok = ImportAssessment.validate_chunk(expanded, chunk, binding)

    decision =
      Enum.find(expanded["cue_decisions"], &(&1["literal_element_id"] == printed["element_id"]))

    assert decision["disposition"] == "non_character"
    assert hd(evidence) in decision["evidence"]
    assert Enum.count(expanded["occurrences"], &(&1["role"] == "speaker")) == 1
    # Keep this revision's exact owned IDs, rather than reparsing another identity.
    initial =
      object
      |> Map.put("entities", Enum.reject(object["entities"], &(&1["kind"] == "document_text")))
      |> Map.put("occurrences", [])
      |> put_in(["cue_classifications", printed["element_id"]], "maria")

    {:ok, proposed} = ImportCompletion.expand(initial, chunk, binding)
    {reviewed, diff} = ImportReview.finalize(proposed, expanded)
    assert diff["changed_cues"] == 1

    assert Enum.find(
             reviewed["cue_decisions"],
             &(&1["literal_element_id"] == printed["element_id"])
           )["disposition"] == "non_character"
  end

  defp fixture do
    source =
      "INT. ROOM - DAY\r\n\r\nMÁRIA\r\nHello.\r\n\r\nA document reads:\r\n\r\nCOUNT ONE:\r\nCHARGE.\r\n"

    screenplay =
      source |> Fount.parse!() |> Fount.Screenplay.from_document(cast_resolution: :manual)

    {:ok, binding} = ImportAssessment.source_descriptor(screenplay)

    {:ok, plan} =
      ImportAssessment.plan_source(source, literal_elements: binding["literal_elements"])

    [chunk] = plan["chunks"]
    cues = Enum.filter(binding["literal_elements"], &(&1["kind"] == "character"))
    [person, printed] = cues

    evidence = [
      %{
        "span_id" => "span-1",
        "byte_start" => person["content_byte_start"],
        "byte_end" => person["content_byte_end"],
        "quote" => "MÁRIA"
      }
    ]

    object = %{
      "schema_version" => "semantic_import_completion_v1",
      "chunk_id" => chunk["chunk_id"],
      "entities" => [
        %{
          "local_id" => "maria",
          "kind" => "character",
          "label" => "MÁRIA",
          "aliases" => [],
          "certainty" => "supported",
          "confidence" => nil,
          "evidence" => evidence
        }
      ],
      "occurrences" => [],
      "headings" => [],
      "unresolved" => [],
      "coverage" => %{"processed_span_ids" => ["span-1"], "omitted" => []},
      "cue_classifications" => %{
        person["element_id"] => "maria",
        printed["element_id"] => "@printed_text"
      }
    }

    {chunk, binding, cues, object}
  end
end

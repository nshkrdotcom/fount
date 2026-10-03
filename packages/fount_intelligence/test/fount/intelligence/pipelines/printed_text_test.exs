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

      classify_stage = Enum.find(defn.stages, &(&1.id == :classify_entities))
      assert classify_stage.type == :system_one_pack
      assert classify_stage.handler == PrintedText
      assert is_list(classify_stage.config.questions)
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
      mock_system_one = fn state, _questions ->
        {:ok, state,
         %{
           answers: %{
             "category" => %{choice: "printed_document", confidence: 0.95}
           }
         }}
      end

      defn = PrintedText.definition()
      ctx = Context.new(source: @portable_fountain, services: %{system_one: mock_system_one})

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

      # Verify that reviewed_printed_candidate preserves exact mention substring offsets
      # rather than collapsing to the parent element's content_span.
      content_spans =
        Enum.map(candidates, fn c -> {c.content_span.byte_start, c.content_span.byte_end} end)

      assert length(Enum.uniq(content_spans)) == 3
      refute Enum.all?(candidates, &(&1.content_span.byte_start == elem.content_span.byte_start))
    end
  end

  describe "Phase 2 exact substring spans: reviewed prose candidate conversion" do
    test "preserves exact mention substring offsets and does not collapse to parent element span" do
      source = "MUSIC / COMMUNITY / ADAPTIVE SYSTEMS."
      {:ok, screenplay} = Fount.parse(source)
      elem = hd(screenplay.ir.elements)

      ctx = Context.new(source: source, opts: [screenplay: screenplay])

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

      assert {:ok, result} =
               PrintedText.extract_non_characters(ctx, %{assemble_cast: cast_input}, %{})

      candidates = result.candidates
      assert length(candidates) == 3

      music = Enum.find(candidates, &(&1.clean_text == "MUSIC"))
      community = Enum.find(candidates, &(&1.clean_text == "COMMUNITY"))
      adaptive = Enum.find(candidates, &(&1.clean_text == "ADAPTIVE SYSTEMS"))

      assert music != nil
      assert music.content_span.byte_start == 0
      assert music.content_span.byte_end == 5

      assert community != nil
      assert community.content_span.byte_start == 8
      assert community.content_span.byte_end == 17

      assert adaptive != nil
      assert adaptive.content_span.byte_start == 20
      assert adaptive.content_span.byte_end == 36

      content_spans =
        Enum.map(candidates, fn c -> {c.content_span.byte_start, c.content_span.byte_end} end)

      assert length(Enum.uniq(content_spans)) == 3
    end

    test "does not suppress multiple reviewed candidates sharing the same parent element_id" do
      source = "INT. ROOM - DAY\n\nFIRST NOTE / SECOND NOTE / THIRD NOTE."
      {:ok, screenplay} = Fount.parse(source)
      action_elem = Enum.find(screenplay.ir.elements, &(&1.type == :action))

      ctx = Context.new(source: source, opts: [screenplay: screenplay])

      cast_input = %{
        printed_documents: [
          %{
            element_id: action_elem.id,
            scene_ordinal: 1,
            evidence: %{
              element_id: action_elem.id,
              quote: "FIRST NOTE",
              byte_start: 18,
              byte_end: 28
            }
          },
          %{
            element_id: action_elem.id,
            scene_ordinal: 1,
            evidence: %{
              element_id: action_elem.id,
              quote: "SECOND NOTE",
              byte_start: 31,
              byte_end: 42
            }
          },
          %{
            element_id: action_elem.id,
            scene_ordinal: 1,
            evidence: %{
              element_id: action_elem.id,
              quote: "THIRD NOTE",
              byte_start: 45,
              byte_end: 55
            }
          }
        ]
      }

      assert {:ok, result} =
               PrintedText.extract_non_characters(ctx, %{assemble_cast: cast_input}, %{})

      assert length(result.candidates) == 3
      labels = Enum.map(result.candidates, & &1.clean_text)
      assert "FIRST NOTE" in labels
      assert "SECOND NOTE" in labels
      assert "THIRD NOTE" in labels
    end
  end

  describe "Phase 2 action insert precision: indentation and CRLF" do
    test "extracts exact source slice matching candidate text for indented and CRLF inserts" do
      source = "INT. ROOM - DAY\r\n\r\n  On the table:\r\n  INSERT: ALPHA\r\n  INSERT: BETA\r\n"
      {:ok, screenplay} = Fount.parse(source)
      ctx = Context.new(source: source, opts: [screenplay: screenplay])

      assert {:ok, result} = PrintedText.extract_non_characters(ctx, %{}, %{})

      action_cands = Enum.filter(result.candidates, &(&1.type == :action_insert))
      assert length(action_cands) == 2

      [alpha, beta] = action_cands
      assert alpha.text == "INSERT: ALPHA"
      assert beta.text == "INSERT: BETA"

      # Verify exact byte slices from the raw CRLF and indented source match the text
      alpha_slice =
        binary_part(
          source,
          alpha.source_span.byte_start,
          alpha.source_span.byte_end - alpha.source_span.byte_start
        )

      assert alpha_slice == "INSERT: ALPHA"

      beta_slice =
        binary_part(
          source,
          beta.source_span.byte_start,
          beta.source_span.byte_end - beta.source_span.byte_start
        )

      assert beta_slice == "INSERT: BETA"

      # Verify line indexing and accurate line numbers
      assert alpha.line_index == 1
      assert beta.line_index == 2
      assert alpha.source_span.line_start == 4
      assert beta.source_span.line_start == 5
    end
  end

  describe "Phase 4: Demolishing heuristics and model-driven PrintedText assembly" do
    test "candidates have unique non-empty IDs and preserve exact spans" do
      source = """
      INT. OFFICE - DAY

      TITLE CARD: CONFIDENTIAL DOSSIER

      INSERT - KEYCARD

      CHYRON: 08:00 AM
      """

      {:ok, screenplay} = Fount.parse(source)
      ctx = Context.new(source: source, opts: [screenplay: screenplay])

      assert {:ok, result} = PrintedText.extract_non_characters(ctx, %{}, %{})
      candidates = result.candidates
      assert length(candidates) == 3

      for cand <- candidates do
        assert is_binary(cand.id) and cand.id != ""
        assert is_map(cand.source_span)
        assert is_integer(cand.source_span.byte_start)
        assert is_integer(cand.source_span.byte_end)
      end
    end

    test "module does not define hardcoded heuristic keyword attributes" do
      refute function_exported?(PrintedText, :printed_prefixes, 0)

      beam_chunks =
        case :beam_lib.chunks(:code.which(PrintedText), [:attributes]) do
          {:ok, {_, [attributes: attrs]}} -> attrs
          _ -> []
        end

      custom_attrs = Keyword.keys(beam_chunks)
      refute :printed_prefixes in custom_attrs
      refute :printed_contains in custom_attrs
    end

    test "assembles entities strictly based on System One decisions without corporate or keyword heuristics" do
      candidates = [
        %{
          id: "cand_corp",
          clean_text: "ACME DEVELOPMENT CORP",
          text: "INSERT - ACME DEVELOPMENT CORP",
          element_id: "el_1",
          scene_ordinal: 1,
          source_span: %Fount.Source.Span{byte_start: 10, byte_end: 40}
        },
        %{
          id: "cand_police",
          clean_text: "GOTHAM POLICE",
          text: "TITLE: GOTHAM POLICE",
          element_id: "el_2",
          scene_ordinal: 1,
          source_span: %Fount.Source.Span{byte_start: 50, byte_end: 70}
        },
        %{
          id: "cand_screen",
          clean_text: "INCOMING TRANSMISSION",
          text: "ON SCREEN: INCOMING TRANSMISSION",
          element_id: "el_3",
          scene_ordinal: 1,
          source_span: %Fount.Source.Span{byte_start: 80, byte_end: 112}
        },
        %{
          id: "cand_ambiguous",
          clean_text: "SHADOWY CORRIDOR",
          text: "INSERT - SHADOWY CORRIDOR",
          element_id: "el_4",
          scene_ordinal: 1,
          source_span: %Fount.Source.Span{byte_start: 120, byte_end: 145}
        }
      ]

      # Simulate model decisions:
      # - cand_corp (which has "CORP" and "DEVELOPMENT") is classified as "action_description" -> MUST BE EXCLUDED!
      # - cand_police is classified as "organization" -> MUST BE ASSEMBLED AS ORGANIZATION!
      # - cand_screen is classified as "screen_text" -> MUST BE ASSEMBLED AS DOCUMENT_TEXT (screen)!
      # - cand_ambiguous is classified as "ambiguous" -> MUST BE UNRESOLVED, NOT ASSEMBLED!
      classify_data = %{
        decisions: %{
          "cand_corp" => %{
            "category" => %{
              outcome: :act,
              answer: %{choice: "action_description", confidence: 0.95}
            }
          },
          "cand_police" => %{
            "category" => %{
              outcome: :act,
              answer: %{choice: "organization", confidence: 0.98}
            }
          },
          "cand_screen" => %{
            "category" => %{
              outcome: :act,
              answer: %{choice: "screen_text", confidence: 0.92}
            }
          },
          "cand_ambiguous" => %{
            "category" => %{
              outcome: :act,
              answer: %{choice: "ambiguous", confidence: 0.50}
            }
          }
        }
      }

      ctx = Context.new(source: "")

      inputs = %{
        extract_non_characters: %{candidates: candidates},
        classify_entities: classify_data
      }

      assert {:ok, result} = PrintedText.assemble_entities(ctx, inputs, %{})

      # ACME DEVELOPMENT CORP must NOT be assembled as organization (heuristics destroyed!)
      refute Enum.any?(result.organizations, &(&1.canonical_key =~ "ACME"))
      refute Enum.any?(result.documents, &(&1.canonical_key =~ "ACME"))

      # GOTHAM POLICE must be assembled as organization
      police = Enum.find(result.organizations, &(&1.canonical_key == "GOTHAM POLICE"))
      assert police != nil
      assert police.kind == "organization"

      # INCOMING TRANSMISSION must be assembled as document_text
      screen = Enum.find(result.documents, &(&1.canonical_key == "INCOMING TRANSMISSION"))
      assert screen != nil
      assert screen.kind == "document_text"

      # SHADOWY CORRIDOR must NOT be assembled as document
      refute Enum.any?(result.documents, &(&1.canonical_key =~ "SHADOWY"))
      refute Enum.any?(result.organizations, &(&1.canonical_key =~ "SHADOWY"))

      # Total entities should be exactly 2
      assert result.total_entity_count == 2
      assert result.organization_count == 1
      assert result.document_count == 1
    end

    test "packs/2 and to_pack/2 implement PackHandler with Questions.PrintedText" do
      candidates = [
        %{id: "p1", text: "TITLE: ONE", clean_text: "ONE"},
        %{id: "p2", text: "INSERT: TWO", clean_text: "TWO"}
      ]

      ctx = Context.new(source: "")
      inputs = %{extract_non_characters: %{candidates: candidates}}

      packs = PrintedText.packs(ctx, inputs)
      assert length(packs) == 2

      {state, questions} = PrintedText.to_pack(hd(packs), ctx)
      assert is_map(state)
      assert is_list(questions)
      assert hd(questions) |> elem(0) == "category"
    end
  end
end

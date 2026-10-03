defmodule Fount.Intelligence.Pipelines.ScreenplayImportTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.ImportIdentity
  alias Fount.Intelligence.Pipeline.{Artifact, Context, Runner}
  alias Fount.Intelligence.Pipelines.ScreenplayImport

  describe "definition/1" do
    test "constructs valid 15-stage unified pipeline definition with valid DAG" do
      defn = ScreenplayImport.definition()
      assert defn.id == :screenplay_import_pipeline
      assert defn.version == 2
      assert length(defn.stages) == 15

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      ids = Enum.map(sorted, & &1.id)

      # Verify stage ordering
      assert hd(ids) in [:extract_candidates, :extract_headings, :extract_non_characters]
      assert List.last(ids) == :assemble_master_import

      assert Enum.find_index(ids, &(&1 == :assemble_cast)) <
               Enum.find_index(ids, &(&1 == :generate_pairs))

      assert Enum.find_index(ids, &(&1 == :assemble_identities)) <
               Enum.find_index(ids, &(&1 == :assemble_master_import))
    end
  end

  describe "run/2 public entry point and canonical assessment contract" do
    test "fails actionably on nil or invalid source" do
      assert {:error, {:invalid_source, _}} = ScreenplayImport.run(nil, [])
      assert {:error, {:invalid_source, _}} = ScreenplayImport.run(123, [])
    end

    test "fails actionably when required services are missing without mocks" do
      fountain = """
      INT. COFFEE SHOP - DAY

      ALICE
      Hello world.
      """

      assert {:error, {:missing_service, :system_one}} =
               ScreenplayImport.run(fountain, services: %{})
    end

    test "executes pipeline end-to-end and produces canonical assessment contract matching host store" do
      fountain = """
      INT. COFFEE SHOP - DAY

      ALICE
      Hello world.

      BOB (O.S.)
      Can you hear me?

      INSERT: RECEIPT
      A paper on the table.
      """

      mock_system_one = fn state, _questions ->
        if is_map(state) and Map.has_key?(state, :candidates) do
          candidate_decisions =
            Map.new(state.candidates, fn c ->
              text = c[:text] || c["text"] || ""
              ext = c[:ext] || c["ext"] || ""
              id = c[:id] || c["id"]

              is_printed = String.contains?(text, "INSERT") or String.contains?(text, "RECEIPT")
              role_choice = if is_printed, do: :printed, else: :speech
              is_os = String.contains?(ext, "O.S.")

              {to_string(id),
               %{
                 "role" => %{
                   choice: role_choice,
                   confidence: 0.98,
                   probabilities: %{role_choice => 0.98}
                 },
                 "physical" => %{noul: if(is_os, do: 0.05, else: 0.95)},
                 "delivery" => %{
                   choice: if(is_os, do: :off_screen, else: :direct),
                   confidence: 0.98,
                   probabilities: %{if(is_os, do: :off_screen, else: :direct) => 0.98}
                 }
               }}
            end)

          {:ok, %{candidate_decisions: candidate_decisions}}
        else
          if is_map(state) and
               (Map.has_key?(state, :candidate_id) or Map.has_key?(state, :clean_text)) do
            {:ok, state,
             %{
               answers: %{
                 "category" => %{choice: "printed_document", confidence: 0.95}
               }
             }}
          else
            {:ok, %{outcome: :act, score: 0.95, answer: %{choice: :same_person, noul: 0.95}}}
          end
        end
      end

      opts = [
        services: %{
          system_one: mock_system_one,
          observe: mock_system_one,
          inference: fn item, _cfg ->
            {:ok, item, %{"role" => "speech", "status" => "resolved"}}
          end
        },
        metadata: %{
          project_id: "00000000-0000-0000-0000-000000000001",
          screenplay_id: "00000000-0000-0000-0000-000000000002",
          revision_id: "00000000-0000-0000-0000-000000000003"
        }
      ]

      assert {:ok, canonical} = ScreenplayImport.run(fountain, opts)

      # 1. Canonical top-level contract (string keys matching FountWeb.SemanticStore)
      assert canonical["schema_version"] == "semantic_import_v2"
      assert is_list(canonical["entities"])
      assert is_list(canonical["occurrences"])
      assert is_list(canonical["headings"])
      assert is_map(canonical["span_bindings"])
      assert is_map(canonical["coverage"])
      assert is_list(canonical["unresolved"])
      assert is_list(canonical["usage_trace"])
      assert is_map(canonical["summary"])

      # 2. Entity format
      for entity <- canonical["entities"] do
        assert is_binary(entity["local_id"])
        assert entity["kind"] in ["character", "location", "document_text", "organization"]
        assert is_binary(entity["label"])
        assert is_list(entity["evidence"])
      end

      # 3. Occurrence format
      for occ <- canonical["occurrences"] do
        assert is_binary(occ["local_id"])
        assert is_binary(occ["entity_id"])
        assert is_binary(occ["role"])
        assert is_list(occ["evidence"])
        assert occ["certainty"] in ["supported", "uncertain", "unresolved"]
      end

      # 4. Heading format
      for heading <- canonical["headings"] do
        assert is_binary(heading["place_entity_id"])
        assert is_binary(heading["element_id"])
        assert is_binary(heading["text"])
      end

      # 5. Span bindings format (map of span_id to byte_start and byte_end)
      for {_span_id, span} <- canonical["span_bindings"] do
        assert is_integer(span["byte_start"])
        assert is_integer(span["byte_end"])
        assert span["byte_start"] <= span["byte_end"]
      end

      # 6. Verify ImportIdentity can compute handles and support sets from canonical output
      for entity <- canonical["entities"] do
        entity_occs =
          Enum.filter(canonical["occurrences"], &(&1["entity_id"] == entity["local_id"]))

        support =
          ImportIdentity.support_set(
            entity["kind"],
            entity_occs,
            canonical["span_bindings"]
          )

        assert is_list(support)

        assessment_meta = %{
          "project_id" => "00000000-0000-0000-0000-000000000001",
          "revision_id" => "00000000-0000-0000-0000-000000000003"
        }

        handle_id =
          ImportIdentity.handle(
            assessment_meta,
            entity,
            entity_occs,
            canonical["span_bindings"]
          )

        assert is_binary(handle_id)
        assert byte_size(handle_id) == 36
      end
    end
  end

  describe "Phase 1 reproduction: duplicate_identity_support collision" do
    test "reproduces handle collision when multiple printed entities inherit parent element span" do
      fountain = """
      INT. COFFEE SHOP - DAY

      ALICE
      Look at this.

      On the table:
      TITLE: FIRST TITLE
      TITLE: SECOND TITLE
      And more papers.
      """

      mock_system_one = fn state, _questions ->
        if is_map(state) and Map.has_key?(state, :candidates) do
          candidate_decisions =
            Map.new(state.candidates, fn c ->
              id = c[:id] || c["id"]

              {to_string(id),
               %{
                 "role" => %{choice: :speech, confidence: 0.98, probabilities: %{:speech => 0.98}},
                 "physical" => %{noul: 0.95},
                 "delivery" => %{
                   choice: :direct,
                   confidence: 0.98,
                   probabilities: %{:direct => 0.98}
                 }
               }}
            end)

          {:ok, %{candidate_decisions: candidate_decisions}}
        else
          if is_map(state) and
               (Map.has_key?(state, :candidate_id) or Map.has_key?(state, :clean_text)) do
            {:ok, state,
             %{
               answers: %{
                 "category" => %{choice: "printed_document", confidence: 0.95}
               }
             }}
          else
            {:ok, %{outcome: :act, score: 0.95, answer: %{choice: :same_person, noul: 0.95}}}
          end
        end
      end

      opts = [
        services: %{
          system_one: mock_system_one,
          observe: mock_system_one,
          inference: fn item, _cfg ->
            {:ok, item, %{"role" => "speech", "status" => "resolved"}}
          end
        },
        metadata: %{
          project_id: "00000000-0000-0000-0000-000000000001",
          screenplay_id: "00000000-0000-0000-0000-000000000002",
          revision_id: "00000000-0000-0000-0000-000000000003"
        }
      ]

      assert {:ok, canonical} = ScreenplayImport.run(fountain, opts)

      # 1. Identify distinct document entities extracted from the same action paragraph
      doc_entities =
        Enum.filter(canonical["entities"], &(&1["kind"] == "document_text"))

      assert length(doc_entities) >= 2
      labels = Enum.map(doc_entities, & &1["label"])
      assert "FIRST TITLE" in labels
      assert "SECOND TITLE" in labels

      # 2. Check support sets for each document entity
      assessment_meta = %{
        "project_id" => "00000000-0000-0000-0000-000000000001",
        "revision_id" => "00000000-0000-0000-0000-000000000003"
      }

      entity_supports =
        Map.new(doc_entities, fn entity ->
          occs =
            Enum.filter(canonical["occurrences"], &(&1["entity_id"] == entity["local_id"]))

          support =
            ImportIdentity.support_set(
              entity["kind"],
              occs,
              canonical["span_bindings"]
            )

          handle =
            ImportIdentity.handle(
              assessment_meta,
              entity,
              occs,
              canonical["span_bindings"]
            )

          {entity["label"], {support, handle}}
        end)

      {first_support, first_handle} = entity_supports["FIRST TITLE"]
      {second_support, second_handle} = entity_supports["SECOND TITLE"]

      # In Phase 2, distinct entities produce distinct, disjoint support sets and handles
      refute first_support == second_support
      refute first_handle == second_handle

      # Computing all entity handles verifies 100% uniqueness, resolving duplicate_identity_support
      all_handles =
        Enum.map(canonical["entities"], fn entity ->
          occs =
            Enum.filter(canonical["occurrences"], &(&1["entity_id"] == entity["local_id"]))

          ImportIdentity.handle(
            assessment_meta,
            entity,
            occs,
            canonical["span_bindings"]
          )
        end)

      assert length(all_handles) == length(Enum.uniq(all_handles))
    end
  end

  describe "Phase 2 canonical assembly normalization and duplicate support safety" do
    test "consolidates true duplicate extraction records with identical kind, label, and support" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      entities = [
        %{
          "local_id" => "entity:doc:1",
          "kind" => "document_text",
          "label" => "WARRANT",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "WARRANT"}
          ]
        },
        %{
          "local_id" => "entity:doc:2",
          "kind" => "document_text",
          "label" => "WARRANT",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "WARRANT"}
          ]
        }
      ]

      occurrences = [
        %{
          "local_id" => "occ:1",
          "entity_id" => "entity:doc:1",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "WARRANT"}
          ]
        },
        %{
          "local_id" => "occ:2",
          "entity_id" => "entity:doc:2",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "WARRANT"}
          ]
        }
      ]

      assert {:ok, {surviving_entities, surviving_occurrences}} =
               ScreenplayImport.normalize_canonical_assembly(entities, occurrences, spans)

      # 1. Consolidated to single canonical entity
      assert length(surviving_entities) == 1
      assert hd(surviving_entities)["local_id"] == "entity:doc:1"
      assert hd(surviving_entities)["label"] == "WARRANT"

      # 2. Both occurrences now reference canonical entity:doc:1
      assert length(surviving_occurrences) == 2
      assert Enum.all?(surviving_occurrences, &(&1["entity_id"] == "entity:doc:1"))
    end

    test "rejects support collisions between distinct entities with different labels" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      entities = [
        %{
          "local_id" => "entity:doc:1",
          "kind" => "document_text",
          "label" => "FIRST TITLE",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "SAMPLE"}
          ]
        },
        %{
          "local_id" => "entity:doc:2",
          "kind" => "document_text",
          "label" => "SECOND TITLE",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "SAMPLE"}
          ]
        }
      ]

      occurrences = [
        %{
          "local_id" => "occ:1",
          "entity_id" => "entity:doc:1",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "SAMPLE"}
          ]
        },
        %{
          "local_id" => "occ:2",
          "entity_id" => "entity:doc:2",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "SAMPLE"}
          ]
        }
      ]

      assert {:error, {:duplicate_identity_support_collision, details}} =
               ScreenplayImport.normalize_canonical_assembly(entities, occurrences, spans)

      assert "FIRST TITLE" in details.labels
      assert "SECOND TITLE" in details.labels
    end

    test "rejects entities with empty identity support sets" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      entities = [
        %{
          "local_id" => "entity:doc:empty",
          "kind" => "document_text",
          "label" => "GHOST ENTITY",
          "evidence" => []
        }
      ]

      assert {:error, {:empty_identity_support, ["GHOST ENTITY"]}} =
               ScreenplayImport.normalize_canonical_assembly(entities, [], spans)
    end

    test "preserves canonical entity when duplicate identical records share the same local_id" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      entity = %{
        "local_id" => "entity:doc:1",
        "kind" => "document_text",
        "label" => "WARRANT",
        "evidence" => [
          %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "WARRANT"}
        ]
      }

      occurrences = [
        %{
          "local_id" => "occ:1",
          "entity_id" => "entity:doc:1",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "WARRANT"}
          ]
        }
      ]

      assert {:ok, {surviving_entities, surviving_occurrences}} =
               ScreenplayImport.normalize_canonical_assembly([entity, entity], occurrences, spans)

      assert length(surviving_entities) == 1
      assert hd(surviving_entities)["local_id"] == "entity:doc:1"
      assert length(surviving_occurrences) == 1
      assert hd(surviving_occurrences)["entity_id"] == "entity:doc:1"
    end

    test "rejects conflicting entities that share identical local_id with different labels" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      entities = [
        %{
          "local_id" => "entity:doc:1",
          "kind" => "document_text",
          "label" => "ALPHA",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 10, "byte_end" => 20, "quote" => "ALPHA"}
          ]
        },
        %{
          "local_id" => "entity:doc:1",
          "kind" => "document_text",
          "label" => "BETA",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 30, "byte_end" => 40, "quote" => "BETA"}
          ]
        }
      ]

      assert {:error, {:conflicting_local_ids, ["entity:doc:1"]}} =
               ScreenplayImport.normalize_canonical_assembly(entities, [], spans)
    end

    test "rejects occurrences or entities with malformed evidence" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      # 1. Non-map evidence
      entity_bad_type = %{
        "local_id" => "entity:doc:1",
        "kind" => "document_text",
        "label" => "BAD",
        "evidence" => ["not-a-map"]
      }

      assert {:error, {:malformed_evidence, "not-a-map"}} =
               ScreenplayImport.normalize_canonical_assembly([entity_bad_type], [], spans)

      # 2. Unknown span_id
      entity_unknown_span = %{
        "local_id" => "entity:doc:1",
        "kind" => "document_text",
        "label" => "BAD",
        "evidence" => [%{"span_id" => "nonexistent_span", "byte_start" => 10, "byte_end" => 20}]
      }

      assert {:error, {:malformed_evidence, _}} =
               ScreenplayImport.normalize_canonical_assembly([entity_unknown_span], [], spans)

      # 3. Reversed offsets
      entity_reversed = %{
        "local_id" => "entity:doc:1",
        "kind" => "document_text",
        "label" => "BAD",
        "evidence" => [%{"span_id" => "source", "byte_start" => 20, "byte_end" => 10}]
      }

      assert {:error, {:malformed_evidence, _}} =
               ScreenplayImport.normalize_canonical_assembly([entity_reversed], [], spans)
    end

    test "remaps heading place_entity_id when location entity is consolidated" do
      spans = %{"source" => %{"byte_start" => 0, "byte_end" => 100}}

      entities = [
        %{
          "local_id" => "loc:canonical",
          "kind" => "location",
          "label" => "INT. ROOM",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 0, "byte_end" => 15, "quote" => "INT. ROOM"}
          ]
        },
        %{
          "local_id" => "loc:duplicate",
          "kind" => "location",
          "label" => "INT. ROOM",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 0, "byte_end" => 15, "quote" => "INT. ROOM"}
          ]
        }
      ]

      occurrences = [
        %{
          "local_id" => "occ:0",
          "entity_id" => "loc:canonical",
          "role" => "location_heading",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 0, "byte_end" => 15, "quote" => "INT. ROOM"}
          ]
        },
        %{
          "local_id" => "occ:1",
          "entity_id" => "loc:duplicate",
          "role" => "location_heading",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 0, "byte_end" => 15, "quote" => "INT. ROOM"}
          ]
        }
      ]

      headings = [
        %{
          "element_id" => "h-1",
          "place_entity_id" => "loc:duplicate",
          "text" => "INT. ROOM - DAY",
          "evidence" => [
            %{"span_id" => "source", "byte_start" => 0, "byte_end" => 15, "quote" => "INT. ROOM"}
          ]
        }
      ]

      assert {:ok, {surviving_entities, surviving_occs, surviving_headings}} =
               ScreenplayImport.normalize_canonical_assembly(
                 entities,
                 occurrences,
                 headings,
                 spans,
                 %{}
               )

      assert length(surviving_entities) == 1
      assert hd(surviving_entities)["local_id"] == "loc:canonical"

      assert hd(surviving_occs)["entity_id"] == "loc:canonical"
      assert hd(surviving_headings)["place_entity_id"] == "loc:canonical"
    end
  end
end

defmodule FountWeb.DuplicateIdentitySupportTest do
  use FountWeb.ConnCase, async: false

  alias Ecto.Adapters.SQL
  alias Fount.Intelligence.Pipeline.ResourceLimits
  alias Fount.Intelligence.Pipelines.{Identity, ScreenplayImport}
  alias FountWeb.{Launch, SemanticStore}

  setup do
    previous = Application.get_env(:fount_web, :semantic_assessment)

    Application.put_env(:fount_web, :semantic_assessment,
      mode: :deterministic_fixture,
      client_factory: {FountWeb.SemanticFixtureAdapter, :client, []}
    )

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:fount_web, :semantic_assessment)
      else
        Application.put_env(:fount_web, :semantic_assessment, previous)
      end
    end)

    :ok
  end

  test "persists exact deferred identity coverage and its reconstructable inventory" do
    source = "INT. ROOM - DAY\n\n" <> String.duplicate("TECH\nWait.\n\n", 10)

    assert {:ok, %{project: project, screenplay: screenplay}} =
             Launch.create_project("test-owner", %{
               "title" => "Deferred identity coverage",
               "kind" => "import",
               "source" => source
             })

    assert {:ok, %{assessment: queued, run: run}} =
             Launch.assess_project("test-owner", project["id"], %{
               "command_id" => "deferred-identity"
             })

    # The external provider is offline; parsing, canonical validation and SQL persistence are real.
    observe =
      FountWeb.SemanticFixtureAdapter.pipeline_observe(FountWeb.SemanticFixtureAdapter.client())

    assert {:ok, canonical} =
             ScreenplayImport.run(source,
               screenplay: screenplay,
               services: %{system_one: observe},
               resource_limits: ResourceLimits.new(max_pair_proposals: 1)
             )

    assert {:ok, stored} =
             SemanticStore.persist_assessment_result(Fount.Repo, "test-owner", %{
               "assessment_id" => queued["id"],
               "run_id" => run["id"],
               "status" => "partial",
               "coverage" => canonical["coverage"],
               "result" => canonical
             })

    assert stored["status"] == "partial"

    for coverage <- [stored["coverage"]["identity"], stored["result"]["coverage"]["identity"]] do
      assert coverage["total_pairs"] == 45
      assert coverage["assessed_pair_count"] == 1
      assert coverage["unassessed_pairs_count"] == 44
      assert coverage["deferred_reason"] == "pair_proposal_limit"
      assert coverage["unassessed_pairs_sampled"]
      assert Identity.deferred_pair_ids(coverage["proposal_inventory"]) |> Enum.count() == 44
    end

    assert [%{"reason_code" => "unsupported_scope"}] = stored["result"]["unresolved"]
  end

  test "reproduces duplicate_identity_support rollback on colliding entity support sets" do
    source = """
    INT. COFFEE SHOP - DAY

    ALICE
    Look at this.

    On the counter:
    FIRST TITLE and SECOND TITLE.
    """

    assert {:ok, %{project: project}} =
             Launch.create_project("test-owner", %{
               "title" => "Duplicate Support Reproduction",
               "kind" => "import",
               "source" => source,
               "filename" => "dup.fountain"
             })

    assert {:ok, %{assessment: queued, run: run}} =
             Launch.assess_project("test-owner", project["id"], %{
               "command_id" => "assessment-dup-repro"
             })

    # Construct canonical result where two distinct entities share identical parent-element support:
    # kind: document_text, role: printed_text, span: 45..90, literal_element_id: nil
    canonical = %{
      "schema_version" => "semantic_import_v2",
      "entities" => [
        %{
          "local_id" => "entity:doc:1",
          "kind" => "document_text",
          "label" => "FIRST TITLE",
          "evidence" => [
            %{
              "span_id" => "span-1",
              "byte_start" => 0,
              "byte_end" => 45,
              "quote" => "FIRST TITLE"
            }
          ]
        },
        %{
          "local_id" => "entity:doc:2",
          "kind" => "document_text",
          "label" => "SECOND TITLE",
          "evidence" => [
            %{
              "span_id" => "span-1",
              "byte_start" => 0,
              "byte_end" => 45,
              "quote" => "SECOND TITLE"
            }
          ]
        }
      ],
      "occurrences" => [
        %{
          "local_id" => "occ:1",
          "entity_id" => "entity:doc:1",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{
              "span_id" => "span-1",
              "byte_start" => 0,
              "byte_end" => 45,
              "quote" => "FIRST TITLE"
            }
          ]
        },
        %{
          "local_id" => "occ:2",
          "entity_id" => "entity:doc:2",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{
              "span_id" => "span-1",
              "byte_start" => 0,
              "byte_end" => 45,
              "quote" => "SECOND TITLE"
            }
          ]
        }
      ],
      "headings" => [],
      "span_bindings" => %{
        "span-1" => %{"byte_start" => 45, "byte_end" => 90}
      }
    }

    payload = %{
      "assessment_id" => queued["id"],
      "run_id" => run["id"],
      "result" => canonical
    }

    # Persistence guard must reject colliding support sets with transactional rollback
    assert {:error, :duplicate_identity_support} =
             SemanticStore.persist_assessment_result(Fount.Repo, "test-owner", payload)

    # 1. Verify assessment in DB remains in its original non-ready status
    assert {:ok, assessment_after} =
             SemanticStore.assessment(Fount.Repo, "test-owner", project["id"], queued["id"])

    assert assessment_after["status"] in ["queued", "running"]
    refute assessment_after["status"] == "ready"

    # 2. Verify no entities were committed to the relational store
    entities_in_db =
      SQL.query!(
        Fount.Repo,
        "SELECT count(*) FROM fount_web_semantic_assessment_entities WHERE assessment_id = $1::text::uuid",
        [queued["id"]]
      ).rows

    assert entities_in_db == [[0]]
  end
end

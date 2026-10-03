defmodule FountWeb.DuplicateIdentitySupportTest do
  use FountWeb.ConnCase, async: false

  alias FountWeb.{Launch, SemanticStore}

  setup do
    Application.put_env(:fount_web, :semantic_assessment,
      mode: :deterministic_fixture,
      client_factory: {FountWeb.SemanticFixtureAdapter, :client, []}
    )

    :ok
  end

  test "reproduces duplicate_identity_support rollback on colliding entity support sets" do
    source = """
    INT. COFFEE SHOP - DAY

    ALICE
    Look at this.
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

    # Construct canonical result where two distinct entities share identical support:
    # kind: document_text, role: printed_text, span: 0..10, literal_element_id: nil
    canonical = %{
      "schema_version" => "semantic_import_v2",
      "entities" => [
        %{
          "local_id" => "entity:doc:1",
          "kind" => "document_text",
          "label" => "FIRST TITLE",
          "evidence" => [
            %{"span_id" => "span-1", "byte_start" => 0, "byte_end" => 10, "quote" => "FIRST"}
          ]
        },
        %{
          "local_id" => "entity:doc:2",
          "kind" => "document_text",
          "label" => "SECOND TITLE",
          "evidence" => [
            %{"span_id" => "span-1", "byte_start" => 0, "byte_end" => 10, "quote" => "SECOND"}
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
            %{"span_id" => "span-1", "byte_start" => 0, "byte_end" => 10, "quote" => "FIRST"}
          ]
        },
        %{
          "local_id" => "occ:2",
          "entity_id" => "entity:doc:2",
          "role" => "printed_text",
          "literal_element_id" => nil,
          "evidence" => [
            %{"span_id" => "span-1", "byte_start" => 0, "byte_end" => 10, "quote" => "SECOND"}
          ]
        }
      ],
      "headings" => [],
      "span_bindings" => %{
        "span-1" => %{"byte_start" => 0, "byte_end" => 10}
      }
    }

    payload = %{
      "assessment_id" => queued["id"],
      "run_id" => run["id"],
      "result" => canonical
    }

    assert {:error, :duplicate_identity_support} =
             SemanticStore.persist_assessment_result(Fount.Repo, "test-owner", payload)
  end
end

defmodule FountWorkshop.SemanticAssessmentTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.ImportAssessment
  alias FountWorkshop.SemanticAssessment

  test "native and forced text compact completions share source materialization and trusted validation" do
    source = "INT. ROOM - DAY\n\nMÁRIA\nHello.\n"

    screenplay =
      source |> Fount.parse!() |> Fount.Screenplay.from_document(cast_resolution: :manual)

    {:ok, binding} = ImportAssessment.source_descriptor(screenplay)

    {:ok, plan} =
      ImportAssessment.plan_source(source, literal_elements: binding["literal_elements"])

    [chunk] = plan["chunks"]
    cue = Enum.find(binding["literal_elements"], &(&1["kind"] == "character"))

    evidence = [
      %{
        "span_id" => "span-1",
        "byte_start" => cue["content_byte_start"],
        "byte_end" => cue["content_byte_end"],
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
      "coverage" => %{"processed_span_ids" => chunk["payload_span_ids"], "omitted" => []},
      "unresolved" => [],
      "cue_classifications" => %{cue["element_id"] => "maria"}
    }

    client =
      Inference.Client.new!(
        adapter: Inference.Adapters.Mock,
        capabilities: [Inference.Capability.new(:response_format_json_schema, :supported)],
        adapter_opts: [response_object: object, response_text: Jason.encode!(object)]
      )

    for {force_text, mode} <- [{false, "json_schema"}, {true, "json_text"}] do
      assert {:ok, result, trace} =
               SemanticAssessment.extract(client, chunk, binding, force_json_text: force_text)

      assert result["schema_version"] == "semantic_import_v2"
      assert :ok = ImportAssessment.validate_chunk(result, chunk, binding)
      assert [%{"role" => "speaker", "literal_element_id" => id}] = result["occurrences"]
      assert id == cue["element_id"]
      assert length(trace) == 2
      assert Enum.all?(trace, &(&1["mode"] == mode))
    end
  end

  test "client resolves CLI names to executable paths before handing them to the subprocess runtime" do
    {:ok, client} = SemanticAssessment.build_client(cli_path: "sh")
    assert client.adapter_opts[:query_opts][:cli_path] == System.find_executable("sh")
    assert client.adapter_opts[:session_opts][:cli_path] == System.find_executable("sh")
    assert client.adapter_opts[:query_opts][:stream_timeout_ms] == 600_000
  end

  test "SI02 model and reasoning policy is exact and has no silent fallback" do
    assert SemanticAssessment.model() == "gpt-6.1-sol"
    assert SemanticAssessment.reasoning_effort() == :low

    assert {:error, :semantic_model_policy_mismatch} =
             SemanticAssessment.build_client(model: "another-model")

    assert {:error, :semantic_model_policy_mismatch} =
             SemanticAssessment.preflight(reasoning_effort: :medium)
  end

  test "preflight fails closed when the configured executable is unavailable" do
    assert {:error, :codex_executable_unavailable} =
             SemanticAssessment.preflight(
               cli_path: "/definitely/not/a/codex/executable",
               auth_asserted: true
             )
  end
end

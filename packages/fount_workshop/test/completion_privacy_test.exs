defmodule FountWorkshop.CompletionPrivacyTest do
  use ExUnit.Case, async: true
  alias FountWorkshop.Writing.Completion

  test "structured provider request errors are queryable without persisting messages or secrets" do
    message =
      Jason.encode!(%{
        "status" => 400,
        "error" => %{
          "code" => "invalid_json_schema",
          "param" => "text.format.schema",
          "message" => "secret-in-message"
        }
      })

    error =
      Inference.Error.new(:provider_error, :unknown, message, %{
        provider_error_kind: :unknown,
        provider_error_domain: :runtime,
        header: "secret-in-header"
      })

    client = Inference.Client.new!(adapter: Inference.Adapters.Mock, adapter_opts: [error: error])
    pid = self()

    hook = fn phase, payload ->
      send(pid, {phase, payload})
      :ok
    end

    assert {:error, {:completion_provider_error, :provider_error}, []} =
             Completion.complete(client, "Synthetic", %{"type" => "object"}, fn _ -> :ok end,
               dispatch_hook: hook,
               transient_retries: 2,
               uncertain_transport_errors: true
             )

    assert_received {:after, %{result: result}}
    assert result["diagnostics"]["provider_code"] == "invalid_json_schema"
    assert result["diagnostics"]["http_status"] == 400
    refute Jason.encode!(result) =~ "secret"
    refute_received {:after, _}
  end

  test "native provider secrets never enter the completion error contract" do
    error =
      Inference.Error.new(:missing_credentials, :auth, "secret-in-message", %{
        header: "secret-in-header"
      })

    client = Inference.Client.new!(adapter: Inference.Adapters.Mock, adapter_opts: [error: error])

    assert {:error, {:completion_provider_error, :missing_credentials}, []} =
             Completion.complete(client, "Synthetic fixture", %{"type" => "object"}, fn _ ->
               :ok
             end)
  end

  test "semantic timeouts preserve uncertain acknowledgement and never retry automatically" do
    error = Inference.Error.new(:timeout, :runtime, "private provider message", %{})
    client = Inference.Client.new!(adapter: Inference.Adapters.Mock, adapter_opts: [error: error])
    pid = self()

    hook = fn phase, payload ->
      send(pid, {phase, payload})
      :ok
    end

    assert {:error, :ambiguous_provider_outcome, []} =
             Completion.complete(client, "Synthetic", %{"type" => "object"}, fn _ -> :ok end,
               dispatch_hook: hook,
               transient_retries: 2,
               uncertain_transport_errors: true
             )

    assert_received {:after,
                     %{result: %{"status" => "unknown", "category" => "timeout"} = result}}

    refute Jason.encode!(result) =~ "private"
    refute_received {:after, _}
  end

  test "unacknowledged adapter/provider failures are uncertain and never replayed" do
    for category <- [:adapter_exception, :provider_error] do
      error = Inference.Error.new(category, :runtime, "private failure", %{})

      client =
        Inference.Client.new!(adapter: Inference.Adapters.Mock, adapter_opts: [error: error])

      pid = self()

      hook = fn phase, payload ->
        send(pid, {phase, payload})
        :ok
      end

      assert {:error, :ambiguous_provider_outcome, []} =
               Completion.complete(client, "Synthetic", %{"type" => "object"}, fn _ -> :ok end,
                 dispatch_hook: hook,
                 transient_retries: 2,
                 uncertain_transport_errors: true
               )

      assert_received {:after, %{result: %{"status" => "unknown"}}}
      refute_received {:after, _}
    end
  end
end

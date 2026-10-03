defmodule FountWeb.ImportAssessmentDefaultTest do
  use FountWeb.ConnCase, async: false

  setup do
    original = Application.fetch_env!(:fount_web, :semantic_assessment)

    Application.put_env(:fount_web, :semantic_assessment,
      mode: :deterministic_fixture,
      client_factory: {FountWeb.SemanticFixtureAdapter, :client, []}
    )

    on_exit(fn -> Application.put_env(:fount_web, :semantic_assessment, original) end)
    :ok
  end

  test "actual import preview defaults to assessment", %{conn: conn} do
    view = preview(conn)
    assert has_element?(view, "input[name='project[assess_source]'][checked]")
  end

  test "saved opt-out remains unchecked on actual import preview", %{conn: conn} do
    assert {:ok, _} =
             FountWeb.Store.put_owner_preferences(Fount.Repo, "test-owner", %{
               "semantic_assessment_default" => false
             })

    view = preview(conn)
    assert has_element?(view, "input[name='project[assess_source]']")
    refute has_element?(view, "input[name='project[assess_source]'][checked]")
  end

  defp preview(conn) do
    {:ok, view, _} = conn |> FountWeb.ConnCase.login() |> live("/")

    upload =
      file_input(view, "form[phx-submit='preview_import']", :screenplay, [
        %{
          name: "scene.fountain",
          content: "INT. ROOM - DAY\n\nEVAN\nHello.\n",
          type: "text/plain"
        }
      ])

    render_upload(upload, "scene.fountain")
    view |> element("form[phx-submit='preview_import']") |> render_submit()
    view
  end
end

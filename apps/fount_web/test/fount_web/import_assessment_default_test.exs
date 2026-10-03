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

    assert has_element?(
             view,
             "select[name='project[assess_source]'] option[value='true'][selected]"
           )
  end

  test "saved opt-out remains selected on actual import preview", %{conn: conn} do
    assert {:ok, _} =
             FountWeb.Store.put_owner_preferences(Fount.Repo, "test-owner", %{
               "semantic_assessment_default" => false
             })

    view = preview(conn)
    assert has_element?(view, "select[name='project[assess_source]']")

    assert has_element?(
             view,
             "select[name='project[assess_source]'] option[value='false'][selected]"
           )

    refute has_element?(
             view,
             "select[name='project[assess_source]'] option[value='true'][selected]"
           )
  end

  test "all source groups are visible and pagination is an explicit choice", %{conn: conn} do
    source =
      "INT. ROOM - DAY\n\n" <>
        Enum.map_join(1..26, "\n\n", &"PERSON #{&1}\nHello.")

    assert {:ok, %{project: project}} =
             FountWeb.Launch.create_project("test-owner", %{
               "kind" => "import",
               "title" => "All groups",
               "source" => source
             })

    {:ok, view, _} = conn |> FountWeb.ConnCase.login() |> live("/p/#{project["key"]}/cast")
    assert has_element?(view, "#unverified-source-cues")
    assert group_count(view) == 26

    view
    |> element("button[phx-click='cast_page'][phx-value-direction='paged']")
    |> render_click()

    assert group_count(view) == 20
    view |> element("button[phx-click='cast_page'][phx-value-direction='next']") |> render_click()
    assert group_count(view) == 6
    view |> element("button[phx-click='cast_page'][phx-value-direction='all']") |> render_click()
    assert group_count(view) == 26
  end

  test "queued assessment shows progress and reading refreshes to failure", %{conn: conn} do
    assert {:ok, %{project: project}} =
             FountWeb.Launch.create_project("test-owner", %{
               "kind" => "import",
               "title" => "Progress",
               "source" => "INT. ROOM - DAY\n\nEVAN\nHello.\n"
             })

    assert {:ok, %{assessment: assessment}} =
             FountWeb.Launch.assess_project("test-owner", project["id"], %{
               "command_id" => Fount.ID.v4()
             })

    conn = FountWeb.ConnCase.login(conn)
    {:ok, cast, _} = live(conn, "/p/#{project["key"]}/cast")
    assert has_element?(cast, "#semantic-assessment-status .ui-state__spinner")
    {:ok, reading, _} = live(conn, "/p/#{project["key"]}")
    assert has_element?(reading, "#import-assessment-progress .ui-state__spinner")

    assert :ok =
             FountWeb.SemanticStore.update_assessment_status(
               Fount.Repo,
               "test-owner",
               assessment["id"],
               "failed",
               :provider_unavailable
             )

    send(reading.pid, :refresh_import_assessment)
    assert render(reading) =~ "Cast and location assessment failed"
    refute has_element?(reading, "#import-assessment-progress .ui-state__spinner")
  end

  defp group_count(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".source-cue-group")
    |> LazyHTML.to_tree()
    |> length()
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

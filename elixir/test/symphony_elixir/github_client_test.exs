defmodule SymphonyElixir.GitHubClientTest do
  use SymphonyElixir.TestSupport

  use Plug.Router

  alias SymphonyElixir.GitHub.Client

  plug(:match)
  plug(:dispatch)

  get "/user" do
    send_json(conn, github_response(:user, conn))
  end

  get "/repos/:_owner/:_repo/issues" do
    send_json(conn, github_response(:issues, conn))
  end

  get "/repos/:_owner/:_repo/issues/:issue_id" do
    send_json(conn, github_response({:issue, issue_id}, conn))
  end

  post "/repos/:_owner/:_repo/issues/:issue_id/comments" do
    {:ok, _body, conn} = Plug.Conn.read_body(conn)
    send_json(conn, github_response({:comment, issue_id}, conn))
  end

  patch "/repos/:_owner/:_repo/issues/:issue_id" do
    {:ok, _body, conn} = Plug.Conn.read_body(conn)
    send_json(conn, github_response({:patch, issue_id}, conn))
  end

  match _ do
    send_resp(conn, 404, "")
  end

  setup do
    github_request_fun = Application.get_env(:symphony_elixir, :github_request_fun)
    github_test_responses = Application.get_env(:symphony_elixir, :github_test_responses)

    on_exit(fn ->
      if is_nil(github_request_fun) do
        Application.delete_env(:symphony_elixir, :github_request_fun)
      else
        Application.put_env(:symphony_elixir, :github_request_fun, github_request_fun)
      end

      if is_nil(github_test_responses) do
        Application.delete_env(:symphony_elixir, :github_test_responses)
      else
        Application.put_env(:symphony_elixir, :github_test_responses, github_test_responses)
      end
    end)

    :ok
  end

  test "fetch_candidate_issues normalizes GitHub issues and excludes pull requests" do
    write_github_workflow!(tracker_assignee: "octocat", tracker_plugin_config: labels_plugin_config())

    Application.put_env(:symphony_elixir, :github_request_fun, fn method, url, _headers, body ->
      send(self(), {:github_request, method, url, body})

      {:ok,
       %{
         status: 200,
         body: [
           %{
             "number" => 12,
             "title" => "Implement plugin",
             "body" => "Need GitHub polling",
             "state" => "open",
             "html_url" => "https://github.com/openai/symphony/issues/12",
             "assignees" => [%{"login" => "octocat"}],
             "labels" => [%{"name" => "Symphony"}, %{"name" => "Agent"}],
             "created_at" => "2026-03-10T12:00:00Z",
             "updated_at" => "2026-03-11T12:00:00Z"
           },
           %{
             "number" => 13,
             "title" => "Pull request masquerading as issue",
             "state" => "open",
             "pull_request" => %{"url" => "https://api.github.com/repos/openai/symphony/pulls/13"}
           }
         ]
       }}
    end)

    assert {:ok, [issue]} = Client.fetch_candidate_issues()
    assert_receive {:github_request, :get, url, nil}
    assert url =~ "/repos/openai/symphony/issues"
    assert url =~ "state=open"
    assert url =~ "labels=symphony"
    assert url =~ "assignee=octocat"
    assert issue.id == "12"
    assert issue.identifier == "#12"
    assert issue.state == "open"
    assert issue.title == "Implement plugin"
    assert issue.description == "Need GitHub polling"
    assert issue.url == "https://github.com/openai/symphony/issues/12"
    assert issue.labels == ["symphony", "agent"]
    assert issue.assignee_id == "octocat"
    assert issue.assigned_to_worker == true
    assert %DateTime{} = issue.created_at
    assert %DateTime{} = issue.updated_at
  end

  test "fetch_candidate_issues resolves assignee me through the viewer endpoint" do
    write_github_workflow!(tracker_assignee: "me", tracker_plugin_config: repo_plugin_config())

    Application.put_env(:symphony_elixir, :github_test_responses, %{
      :user => {200, %{"login" => "OctoCat"}},
      :issues =>
        {200,
         [
           %{
             "number" => 22,
             "title" => "Assigned issue",
             "state" => "open",
             "html_url" => "https://github.com/openai/symphony/issues/22",
             "assignees" => [%{"login" => "octocat"}],
             "labels" => []
           }
         ]}
    })

    port = free_port()
    start_supervised!({Bandit, plug: __MODULE__, port: port})

    write_github_workflow!(
      tracker_assignee: "me",
      tracker_endpoint: "http://127.0.0.1:#{port}",
      tracker_plugin_config: repo_plugin_config()
    )

    Application.delete_env(:symphony_elixir, :github_request_fun)

    assert {:ok, [issue]} = Client.fetch_candidate_issues()
    assert issue.id == "22"
  end

  test "fetch_candidate_issues returns an error when the viewer login is missing" do
    write_github_workflow!(tracker_assignee: "me")

    Application.put_env(:symphony_elixir, :github_request_fun, fn :get, url, _headers, nil ->
      send(self(), {:github_request, url})
      {:ok, %{status: 200, body: %{}}}
    end)

    assert {:error, :missing_github_viewer_identity} = Client.fetch_candidate_issues()
    assert_receive {:github_request, url}
    assert url =~ "/user"
  end

  test "fetch_candidate_issues validates required tracker configuration" do
    write_github_workflow!(tracker_api_token: nil)
    assert {:error, :missing_github_api_token} = Client.fetch_candidate_issues()

    write_github_workflow!(tracker_plugin_config: %{"repo" => "symphony"})
    assert {:error, :missing_github_repo_owner} = Client.fetch_candidate_issues()

    write_github_workflow!(tracker_plugin_config: %{"owner" => "openai"})
    assert {:error, :missing_github_repo_name} = Client.fetch_candidate_issues()
  end

  test "fetch_issues_by_states returns empty when no valid GitHub states are requested" do
    write_github_workflow!()
    assert {:ok, []} = Client.fetch_issues_by_states(["Done", "Cancelled"])
  end

  test "fetch_issues_by_states dedupes issues across normalized states" do
    write_github_workflow!()

    Process.put(
      :github_request_results,
      [
        {:ok,
         %{
           status: 200,
           body: [
             %{
               "number" => 12,
               "title" => "Existing issue",
               "state" => "open",
               "html_url" => "https://github.com/openai/symphony/issues/12",
               "assignees" => [],
               "labels" => []
             }
           ]
         }}
      ]
    )

    Application.put_env(:symphony_elixir, :github_request_fun, fn method, url, _headers, body ->
      send(self(), {:github_request, method, url, body})

      case Process.get(:github_request_results, []) do
        [result | rest] ->
          Process.put(:github_request_results, rest)
          result

        [] ->
          {:error, :unexpected_request}
      end
    end)

    assert {:ok, [issue]} = Client.fetch_issues_by_states([" OPEN ", "open", "bogus"])
    assert issue.id == "12"
  end

  test "fetch_issues_by_states surfaces invalid payloads and transport failures" do
    write_github_workflow!()

    Application.put_env(:symphony_elixir, :github_request_fun, fn _method, _url, _headers, _body ->
      {:ok, %{status: 200, body: %{}}}
    end)

    assert {:error, :github_unknown_payload} = Client.fetch_issues_by_states(["open"])

    Application.put_env(:symphony_elixir, :github_request_fun, fn _method, _url, _headers, _body ->
      {:error, :econnrefused}
    end)

    assert {:error, {:github_api_request, :econnrefused}} = Client.fetch_issues_by_states(["open"])
  end

  test "fetch_issue_states_by_ids skips missing issues and preserves existing issues" do
    write_github_workflow!()

    Process.put(
      :github_request_results,
      [
        {:ok, %{status: 404, body: %{"message" => "Not Found"}}},
        {:ok,
         %{
           status: 200,
           body: %{
             "number" => 12,
             "title" => "Existing issue",
             "body" => nil,
             "state" => "closed",
             "html_url" => "https://github.com/openai/symphony/issues/12",
             "assignees" => [],
             "labels" => []
           }
         }}
      ]
    )

    Application.put_env(:symphony_elixir, :github_request_fun, fn method, url, _headers, body ->
      send(self(), {:github_request, method, url, body})

      case Process.get(:github_request_results, []) do
        [result | rest] ->
          Process.put(:github_request_results, rest)
          result

        [] ->
          {:error, :unexpected_request}
      end
    end)

    assert {:ok, [issue]} = Client.fetch_issue_states_by_ids(["404", "12", "12"])
    assert issue.id == "12"
    assert issue.state == "closed"
    assert_received {:github_request, :get, url_1, nil}
    assert url_1 =~ "/issues/404"
    assert_received {:github_request, :get, url_2, nil}
    assert url_2 =~ "/issues/12"
  end

  test "fetch_issue_states_by_ids omits pull requests and malformed issues" do
    write_github_workflow!()

    Process.put(
      :github_request_results,
      [
        {:ok, %{status: 200, body: %{"pull_request" => %{}, "number" => 13}}},
        {:ok, %{status: 200, body: "not-a-map"}}
      ]
    )

    Application.put_env(:symphony_elixir, :github_request_fun, fn _method, _url, _headers, _body ->
      case Process.get(:github_request_results, []) do
        [result | rest] ->
          Process.put(:github_request_results, rest)
          result

        [] ->
          {:error, :unexpected_request}
      end
    end)

    assert {:ok, []} = Client.fetch_issue_states_by_ids(["13", "bogus"])
  end

  test "create_comment accepts map responses and treats other bodies as failures" do
    write_github_workflow!()

    Application.put_env(:symphony_elixir, :github_request_fun, fn :post, _url, _headers, body ->
      send(self(), {:github_request_body, body})
      {:ok, %{status: 200, body: %{"id" => 1}}}
    end)

    assert :ok = Client.create_comment("12", "hello")
    assert_receive {:github_request_body, %{"body" => "hello"}}

    Application.put_env(:symphony_elixir, :github_request_fun, fn :post, _url, _headers, _body ->
      {:ok, %{status: 200, body: "ok"}}
    end)

    assert {:error, :comment_create_failed} = Client.create_comment("12", "hello")
  end

  test "update_issue_state handles success, mismatched responses, invalid states, and API errors" do
    write_github_workflow!()

    Application.put_env(:symphony_elixir, :github_request_fun, fn :patch, _url, _headers, body ->
      send(self(), {:github_request_body, body})
      {:ok, %{status: 200, body: %{"state" => "closed"}}}
    end)

    assert :ok = Client.update_issue_state("12", "closed")
    assert_receive {:github_request_body, %{"state" => "closed"}}

    Application.put_env(:symphony_elixir, :github_request_fun, fn :patch, _url, _headers, _body ->
      {:ok, %{status: 200, body: %{"state" => "open"}}}
    end)

    assert {:error, :issue_update_failed} = Client.update_issue_state("12", "closed")
    assert {:error, :state_not_found} = Client.update_issue_state("12", "Done")

    Application.put_env(:symphony_elixir, :github_request_fun, fn :patch, _url, _headers, _body ->
      {:ok, %{status: 500, body: %{}}}
    end)

    assert {:error, {:github_api_status, 500}} = Client.update_issue_state("12", "open")
  end

  test "default HTTP requests work for GET, POST, and PATCH without an override request function" do
    write_github_workflow!()

    Application.put_env(:symphony_elixir, :github_test_responses, %{
      :issues =>
        {200,
         [
           %{
             "number" => 33,
             "title" => "HTTP issue",
             "body" => "from bandit",
             "state" => "open",
             "html_url" => "https://github.com/openai/symphony/issues/33",
             "assignees" => [],
             "labels" => []
           }
         ]},
      {:comment, "33"} => {200, %{"id" => 99}},
      {:patch, "33"} => {200, %{"state" => "closed"}}
    })

    port = free_port()
    start_supervised!({Bandit, plug: __MODULE__, port: port})

    write_github_workflow!(
      tracker_endpoint: "http://127.0.0.1:#{port}",
      tracker_plugin_config: repo_plugin_config()
    )

    Application.delete_env(:symphony_elixir, :github_request_fun)

    assert {:ok, [issue]} = Client.fetch_issues_by_states(["open"])
    assert issue.id == "33"
    assert :ok = Client.create_comment("33", "ship it")
    assert :ok = Client.update_issue_state("33", "closed")
  end

  defp write_github_workflow!(overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        [
          tracker_kind: "github",
          tracker_api_token: "github-token",
          tracker_project_slug: nil,
          tracker_plugin_config: repo_plugin_config(),
          tracker_active_states: ["open"],
          tracker_terminal_states: ["closed"]
        ],
        overrides
      )
    )
  end

  defp repo_plugin_config do
    %{"owner" => "openai", "repo" => "symphony"}
  end

  defp labels_plugin_config do
    Map.put(repo_plugin_config(), "labels", ["symphony"])
  end

  defp github_response(key, _conn) do
    Application.get_env(:symphony_elixir, :github_test_responses, %{})
    |> Map.get(key, {404, %{"message" => "Not Found"}})
  end

  defp send_json(conn, {status, body}) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end

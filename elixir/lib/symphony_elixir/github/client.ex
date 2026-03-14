defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  Thin GitHub Issues REST client for polling candidate issues.
  """

  require Logger

  alias SymphonyElixir.{Config, Linear.Issue}

  @issue_page_size 100
  @github_api_version "2022-11-28"
  @receive_timeout 30_000

  @type request_fun ::
          (atom(), String.t(), [{String.t(), String.t()}], map() | nil ->
             {:ok, %{status: integer(), body: term()}} | {:error, term()})

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    fetch_tracker_issues(fn tracker, assignee_filter ->
      fetch_issues_for_states(tracker.active_states, assignee_filter)
    end)
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    with {:ok, _tracker} <- tracker_settings() do
      fetch_issues_for_states(state_names, nil)
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    fetch_tracker_issues(fn tracker, assignee_filter ->
      issue_ids
      |> Enum.uniq()
      |> Enum.reduce_while({:ok, []}, fn issue_id, {:ok, acc} ->
        accumulate_issue_state(acc, fetch_issue_by_id(tracker, issue_id, assignee_filter))
      end)
      |> reverse_issue_result()
    end)
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with {:ok, tracker} <- tracker_settings(),
         {:ok, payload} <-
           request(
             tracker,
             :post,
             issue_path(tracker, issue_id) <> "/comments",
             %{"body" => body}
           ),
         %{} <- payload do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :comment_create_failed}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, tracker} <- tracker_settings(),
         {:ok, github_state} <- github_state_name(state_name),
         {:ok, payload} <-
           request(tracker, :patch, issue_path(tracker, issue_id), %{"state" => github_state}),
         ^github_state <- Map.get(payload, "state") do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :issue_update_failed}
    end
  end

  defp tracker_settings do
    tracker = Config.settings!().tracker

    cond do
      not is_binary(tracker.api_key) ->
        {:error, :missing_github_api_token}

      not is_binary(plugin_value(tracker, "owner")) ->
        {:error, :missing_github_repo_owner}

      not is_binary(plugin_value(tracker, "repo")) ->
        {:error, :missing_github_repo_name}

      true ->
        {:ok, tracker}
    end
  end

  defp fetch_tracker_issues(fetch_fun) when is_function(fetch_fun, 2) do
    with {:ok, tracker} <- tracker_settings(),
         {:ok, assignee_filter} <- routing_assignee_filter() do
      fetch_fun.(tracker, assignee_filter)
    end
  end

  defp fetch_issues_for_states(state_names, assignee_filter) do
    normalized_states =
      state_names
      |> Enum.map(&normalize_github_state/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case normalized_states do
      [] ->
        {:ok, []}

      states ->
        states
        |> Enum.reduce_while({:ok, []}, fn state_name, {:ok, acc} ->
          accumulate_state_issues(acc, fetch_issues_for_state(state_name, assignee_filter))
        end)
        |> dedupe_issue_result()
    end
  end

  defp fetch_issues_for_state(state_name, assignee_filter) do
    do_fetch_issues_for_state(state_name, assignee_filter, 1, [])
  end

  defp do_fetch_issues_for_state(state_name, assignee_filter, page, acc) do
    with {:ok, tracker} <- tracker_settings(),
         {:ok, payload} <-
           request(
             tracker,
             :get,
             "/repos/#{plugin_value(tracker, "owner")}/#{plugin_value(tracker, "repo")}/issues",
             nil,
             query: issue_query_params(state_name, assignee_filter, tracker, page)
           ),
         {:ok, issues} <- decode_issue_list(payload, assignee_filter) do
      updated_acc = acc ++ issues

      if length(payload) < @issue_page_size do
        {:ok, updated_acc}
      else
        do_fetch_issues_for_state(state_name, assignee_filter, page + 1, updated_acc)
      end
    end
  end

  defp fetch_issue_by_id(tracker, issue_id, assignee_filter) do
    case request(tracker, :get, issue_path(tracker, issue_id), nil, allow_404: true) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, payload} ->
        case normalize_issue(payload, assignee_filter) do
          %Issue{} = issue -> {:ok, issue}
          nil -> {:ok, nil}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request(tracker, method, path, body, opts \\ []) do
    request_fun = Application.get_env(:symphony_elixir, :github_request_fun, &default_request/4)
    url = build_url(tracker.endpoint, path, Keyword.get(opts, :query, %{}))
    allow_404 = Keyword.get(opts, :allow_404, false)

    with {:ok, headers} <- request_headers(tracker.api_key),
         {:ok, response} <- request_fun.(method, url, headers, body) do
      case response.status do
        status when status in 200..299 ->
          {:ok, response.body}

        404 when allow_404 ->
          {:ok, nil}

        status ->
          Logger.error("GitHub API request failed status=#{status} path=#{path}")
          {:error, {:github_api_status, status}}
      end
    else
      {:error, reason} ->
        Logger.error("GitHub API request failed: #{inspect(reason)}")
        {:error, {:github_api_request, reason}}
    end
  end

  defp default_request(method, url, headers, nil) do
    Req.request(method: method, url: url, headers: headers, receive_timeout: @receive_timeout)
  end

  defp default_request(method, url, headers, body) when is_map(body) do
    Req.request(method: method, url: url, headers: headers, json: body, receive_timeout: @receive_timeout)
  end

  defp request_headers(api_key) when is_binary(api_key) do
    {:ok,
     [
       {"accept", "application/vnd.github+json"},
       {"authorization", "Bearer #{api_key}"},
       {"user-agent", "symphony-elixir"},
       {"x-github-api-version", @github_api_version}
     ]}
  end

  defp build_url(endpoint, path, query_params) do
    endpoint = String.trim_trailing(endpoint, "/")
    query = encode_query(query_params)

    case query do
      "" -> endpoint <> path
      encoded -> endpoint <> path <> "?" <> encoded
    end
  end

  defp encode_query(query_params) when query_params in [%{}, []], do: ""

  defp encode_query(query_params) when is_map(query_params) do
    query_params
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map(fn {key, value} -> {key, to_string(value)} end)
    |> URI.encode_query()
  end

  defp decode_issue_list(payload, assignee_filter) when is_list(payload) do
    issues =
      payload
      |> Enum.map(&normalize_issue(&1, assignee_filter))
      |> Enum.reject(&is_nil/1)

    {:ok, issues}
  end

  defp decode_issue_list(_payload, _assignee_filter), do: {:error, :github_unknown_payload}

  defp normalize_issue(%{"pull_request" => _pull_request}, _assignee_filter), do: nil

  defp normalize_issue(%{} = issue, assignee_filter) do
    number = issue["number"]
    assignees = Map.get(issue, "assignees", [])

    %Issue{
      id: issue_number(number),
      identifier: issue_identifier(number),
      title: issue["title"],
      description: issue["body"],
      priority: nil,
      state: normalize_github_state(issue["state"]),
      branch_name: nil,
      url: issue["html_url"],
      assignee_id: primary_assignee_login(assignees),
      labels: normalize_labels(issue["labels"]),
      blocked_by: [],
      assigned_to_worker: assigned_to_worker?(assignees, assignee_filter),
      created_at: parse_datetime(issue["created_at"]),
      updated_at: parse_datetime(issue["updated_at"])
    }
  end

  defp normalize_issue(_issue, _assignee_filter), do: nil

  defp routing_assignee_filter do
    case Config.settings!().tracker.assignee do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      assignee ->
        build_assignee_filter(assignee)
    end
  end

  defp build_assignee_filter("me") do
    with {:ok, tracker} <- tracker_settings(),
         {:ok, payload} <- request(tracker, :get, "/user", nil),
         login when is_binary(login) <- Map.get(payload, "login") do
      {:ok, String.downcase(login)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :missing_github_viewer_identity}
    end
  end

  defp build_assignee_filter(assignee) when is_binary(assignee) do
    normalized = assignee |> String.trim() |> String.downcase()
    if normalized == "", do: {:ok, nil}, else: {:ok, normalized}
  end

  defp build_assignee_filter(_assignee), do: {:ok, nil}

  defp assigned_to_worker?(_assignees, nil), do: true

  defp assigned_to_worker?(assignees, assignee_filter) when is_list(assignees) do
    Enum.any?(assignees, fn
      %{"login" => login} when is_binary(login) -> String.downcase(login) == assignee_filter
      _ -> false
    end)
  end

  defp assigned_to_worker?(_assignees, _assignee_filter), do: false

  defp issue_query_params(state_name, assignee_filter, tracker, page) do
    labels =
      case plugin_value(tracker, "labels") do
        labels when is_list(labels) -> Enum.join(labels, ",")
        labels when is_binary(labels) -> labels
        _ -> nil
      end

    %{
      "direction" => "asc",
      "page" => page,
      "per_page" => @issue_page_size,
      "sort" => "created",
      "state" => state_name,
      "labels" => labels,
      "assignee" => assignee_filter
    }
  end

  defp plugin_value(tracker, key) do
    case tracker.plugin_config do
      %{} = plugin_config ->
        normalize_plugin_value(Map.get(plugin_config, key))

      _ ->
        nil
    end
  end

  defp normalize_plugin_value(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_plugin_value(value), do: value

  defp issue_path(tracker, issue_id) do
    owner = plugin_value(tracker, "owner")
    repo = plugin_value(tracker, "repo")
    "/repos/#{owner}/#{repo}/issues/#{issue_id}"
  end

  defp github_state_name(state_name) do
    case normalize_github_state(state_name) do
      normalized when normalized in ["open", "closed"] -> {:ok, normalized}
      _ -> {:error, :state_not_found}
    end
  end

  defp normalize_github_state(state_name) when is_binary(state_name) do
    case String.downcase(String.trim(state_name)) do
      "open" -> "open"
      "closed" -> "closed"
      _ -> nil
    end
  end

  defp normalize_github_state(_state_name), do: nil

  defp normalize_labels(labels) when is_list(labels) do
    labels
    |> Enum.flat_map(fn
      %{"name" => name} when is_binary(name) -> [String.downcase(name)]
      _ -> []
    end)
  end

  defp normalize_labels(_labels), do: []

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil

  defp primary_assignee_login(assignees) when is_list(assignees) do
    assignees
    |> Enum.find_value(fn
      %{"login" => login} when is_binary(login) -> login
      _ -> nil
    end)
  end

  defp primary_assignee_login(_assignees), do: nil

  defp issue_number(number) when is_integer(number), do: Integer.to_string(number)
  defp issue_number(number) when is_binary(number), do: number
  defp issue_number(_number), do: nil

  defp issue_identifier(number) when is_integer(number), do: "##{number}"
  defp issue_identifier(number) when is_binary(number), do: "##{number}"
  defp issue_identifier(_number), do: nil

  defp dedupe_issues(issues) when is_list(issues) do
    {deduped, _seen} =
      Enum.reduce(issues, {[], MapSet.new()}, fn
        %Issue{id: issue_id} = issue, {acc, seen} when is_binary(issue_id) ->
          if MapSet.member?(seen, issue_id) do
            {acc, seen}
          else
            {[issue | acc], MapSet.put(seen, issue_id)}
          end

        _issue, acc ->
          acc
      end)

    Enum.reverse(deduped)
  end

  defp accumulate_issue_state(acc, {:ok, nil}), do: {:cont, {:ok, acc}}
  defp accumulate_issue_state(acc, {:ok, %Issue{} = issue}), do: {:cont, {:ok, [issue | acc]}}
  defp accumulate_issue_state(_acc, {:error, reason}), do: {:halt, {:error, reason}}

  defp reverse_issue_result({:ok, issues}), do: {:ok, Enum.reverse(issues)}
  defp reverse_issue_result({:error, reason}), do: {:error, reason}

  defp accumulate_state_issues(acc, {:ok, issues}), do: {:cont, {:ok, acc ++ issues}}
  defp accumulate_state_issues(_acc, {:error, reason}), do: {:halt, {:error, reason}}

  defp dedupe_issue_result({:ok, issues}), do: {:ok, dedupe_issues(issues)}
  defp dedupe_issue_result({:error, reason}), do: {:error, reason}
end

defmodule Clawswap.ClaudeWebUnitTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Clawswap.ClaudeWeb

  setup do
    start_supervised!(ClaudeWeb)
    :ok
  end

  defp api(method, path, body \\ nil, headers \\ []) do
    conn = conn(method, path, body && JSON.encode!(body))
    conn = Enum.reduce(headers, %{conn | host: "127.0.0.1", port: 27390}, fn {k, v}, c -> put_req_header(c, k, v) end)
    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn
    conn = ClawswapWeb.Api.call(conn, [])
    {conn.status, conn.resp_body && JSON.decode!(conn.resp_body)}
  end

  # Stands in for the extension: takes each command and answers it as `answer` says.
  defp extension(answer) do
    me = self()

    pid =
      spawn_link(fn ->
        :ok = ClaudeWeb.listen()
        send(me, :listening)

        Stream.repeatedly(fn ->
          receive do
            {:claude_command, %{id: id, op: op}} ->
              send(me, {:command, op})
              ClaudeWeb.done(id, answer.(op))
          end
        end)
        |> Stream.run()
      end)

    assert_receive :listening
    pid
  end

  test "with no extension, the keys say so" do
    assert {:error, "No Firefox extension connected" <> _} = ClaudeWeb.status()
    assert {:error, "No Firefox extension connected" <> _} = ClaudeWeb.voice()
    assert {422, %{"error" => "No Firefox extension connected" <> _}} = api(:post, "/claude/send", %{})
  end

  test "passes the keys' commands to the extension and its answers back" do
    extension(fn
      "voice" -> {:ok, %{"listening" => true}}
      "screenshot" -> {:error, "No prompt box in the Claude Code tab"}
      _ -> {:ok, %{}}
    end)

    assert {:ok, %{"listening" => true}} = ClaudeWeb.voice()
    assert_received {:command, "voice"}
    assert {:ok, _} = ClaudeWeb.submit()
    assert_received {:command, "send"}
    assert {200, %{}} = api(:post, "/claude/clear", %{})
    assert_received {:command, "clear"}
    assert {200, _} = api(:post, "/claude/focus", %{})
    assert_received {:command, "focus"}
    assert {200, _} = api(:post, "/claude/next", %{})
    assert_received {:command, "next_thread"}
    assert {200, _} = api(:post, "/claude/previous", %{})
    assert_received {:command, "previous_thread"}
    assert {200, _} = api(:post, "/claude/orchestrator", %{})
    assert_received {:command, "orchestrator"}
    assert {200, _} = api(:post, "/claude/threads", %{})
    assert_received {:command, "threads"}
    assert {422, %{"error" => "No prompt box in the Claude Code tab"}} = api(:post, "/claude/screenshot", %{})
  end

  test "the extension's reports make the keys' status, with the PR a merge would merge" do
    ClaudeWeb.report(%{"claude" => %{"title" => "Fix", "url" => "https://claude.ai/code/session_7"}, "app" => %{"title" => "Shop"}, "listening" => true})
    view = %{branches: [%{branch: "claude/x", pr: %{number: 4, title: "X", claude: "https://claude.ai/code/session_7"}}]}

    assert %{listening: true, app: %{"title" => "Shop"}, pr: %{number: 4, project: "p"}} = ClaudeWeb.status(ClaudeWeb, views: [{%{id: "p"}, view}])
  end

  test "merge merges the PR whose link names the tab's session, else asks the page to press Merge" do
    extension(fn "click_merge" -> {:ok, %{"clicked" => "Merge pull request"}} end)
    ClaudeWeb.report(%{"claude" => %{"url" => "https://claude.ai/code/session_abc123"}})
    view = %{branches: [%{branch: "claude/x", pr: %{number: 7, title: "X", claude: "https://claude.ai/code/session_abc123"}}]}
    me = self()

    request = fn :put, url, _headers, body ->
      send(me, {:put, url, JSON.decode!(body)})
      {:ok, 200, [], ~s({"merged": true})}
    end

    assert {:ok, %{merged: 7, method: "squash"}} =
             ClaudeWeb.merge(ClaudeWeb, views: [{%{id: "p", root: "/x"}, view}], request: request, token: "t", repo: "me/x")

    assert_received {:put, "https://api.github.com/repos/me/x/pulls/7/merge", %{"merge_method" => "squash"}}
    refute_received {:command, "click_merge"}

    assert {:ok, %{"clicked" => "Merge pull request"}} = ClaudeWeb.merge(ClaudeWeb, views: [])
    assert_received {:command, "click_merge"}
  end

  test "the extension's paths take its moz-extension origin, and no page's" do
    ext = [{"origin", "moz-extension://8c1d6f0e-1234"}]
    assert {200, _} = api(:post, "/claude/extension/report", %{claude: nil, app: nil, listening: false}, ext)
    assert {403, _} = api(:post, "/claude/extension/report", %{}, [{"origin", "http://localhost:4000"}])
    assert {403, _} = api(:post, "/claude/send", %{}, ext)
    assert {403, _} = api(:post, "/claude/send", %{}, [{"origin", "http://127.0.0.1:27390"}])
  end

  test "streams the commands to the extension as Server-Sent Events" do
    Application.put_env(:clawswap, :events_beat_ms, 100)
    on_exit(fn -> Application.delete_env(:clawswap, :events_beat_ms) end)
    conn = %{conn(:get, "/claude/extension/events") | host: "127.0.0.1", port: 27390} |> put_req_header("origin", "moz-extension://x")
    stream = Task.async(fn -> ClawswapWeb.Api.call(conn, []) end)
    Process.sleep(200)

    press = Task.async(fn -> ClaudeWeb.voice() end)
    Process.sleep(200)
    # The stream ends with the daemon.
    stop_supervised!(ClaudeWeb)
    Task.await(press)
    conn = Task.await(stream, 5000)

    assert get_resp_header(conn, "content-type") == ["text/event-stream"]
    hash = Clawswap.Firefox.hash()

    assert [%{"op" => "hello", "files" => ^hash}, %{"id" => 1, "op" => "voice"}] =
             for("data: " <> json <- String.split(conn.resp_body, "\n\n", trim: true), do: JSON.decode!(json))
  end

  test "a tab and a PR's link name the same session by its session or thread id" do
    assert ClaudeWeb.same_session?("https://claude.ai/code/session_01AbC", "https://claude.ai/code/session_01AbC")
    assert ClaudeWeb.same_session?("https://claude.ai/code/project/chan_1?thread=cmsg_9Xy", "https://claude.ai/code/project/chan_1?thread=cmsg_9Xy&x=1")
    refute ClaudeWeb.same_session?("https://claude.ai/code/session_01AbC", "https://claude.ai/code/session_01AbD")
    refute ClaudeWeb.same_session?("https://claude.ai/code/session_1", nil)
  end

  test "merges with the first method the repo allows, and says why GitHub wouldn't" do
    pr = %{project: %{id: "p", root: "/x"}, number: 4}
    me = self()

    request = fn :put, _url, _headers, body ->
      method = JSON.decode!(body)["merge_method"]
      send(me, {:tried, method})
      if method == "merge", do: {:ok, 200, [], "{}"}, else: {:ok, 405, [], ~s({"message": "Squash merges are not allowed on this repository."})}
    end

    assert {:ok, %{merged: 4, method: "merge"}} = ClaudeWeb.merge_pr(pr, request: request, token: "t", repo: "me/x")
    assert_received {:tried, "squash"}

    blocked = fn :put, _, _, _ -> {:ok, 405, [], ~s({"message": "Pull Request is not mergeable"})} end
    assert {:error, "#4: Pull Request is not mergeable"} = ClaudeWeb.merge_pr(pr, request: blocked, token: "t", repo: "me/x")
  end
end

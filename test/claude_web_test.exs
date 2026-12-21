defmodule Clawswap.ClaudeWebUnitTest do
  use ExUnit.Case, async: true

  alias Clawswap.ClaudeWeb

  @prefix "https://claude.ai/code"
  defp tab(url, type \\ "page"), do: %{"type" => type, "url" => url, "webSocketDebuggerUrl" => "ws://x/#{url}"}

  test "picks the Claude Code tab and the app's, most recently used first" do
    targets = [
      tab("chrome://newtab/"),
      tab("https://claude.ai/code/session_1"),
      tab("http://localhost:4000/", "iframe"),
      tab("devtools://devtools/x"),
      tab("http://localhost:4000/cart"),
      tab("https://claude.ai/code/session_2"),
      tab("http://localhost:4000/")
    ]

    assert ClaudeWeb.claude_tab(targets, @prefix)["url"] == "https://claude.ai/code/session_1"
    assert ClaudeWeb.app_tab(targets, @prefix)["url"] == "http://localhost:4000/cart"
    assert ClaudeWeb.claude_tab([tab("https://claude.ai/new")], @prefix) == nil
  end

  test "a tab and a PR's link name the same session by its session or thread id" do
    assert ClaudeWeb.same_session?("https://claude.ai/code/session_01AbC", "https://claude.ai/code/session_01AbC")
    assert ClaudeWeb.same_session?("https://claude.ai/code/project/chan_1?thread=cmsg_9Xy", "https://claude.ai/code/project/chan_1?thread=cmsg_9Xy&x=1")
    refute ClaudeWeb.same_session?("https://claude.ai/code/session_01AbC", "https://claude.ai/code/session_01AbD")
    refute ClaudeWeb.same_session?("https://claude.ai/code/session_1", nil)
  end

  test "finds the PR of the tab's session among the projects" do
    view = %{branches: [%{branch: "main"}, %{branch: "claude/x", pr: %{number: 4, title: "X", claude: "https://claude.ai/code/session_7"}}]}
    assert %{number: 4, branch: "claude/x", project: %{id: "p"}} = ClaudeWeb.pr_for("https://claude.ai/code/session_7", [{%{id: "p"}, view}])
    assert ClaudeWeb.pr_for("https://claude.ai/code/session_8", [{%{id: "p"}, view}]) == nil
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

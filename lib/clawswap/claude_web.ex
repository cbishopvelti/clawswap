defmodule Clawswap.ClaudeWeb do
  @moduledoc """
  Claude Code on the web, driven from Stream Deck keys through clawswap's Firefox extension (firefox/):
  talk into the prompt with Claude's own mic, send it, clear it, type "screenshot" into it, and merge
  the PR the session made.

  The extension, in your everyday Firefox, follows the daemon's `GET /claude/extension/events` and reports
  what it sees (`report/1`: the Claude Code tab used last, the app's tab, whether Claude's mic is on) about
  once a second. A key press becomes a command sent down that stream; the extension does it in the page and
  posts the answer back (`done/2`). Merging is the daemon's own: the PR is found from the Claude Code tab's
  link, among the running projects' PRs, and merged through GitHub's API.

  This is a GenServer the daemon starts. Its functions answer `{:ok, map}` or `{:error, message}`.
  """

  use GenServer

  alias Clawswap.{Git, GitHub, Project, Projects, Watcher}

  # A report older than this means the extension has gone (Firefox closed, the extension off).
  @fresh_ms 5_000
  # How long a command waits for the extension: clear waits for Claude to write out what the mic heard.
  @command_ms 30_000
  @not_connected "No Firefox extension connected (install it from clawswap's firefox/ folder)"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  # The extension's side.

  @doc "Makes the calling process (the extension's event stream) the one commands go to, as `{:claude_command, map}`."
  def listen(server \\ __MODULE__), do: GenServer.call(server, {:listen, self()})

  @doc "The extension's view of Firefox: `%{\"claude\" => ..., \"app\" => ..., \"listening\" => ...}`."
  def report(server \\ __MODULE__, status), do: GenServer.cast(server, {:report, status})

  @doc "The extension's answer to command `id`: `{:ok, map}` or `{:error, message}`."
  def done(server \\ __MODULE__, id, answer), do: GenServer.cast(server, {:done, id, answer})

  # The keys' side.

  @doc """
  For the keys: `%{claude, app, listening, pr}` (the Claude Code tab's title and url, the app's, whether
  Claude's mic is on, and the PR a merge would merge; each nil when there's none), or `{:error, message}`
  when no extension is connected.
  """
  def status(server \\ __MODULE__, opts \\ []) do
    with {:ok, report} <- fresh(server) do
      claude = report["claude"]
      pr = is_map(claude) && pr_for(claude["url"], Keyword.get_lazy(opts, :views, &views/0))

      %{
        claude: claude,
        app: report["app"],
        listening: report["listening"] == true,
        pr: if(pr, do: pr |> Map.take([:number, :title, :branch]) |> Map.put(:project, pr.project.id))
      }
    end
  end

  @doc "Presses Claude's mic button: starts listening, or stops."
  def voice(server \\ __MODULE__), do: command(server, "voice")

  @doc "Presses Claude's Send button."
  def submit(server \\ __MODULE__), do: command(server, "send")

  @doc "Empties the prompt (and stops the mic, dropping what it heard)."
  def clear(server \\ __MODULE__), do: command(server, "clear")

  @doc "Brings the Claude Code tab to the front, with the cursor in the prompt."
  def focus(server \\ __MODULE__), do: command(server, "focus")

  @doc "Puts the cursor in the orchestrator's prompt box (the project's own chat) in the Claude Code tab."
  def orchestrator(server \\ __MODULE__), do: command(server, "orchestrator")

  @doc """
  Shows the project's list of threads in Claude's side panel (beside the orchestrator's chat), going back
  from the open thread to it; pressed again, opens that thread again, or hides the panel with none.
  """
  def threads(server \\ __MODULE__), do: command(server, "threads")

  @doc "Opens the next thread down Claude's thread list."
  def next_thread(server \\ __MODULE__), do: command(server, "next_thread")

  @doc "Opens the thread above in Claude's thread list."
  def previous_thread(server \\ __MODULE__), do: command(server, "previous_thread")

  @doc ~s(Types "screenshot" into the prompt, and Claude takes it from there.)
  def screenshot(server \\ __MODULE__), do: command(server, "screenshot")

  @doc """
  Merges the PR of the Claude Code tab's session: the one a running project lists with that session's link,
  else a branch whose commits name it, through GitHub's API; when none matches, presses the page's own Merge
  button. Options for tests: `views`, `request`, `token`, `repo`.
  """
  def merge(server \\ __MODULE__, opts \\ []) do
    with {:ok, report} <- fresh(server),
         %{"url" => url} <- report["claude"] || {:error, "No Claude Code tab in Firefox"} do
      views = Keyword.get_lazy(opts, :views, &views/0)

      case pr_for(url, views) || pr_from_commits(url, views) do
        %{} = pr -> merge_pr(pr, opts)
        nil -> command(server, "click_merge")
      end
    end
  end

  defp fresh(server) do
    case call(server, :report) do
      {:ok, nil} -> {:error, @not_connected}
      {:ok, {report, at}} -> if now() - at < @fresh_ms, do: {:ok, report}, else: {:error, "The Firefox extension stopped reporting"}
      error -> error
    end
  end

  defp command(server, op) do
    case call(server, {:command, op}, @command_ms + 1000) do
      {:ok, answer} -> answer
      error -> error
    end
  end

  defp call(server, message, timeout \\ 5000) do
    {:ok, GenServer.call(server, message, timeout)}
  catch
    :exit, {:noproc, _} -> {:error, "The clawswap daemon isn't running"}
    :exit, {:timeout, _} -> {:error, "The Firefox extension didn't answer"}
    :exit, _ -> {:error, "The clawswap daemon stopped"}
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Matching a tab to a PR.

  @doc """
  The ids that name a Claude Code session or project thread in a link: its `session_…` and `cmsg_…`
  parts. A tab and a PR's link name the same session when they share one.
  """
  def ids(nil), do: MapSet.new()
  def ids(url), do: Regex.scan(~r/\b(?:session|cmsg)_[A-Za-z0-9]+/, url) |> List.flatten() |> MapSet.new()

  @doc "Whether two links name the same session or thread."
  def same_session?(a, b), do: not MapSet.disjoint?(ids(a), ids(b))

  @doc """
  The PR whose Claude link names the same session as `url`, among `projects` (`[{project, view}]`):
  `%{project, number, title, branch}`, or nil.
  """
  def pr_for(url, projects) do
    Enum.find_value(projects, fn {project, view} ->
      Enum.find_value(view.branches || [], fn b ->
        pr = b[:pr]
        if pr && same_session?(url, pr[:claude]), do: %{project: project, number: pr.number, title: pr.title, branch: b.branch}
      end)
    end)
  end

  # A branch whose newest commits' Claude-Session trailer names the tab's session (a PR whose description
  # has no link).
  defp pr_from_commits(url, views) do
    Enum.find_value(views, fn {project, view} ->
      Enum.find_value(view.branches || [], fn b ->
        pr = b[:pr]

        if pr && same_session?(url, Git.claude_session(project.root, b.branch, project.base)),
          do: %{project: project, number: pr.number, title: pr.title, branch: b.branch}
      end)
    end)
  end

  defp views do
    projects =
      try do
        Projects.list()
      catch
        :exit, _ -> []
      end

    for %{id: id} <- projects, project = Projects.get(id), project != nil do
      view =
        try do
          Watcher.state(Project.via(id, :watcher))
        catch
          :exit, _ -> %{branches: []}
        end

      {project, view}
    end
  end

  @doc """
  Merges `pr` (`%{project, number}`) on GitHub: squash, else a merge commit, else rebase, whichever the
  repo allows. Then the project's watcher looks again. `request` does the request (for tests).
  """
  def merge_pr(pr, opts \\ []) do
    request = Keyword.get(opts, :request, &GitHub.request/4)

    with token when is_binary(token) <- Keyword.get_lazy(opts, :token, &GitHub.token/0) || {:error, "No GitHub token: set GITHUB_TOKEN or gh auth login"},
         repo when is_binary(repo) <-
           Keyword.get_lazy(opts, :repo, fn -> Git.github_repo(pr.project.root) end) || {:error, "#{pr.project.root} has no GitHub origin"},
         {:ok, _} = ok <- merge_with(request, repo, token, pr.number, ["squash", "merge", "rebase"]) do
      unless opts[:request], do: Task.start(fn -> Watcher.refresh(Project.via(pr.project.id, :watcher)) end)
      ok
    end
  end

  defp merge_with(_request, _repo, _token, number, []), do: {:error, "GitHub wouldn't merge ##{number} any way"}

  defp merge_with(request, repo, token, number, [method | rest]) do
    headers = [
      {"accept", "application/vnd.github+json"},
      {"authorization", "Bearer #{token}"},
      {"x-github-api-version", "2022-11-28"},
      {"user-agent", "clawswap"}
    ]

    url = "https://api.github.com/repos/#{repo}/pulls/#{number}/merge"

    case request.(:put, url, headers, JSON.encode!(%{merge_method: method})) do
      {:ok, 200, _, _} ->
        {:ok, %{merged: number, method: method}}

      {:ok, 405, _, body} ->
        message = with({:ok, %{"message" => m}} <- JSON.decode(body), do: m, else: (_ -> ""))
        # 405 is also "not mergeable" (checks, conflicts): only a method the repo turned off tries the next.
        if message =~ ~r/not allowed/i, do: merge_with(request, repo, token, number, rest), else: {:error, "##{number}: #{message}"}

      {:ok, status, _, body} ->
        message = with({:ok, %{"message" => m}} <- JSON.decode(body), do: ": #{m}", else: (_ -> ""))
        {:error, "GitHub answered #{status}#{message}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The server: the extension's stream (the newest, if two Firefox profiles run it), its last report, and
  # the commands waiting for its answer.

  @impl true
  def init(_opts), do: {:ok, %{listener: nil, report: nil, pending: %{}, next: 1}}

  @impl true
  def handle_call({:listen, pid}, _from, s) do
    Process.monitor(pid)
    {:reply, :ok, %{s | listener: pid}}
  end

  def handle_call(:report, _from, s), do: {:reply, s.report, s}
  def handle_call({:command, _op}, _from, %{listener: nil} = s), do: {:reply, {:error, @not_connected}, s}

  def handle_call({:command, op}, from, s) do
    id = s.next
    send(s.listener, {:claude_command, %{id: id, op: op}})
    timer = Process.send_after(self(), {:expired, id}, @command_ms)
    {:noreply, %{s | next: id + 1, pending: Map.put(s.pending, id, {from, timer})}}
  end

  @impl true
  def handle_cast({:report, status}, s) when is_map(status), do: {:noreply, %{s | report: {status, now()}}}
  def handle_cast({:report, _}, s), do: {:noreply, s}

  def handle_cast({:done, id, answer}, s) do
    case Map.pop(s.pending, id) do
      {nil, _} ->
        {:noreply, s}

      {{from, timer}, pending} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, answer)
        {:noreply, %{s | pending: pending}}
    end
  end

  @impl true
  def handle_info({:expired, id}, s) do
    case Map.pop(s.pending, id) do
      {nil, _} ->
        {:noreply, s}

      {{from, _}, pending} ->
        GenServer.reply(from, {:error, "The Firefox extension didn't answer"})
        {:noreply, %{s | pending: pending}}
    end
  end

  def handle_info({:DOWN, _, :process, pid, _}, %{listener: pid} = s), do: {:noreply, %{s | listener: nil, report: nil}}
  def handle_info(_, s), do: {:noreply, s}
end

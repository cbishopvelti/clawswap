defmodule Clawswap.ClaudeWeb do
  @moduledoc """
  Claude Code on the web, driven from Stream Deck keys through clawswap's Firefox extension (firefox/):
  talk into the prompt with Claude's own mic, send it, clear it, and type a key's
  words ("merge", "screenshot", …) into it.

  The extension, in your everyday Firefox, follows the daemon's `GET /claude/extension/events` and reports
  what it sees (`report/1`: the Claude Code tab used last, the app's tab, whether Claude's mic is on) about
  once a second. A key press becomes a command sent down that stream; the extension does it in the page and
  posts the answer back (`done/2`). The daemon adds the PR the tab's session made to the keys' status, found
  from the Claude Code tab's link among the running projects' PRs.

  This is a GenServer the daemon starts. Its functions answer `{:ok, map}` or `{:error, message}`.
  """

  use GenServer

  alias Clawswap.{Project, Projects, Watcher}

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
  Claude's mic is on, and the PR the tab's session made; each nil when there's none), or `{:error, message}`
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

  @doc ~s|Types `words` at the end of the prompt ("merge", "screenshot", …), and Claude takes it from there.|
  def type(server \\ __MODULE__, words) when is_binary(words), do: command(server, "type", %{words: words})

  @doc "Types `words` at the end of the prompt, as `type/2` does, and presses Claude's Send button straight away."
  def type_and_send(server \\ __MODULE__, words) when is_binary(words), do: command(server, "type", %{words: words, send: true})

  defp fresh(server) do
    case call(server, :report) do
      {:ok, nil} -> {:error, @not_connected}
      {:ok, {report, at}} -> if now() - at < @fresh_ms, do: {:ok, report}, else: {:error, "The Firefox extension stopped reporting"}
      error -> error
    end
  end

  defp command(server, op, with \\ %{}) do
    case call(server, {:command, op, with}, @command_ms + 1000) do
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

  # The server: the extension's stream (the newest, if two Firefox profiles run it), its last report, and
  # the commands waiting for its answer.

  @impl true
  def init(_opts), do: {:ok, %{listener: nil, report: nil, pending: %{}, next: 1}}

  @impl true
  def handle_call({:listen, pid}, _from, s) do
    Process.monitor(pid)
    # A command still waiting went to the stream before this one. An extension that reloaded (a daemon with
    # new files tells it to) lost it, so say so now rather than when it expires. It isn't sent again: the old
    # copy may have done it.
    for {_id, {from, timer}} <- s.pending do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, "The Firefox extension restarted before it answered"})
    end

    {:reply, :ok, %{s | listener: pid, pending: %{}}}
  end

  def handle_call(:report, _from, s), do: {:reply, s.report, s}
  def handle_call({:command, _op, _with}, _from, %{listener: nil} = s), do: {:reply, {:error, @not_connected}, s}

  def handle_call({:command, op, with}, from, s) do
    id = s.next
    send(s.listener, {:claude_command, Map.merge(with, %{id: id, op: op})})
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

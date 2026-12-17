defmodule Clawswap.Watcher do
  @moduledoc """
  The watcher that runs in the session's "clawswap" pane: keeps the branch list fresh (GitHub
  webhook through smee.io), and switches branch when a Stream Deck key or a page asks.

  Options: `project` (from `Clawswap.Config`), `servers` (`%{stop: fn name, note, start: fn name}`, and
  optionally `wait_for_port: fn port, ms` for the wait before a switch is done (`:ok`, `{:ok, port}` when the
  server took another, or `:timeout`; `Clawswap.Ports.wait_for_server/3` by default):
  `Clawswap.Zellij.servers/2` in the session, stand-ins in tests), `run_step` (runs one planned step),
  `smee_url` (a smee.io channel of its own) or `shared_smee` (the `Clawswap.SharedSmee` to follow instead),
  `on_change` (called with the public state after every change; the web layer broadcasts it),
  `exit` (restarts the watcher after a switch changed its config), `refresh_git` (false skips git fetch),
  `open_url` (opens a link in the browser; `open_url/1` by default).
  `run_walk` (runs a walkthrough: `Clawswap.Walkthrough.run/3`, or a stand-in in tests),
  `head_ms` (how often it looks whether the checkout moved without clawswap, see `check_head/1`; nil never),
  `group_leader` (`{:log, id}`: the project's `Clawswap.ProjectLog`, in the daemon), `refused_ms` (how long
  a refusal shows; a minute by default).
  """

  use GenServer

  alias Clawswap.{Config, Git, GitHub, Plan, Ports, SharedSmee, Smee, Walkthrough}

  # Without webhooks (or if smee drops a delivery), look anyway this often.
  @fallback_ms 15 * 60_000
  # Webhook deliveries come in bursts (push + pull_request...), so wait a moment and look once.
  @debounce_ms 1500
  # A refused switch or pull (nothing ran) shows this long, like a failed key on the deck, unless what
  # refused it is fixed before then.
  @refused_ms 60_000
  # How often it looks whether HEAD moved without clawswap (a git pull in a shell, another tool's checkout).
  @head_ms 2000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The state the API and the keys show."
  def state(server \\ __MODULE__), do: GenServer.call(server, :state)

  @doc "Looks at GitHub now, and returns the state once that's done."
  def refresh(server \\ __MODULE__), do: GenServer.call(server, {:after_refresh, :state}, :infinity)

  @doc "Switches to a listed branch: `{:ok, state}` once it has started, or `{:error, http_status, message}`."
  def switch_to(server \\ __MODULE__, branch), do: GenServer.call(server, {:after_refresh, {:switch, branch}}, :infinity)

  @doc """
  Pulls the checkout's branch: the same as switching to it, except that it works for any branch on
  origin, and leaves the servers alone when there's nothing new.
  """
  def pull(server \\ __MODULE__), do: GenServer.call(server, {:after_refresh, :pull}, :infinity)

  @doc """
  Runs `save` (the settings page writing the config) unless a switch is running, then restarts the
  watcher so it runs the new config, as after a switch that changed it. `save` returns `{:ok, :saved}`,
  `{:ok, :unchanged}` or `{:error, message}`; so does this.
  """
  def save_config(server \\ __MODULE__, save), do: GenServer.call(server, {:save_config, save}, 30_000)

  @doc """
  Opens the Claude Code thread that made `branch` (the checkout's branch when nil) in the browser: the
  project thread its PR names, else the session in its commits. `{:ok, url}` or `{:error, status, message}`.
  """
  def open_claude(server \\ __MODULE__, branch), do: GenServer.call(server, {:open_claude, branch}, 30_000)

  @doc """
  Follows the smee.io channel at `url` from now on, in place of the one it followed (`clawswap smee`
  saved a new one); with nil, the daemon's shared channel (`Clawswap.SharedSmee`).
  """
  def set_smee(server \\ __MODULE__, url), do: GenServer.call(server, {:set_smee, url}, 30_000)

  @doc "Opens `url` in the default browser, on the machine the watcher runs on."
  def open_url(url) do
    opener = if match?({:unix, :darwin}, :os.type()), do: "open", else: "xdg-open"

    case System.find_executable(opener) do
      nil ->
        {:error, "#{opener} isn't installed"}

      path ->
        {:ok, _} = Task.start(fn -> System.cmd(path, [url], stderr_to_stdout: true) end)
        :ok
    end
  end

  @doc """
  Runs the walkthrough called `name` in a browser on this machine: `{:ok, state}` once it has started
  (follow the state's walk), or `{:error, http_status, message}`.
  """
  def walk(server \\ __MODULE__, name), do: GenServer.call(server, {:walk, name})

  def log(text), do: IO.puts("\e[36m[clawswap]\e[0m #{text}")

  @impl true
  def init(opts) do
    # In the daemon, what this watcher prints goes to its project's log (and pane), not the daemon's.
    with {:log, id} <- opts[:group_leader], log when is_pid(log) <- Clawswap.Project.whereis(id, :log) do
      Process.group_leader(self(), log)
    end

    project = Keyword.fetch!(opts, :project)
    smee_url = opts[:smee_url]
    shared = if(smee_url == nil, do: opts[:shared_smee])

    state = %{
      project: project,
      servers: Keyword.fetch!(opts, :servers),
      run_step: Keyword.fetch!(opts, :run_step),
      on_change: opts[:on_change] || fn _ -> :ok end,
      exit: opts[:exit] || fn code -> System.halt(code) end,
      refresh_git: Keyword.get(opts, :refresh_git, true),
      open_url: opts[:open_url] || (&open_url/1),
      run_walk: opts[:run_walk] || (&Walkthrough.run/3),
      refused_ms: opts[:refused_ms] || @refused_ms,
      # The commit the servers were last started on (or the checkout was on when the watcher started), and
      # a new HEAD seen once, waiting for a second look to show it has settled.
      head: Git.head_or_nil(project.root),
      head_seen: nil,
      busy_paths: Git.busy_paths(project.root),
      pr_cache: nil,
      refreshing: nil,
      again: false,
      # Callers waiting for a refresh that hasn't started yet, and those the running one answers: each
      # is answered by the first refresh that started after it asked, so a burst of webhook deliveries
      # (each starting another refresh) can't keep a switch or pull waiting.
      waiters: [],
      serving: [],
      # The switch a queued one (below) replaced in the view, put back if the queued one is refused unseen.
      queued_over: nil,
      debounce: nil,
      smee: nil,
      smee_url: smee_url,
      # The SharedSmee it follows (when it has no channel of its own).
      shared_smee: opts[:shared_smee],
      shared: nil,
      view: %{
        project: project.name,
        # Its id in the daemon's URLs (/p/<id>/).
        id: project[:id],
        base: project.base,
        current: nil,
        dirty: false,
        branches: [],
        # Whether the list comes from open PRs (a GitHub token was found).
        prs: false,
        # "off" (no channel set), "connecting" (set, not connected yet or lost), "connected".
        webhook: if(smee_url || shared, do: "connecting", else: "off"),
        webhookError: nil,
        refreshedAt: nil,
        error: nil,
        # Why the last git fetch failed (it gave up, or wanted a password), nil when it worked.
        fetchError: nil,
        # Why the branch list is empty (Git.empty_reason/3), nil when it isn't.
        empty: nil,
        # The checkout's branch on origin: how many commits it is ahead of the checkout (nil when the
        # branch isn't on origin).
        upstream: nil,
        # %{target, pull, phase: "running" | "done" | "failed", step, error, notes, at}; queued: true while
        # a switch asked for waits for the refresh it starts with (step "Fetching"); refused: true on one
        # that failed without running (it clears itself, see refuse/4).
        switch: nil,
        # The checkout's walkthroughs, %{name, path, new} (Clawswap.Walkthrough.list/1), and the last one run:
        # %{name, phase: "running" | "passed" | "failed", step, error, at}.
        walkthroughs: [],
        walk: nil
      }
    }

    state =
      cond do
        smee_url ->
          follow_smee(state, smee_url)

        shared ->
          follow_shared(state, shared)

        true ->
          if opts[:quiet] != true, do: log("No smee.io channel set (clawswap smee); looking for new branches every 15 minutes")
          state
      end

    :timer.send_interval(@fallback_ms, :refresh_now)
    head_ms = Keyword.get(opts, :head_ms, @head_ms)
    if project[:follow_checkout] != false and head_ms, do: :timer.send_interval(head_ms, :check_head)
    {:ok, start_refresh(state)}
  end

  @impl true
  def handle_call(:state, _from, state), do: {:reply, state.view, state}

  def handle_call({:set_smee, nil}, _from, state) do
    case state.shared_smee do
      nil ->
        {:reply, {:error, 409, "The daemon has no shared smee.io channel"}, state}

      shared ->
        if state.smee_url, do: log("Following the shared smee.io channel, in place of #{state.smee_url}")
        # Again even when it already does: the shared channel tries adding a webhook it couldn't add before.
        state = state |> stop_smee() |> follow_shared(shared) |> changed()
        {:reply, {:ok, state.view}, state}
    end
  end

  def handle_call({:set_smee, url}, _from, %{smee_url: url} = state), do: {:reply, {:ok, state.view}, state}

  def handle_call({:set_smee, url}, _from, state) do
    log("Following the new smee.io channel #{url}")
    state = state |> stop_smee() |> follow_smee(url) |> changed()
    {:reply, {:ok, state.view}, state}
  end

  def handle_call({:open_claude, branch}, _from, state) do
    branch = if branch in [nil, ""], do: state.view.current && state.view.current.branch, else: branch
    entry = Enum.find(state.view.branches, &(&1.branch == branch))
    url = get_in(entry || %{}, [:pr, :claude]) || (branch && Git.claude_session(state.project.root, branch, state.project.base))

    reply =
      with url when url != nil <- url,
           :ok <- state.open_url.(url) do
        log("Opening #{url} (#{branch})")
        {:ok, url}
      else
        nil -> {:error, 404, "No Claude Code thread found for #{branch || "this checkout"}"}
        {:error, message} -> {:error, 500, message}
      end

    {:reply, reply, state}
  end

  def handle_call({:save_config, _}, _from, %{view: %{switch: %{phase: "running"}}} = state) do
    {:reply, {:error, "A switch is running: save once it's done"}, state}
  end

  def handle_call({:save_config, save}, _from, state) do
    result = save.()

    if result == {:ok, :saved} do
      log("#{state.project.file} saved from the settings page; restarting the watcher")
      # Once the page has its answer.
      Process.send_after(self(), :restart, 500)
    end

    {:reply, result, state}
  end

  def handle_call({:walk, name}, _from, state) do
    view = state.view

    cond do
      match?(%{phase: "running"}, view.walk) ->
        {:reply, {:error, 409, "Already running the #{view.walk.name} walkthrough"}, state}

      running?(view) ->
        {:reply, {:error, 409, "A switch is running: watch once it's done"}, state}

      not Enum.any?(Walkthrough.list(state.project), &(&1.name == name)) ->
        {:reply, {:error, 404, "No walkthrough called #{name}"}, state}

      true ->
        state = changed(put_in(state.view.walk, %{name: name, phase: "running", step: nil, error: nil, at: now()}))
        watcher = self()
        %{project: project, run_walk: run_walk} = state
        update = fn changes -> GenServer.cast(watcher, {:walk, changes}) end

        Task.Supervisor.start_child(
          Clawswap.TaskSupervisor,
          Clawswap.ProjectLog.wrap(fn ->
            log("Walkthrough #{name}")

            case run_walk.(project, name, on_step: &update.(%{step: &1})) do
              :ok ->
                log("Walkthrough #{name} passed")
                update.(%{phase: "passed", step: nil, at: now()})

              {:error, message} ->
                log("Walkthrough #{name} failed: #{message}")
                update.(%{phase: "failed", error: message, at: now()})
            end
          end)
        )

        {:reply, {:ok, state.view}, state}
    end
  end

  def handle_call({:after_refresh, what}, from, state) do
    {:noreply, start_refresh(%{queue(state, what) | waiters: state.waiters ++ [{from, what}]})}
  end

  @impl true
  def handle_cast({:walk, changes}, state) do
    {:noreply, changed(put_in(state.view.walk, Map.merge(state.view.walk, changes)))}
  end

  def handle_cast({:run, changes}, state) do
    {:noreply, changed(put_in(state.view.switch, Map.merge(state.view.switch, changes)))}
  end

  def handle_cast({:run_finished, changed_paths}, state) do
    notes = state.view.switch.notes ++ Plan.notes(state.project.notes, changed_paths)
    Enum.each(notes, &log/1)
    state = changed(put_in(state.view.switch, %{state.view.switch | notes: notes, step: nil}))

    if Enum.any?(changed_paths, state.project.restart) do
      log("#{state.project.file} changed; restarting the watcher")
      state.exit.(75)
    end

    # The run moved HEAD itself: that isn't a move to catch up with.
    state = %{state | head: Git.head_or_nil(state.project.root), head_seen: nil}
    {:noreply, start_refresh(state)}
  end

  defp follow_smee(state, url) do
    {:ok, pid} = Smee.start_link(url: url, owner: self(), log: &log/1)
    %{state | smee: pid, smee_url: url, view: %{state.view | webhook: "connecting", webhookError: nil}}
  end

  defp follow_shared(state, shared) do
    %{webhook: webhook, error: error} = SharedSmee.subscribe(shared, Git.github_repo(state.project.root))
    %{state | shared: shared, smee_url: nil, view: %{state.view | webhook: webhook, webhookError: error}}
  end

  defp stop_smee(%{smee: nil, shared: nil} = state), do: state

  defp stop_smee(%{smee: nil} = state) do
    SharedSmee.unsubscribe(state.shared)
    flush_smee()
    %{state | shared: nil}
  end

  defp stop_smee(state) do
    GenServer.stop(state.smee)
    flush_smee()
    %{state | smee: nil, smee_url: nil}
  end

  # What the old listener sent before it stopped isn't about the new channel.
  defp flush_smee do
    receive do
      {:smee, _} -> flush_smee()
      {:shared_smee, _} -> flush_smee()
    after
      0 -> :ok
    end
  end

  @impl true
  def handle_info(:restart, state) do
    state.exit.(75)
    {:noreply, state}
  end

  def handle_info(:refresh_now, state), do: {:noreply, start_refresh(%{state | debounce: nil})}

  def handle_info(:check_head, state), do: {:noreply, check_head(state)}

  def handle_info({:refusal_shown, at}, state) do
    case state.view.switch do
      %{refused: true, at: ^at} -> {:noreply, changed(put_in(state.view.switch, nil))}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:smee, :open}, state) do
    # Look for anything missed while disconnected.
    {:noreply, soon(changed(%{state | view: %{state.view | webhook: "connected", webhookError: nil}}))}
  end

  def handle_info({:smee, {:drop, reason}}, state) do
    {:noreply, changed(%{state | view: %{state.view | webhook: "connecting", webhookError: reason}})}
  end

  def handle_info({:smee, {:delivery, kind, _repo}}, state) do
    log("GitHub: #{kind}")
    {:noreply, soon(state)}
  end

  def handle_info({:shared_smee, {:delivery, kind}}, state) do
    log("GitHub: #{kind}")
    {:noreply, soon(state)}
  end

  def handle_info({:shared_smee, {:log, text}}, state) do
    log(text)
    {:noreply, state}
  end

  def handle_info({:shared_smee, {:status, %{webhook: webhook, error: error}}}, state) do
    case state.view do
      %{webhook: ^webhook, webhookError: ^error} ->
        {:noreply, state}

      view ->
        state = changed(%{state | view: %{view | webhook: webhook, webhookError: error}})
        # Look for anything missed while it wasn't connected.
        {:noreply, if(webhook == "connected", do: soon(state), else: state)}
    end
  end

  def handle_info({ref, result}, %{refreshing: ref} = state) do
    Process.demonitor(ref, [:flush])
    finish_refresh(state, result)
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{refreshing: ref} = state) do
    finish_refresh(state, {:error, Exception.format_exit(reason), state.pr_cache})
  end

  def handle_info(_, state), do: {:noreply, state}

  defp soon(state) do
    if state.debounce, do: Process.cancel_timer(state.debounce)
    %{state | debounce: Process.send_after(self(), :refresh_now, @debounce_ms)}
  end

  defp changed(state) do
    state.on_change.(state.view)
    state
  end

  # One refresh at a time; asking during one means another runs right after it.
  defp start_refresh(%{refreshing: nil} = state) do
    %{project: project, refresh_git: refresh_git, pr_cache: cache} = state
    task = Task.Supervisor.async_nolink(Clawswap.TaskSupervisor, Clawswap.ProjectLog.wrap(fn -> snapshot(project, refresh_git, cache) end))
    %{state | refreshing: task.ref, again: false, serving: state.waiters, waiters: []}
  end

  defp start_refresh(state), do: %{state | again: true}

  defp finish_refresh(state, result) do
    state = %{state | refreshing: nil}

    state =
      case result do
        {:ok, view, cache} ->
          changed(%{state | pr_cache: cache, view: Map.merge(state.view, view) |> settle_refusal()})

        {:error, message, cache} ->
          log("Refresh failed: #{message}")
          changed(%{state | pr_cache: cache, view: %{state.view | error: message}})
      end

    {serving, state} = {state.serving, %{state | serving: []}}

    state =
      Enum.reduce(serving, state, fn {from, what}, state ->
        {reply, state} = after_refresh(what, state)
        GenServer.reply(from, reply)
        state
      end)

    {:noreply, if(state.again, do: start_refresh(state), else: state)}
  end

  # What the watcher knows about the checkout and origin, read without blocking the watcher.
  defp snapshot(project, refresh_git, cache) do
    root = project.root
    fetch = if refresh_git, do: Git.fetch_origin(root)
    fetch_error = with {:error, message} <- fetch, do: String.trim(message), else: (_ -> nil)
    if fetch_error, do: log("git fetch origin failed: #{fetch_error}")
    current = Git.current_branch(root)

    {pulls, cache} =
      with token when token != nil <- GitHub.token(), repo when repo != nil <- Git.github_repo(root) do
        case GitHub.read_pulls(repo, token, cache) do
          {:ok, pulls, cache} ->
            {pulls, cache}

          {:error, message, cache} ->
            log("Couldn't read pull requests (#{message}); showing every branch")
            {nil, cache}
        end
      else
        _ -> {nil, cache}
      end

    remote = Git.remote_branches(root)

    branches =
      Git.branch_list(
        remote: remote,
        pulls: pulls,
        merged: Git.merged_branches(root, project.base),
        base: project.base,
        current: current.branch,
        short_name: project.short_name
      )
      |> Enum.map(fn
        %{pr: pr} = b -> %{b | pr: %{number: pr.number, title: pr.title, updatedAt: pr.updated_at, draft: pr.draft, claude: pr[:claude]}}
        b -> b
      end)

    view = %{
      current: current,
      dirty: Git.dirty?(root),
      upstream: Git.upstream(root, current.branch),
      branches: branches,
      empty: if(branches == [], do: Git.empty_reason(root, project.base, remote: remote, fetch: fetch)),
      walkthroughs: Walkthrough.list(project),
      prs: pulls != nil,
      fetchError: fetch_error,
      refreshedAt: DateTime.utc_now() |> DateTime.to_iso8601(),
      error: nil
    }

    {:ok, view, cache}
  rescue
    error -> {:error, Exception.message(error), cache}
  end

  # A switch or pull shows as running at once, on "Fetching", while the refresh it waits for looks at
  # origin, so the keys and every page show something happening straight away, not after the fetch.
  defp queue(state, {:switch, target}), do: queue_run(state, %{target: target, pull: false})
  defp queue(state, :pull), do: queue_run(state, %{target: state.view.current && state.view.current.branch, pull: true})
  defp queue(state, _), do: state

  defp queue_run(state, run) do
    if running?(state.view) or queued?(state.view) do
      state
    else
      run = Map.merge(run, %{phase: "running", step: "Fetching", queued: true, error: nil, notes: [], at: now()})
      changed(%{put_in(state.view.switch, run) | queued_over: state.view.switch})
    end
  end

  # A queued switch refused without saying so in the view (a branch that isn't listed) puts back the one
  # it replaced.
  defp unqueue(state, target) do
    case state.view.switch do
      %{queued: true, target: ^target} -> changed(%{put_in(state.view.switch, state.queued_over) | queued_over: nil})
      _ -> state
    end
  end

  defp after_refresh(:state, state), do: {state.view, state}

  defp after_refresh({:switch, target}, state) do
    view = state.view

    cond do
      running?(view) -> {{:error, 409, "Already switching to #{view.switch.target}"}, state}
      not Enum.any?(view.branches, &(&1.branch == target)) -> {{:error, 404, "#{target} isn't one of the listed branches"}, unqueue(state, target)}
      view.dirty -> refuse(state, %{target: target, pull: false}, 409, "Uncommitted changes: commit or stash them first")
      true -> start_run(state, %{target: target, pull: false})
    end
  end

  defp after_refresh(:pull, state) do
    view = state.view
    run = %{target: view.current && view.current.branch, pull: true}

    cond do
      running?(view) ->
        {{:error, 409, "Already switching to #{view.switch.target}"}, state}

      refusal = pull_refusal(view) ->
        {status, message} = refusal
        refuse(state, run, status, message)

      view.upstream.behind == 0 ->
        case catch_up_base(state.project) do
          nil ->
            reply_ok(changed(put_in(state.view.switch, Map.merge(run, %{phase: "done", step: nil, error: nil, notes: ["Already up to date"], at: now()}))))

          base ->
            log("#{run.target} is up to date, but the steps haven't run for it: catching up")
            start_run(state, Map.put(run, :outside, true), base)
        end

      true ->
        start_run(state, run)
    end
  end

  # Where to catch up from when a pull finds nothing new but the steps last ran for another commit than the
  # checkout's (it moved while no watcher of this version was looking: the daemon was down or older, or
  # commits were made here), or some are owed. nil when there's nothing to catch up with.
  defp catch_up_base(project) do
    root = project.root
    head = Git.head_or_nil(root)
    updated = Config.read_local(project)["updated"]

    cond do
      head == nil or updated == nil -> nil
      updated != head and match?({:ok, [_ | _]}, Git.changed(root, updated, head)) -> updated
      Config.owed(project) != [] -> head
      true -> nil
    end
  end

  # Why a pull of the checkout's branch can't run now, or nil.
  defp pull_refusal(view) do
    target = view.current && view.current.branch

    cond do
      target in [nil, "HEAD"] -> {409, "Not on a branch"}
      view.fetchError -> {502, "Couldn't fetch from origin: #{view.fetchError}"}
      view.upstream == nil -> {404, "#{target} isn't on GitHub"}
      view.upstream.behind == 0 -> nil
      view.dirty -> {409, "Uncommitted changes: commit or stash them first"}
      true -> nil
    end
  end

  # A refusal stops showing once a refresh finds what refused it gone (the branch went to GitHub, the
  # changes were committed, another branch is checked out).
  defp settle_refusal(%{switch: %{refused: true} = run} = view) do
    if still_refused?(view, run), do: view, else: %{view | switch: nil}
  end

  defp settle_refusal(view), do: view

  defp still_refused?(view, %{pull: true} = run) do
    view.current != nil and view.current.branch == run.target and match?({_, message} when message == run.error, pull_refusal(view))
  end

  # The only switch refusal kept in the view is for uncommitted changes.
  defp still_refused?(view, _run), do: view.dirty

  # A queued switch isn't running yet: the first one asked for starts when the refresh is done.
  defp running?(view), do: match?(%{phase: "running"}, view.switch) and not queued?(view)
  defp queued?(view), do: match?(%{queued: true}, view.switch)
  defp now, do: System.system_time(:millisecond)
  defp reply_ok(state), do: {{:ok, state.view}, state}

  # Refusals are kept in the state too, so the key that was pressed (and every page) can say why nothing
  # happened; for a while only, as nothing ran that needs looking at.
  defp refuse(state, run, status, message) do
    at = now()
    Process.send_after(self(), {:refusal_shown, at}, state.refused_ms)
    state = changed(put_in(state.view.switch, Map.merge(run, %{phase: "failed", refused: true, step: nil, error: message, notes: [], at: at})))
    {{:error, status, message}, state}
  end

  # Whether HEAD moved without clawswap since it last looked (a `git pull` or `git checkout` in a shell, a
  # tool's or Claude's): the files under the servers changed, and a Phoenix server, say, refuses to reload
  # once its config or deps have. When the new HEAD is still there on the next look (so a rebase or a pull
  # part way through isn't caught mid-way), it catches up as a pull would, without the checkout: the steps
  # for what changed since the servers last started, and the servers restarted. A move by commits made in
  # the checkout changes no file, so it only notes the new commit.
  defp check_head(state) do
    cond do
      running?(state.view) or queued?(state.view) or Enum.any?(state.busy_paths, &File.exists?/1) ->
        %{state | head_seen: nil}

      true ->
        case Git.head_or_nil(state.project.root) do
          nil -> state
          head when head == state.head -> %{state | head_seen: nil}
          head when head != state.head_seen -> %{state | head_seen: head}
          head -> moved_outside(%{state | head_seen: nil}, head)
        end
    end
  end

  defp moved_outside(state, head) do
    %{project: project, head: from} = state
    root = project.root
    state = %{state | head: head}
    branch = Git.current_branch(root).branch
    short = String.slice(head, 0, 7)
    # What the servers last caught up to (a commit made here since is in the checkout but not yet run, so
    # it's included), else where HEAD was.
    base = Enum.find([Config.read_local(project)["updated"], from], &(&1 && match?({:ok, _}, Git.changed(root, &1, head))))
    changed_paths = if base, do: elem(Git.changed(root, base, head), 1), else: []

    cond do
      from && Git.only_commits?(root, from, head) ->
        log("Committed #{short} on #{branch}")
        soon(state)

      changed_paths == [] and Config.owed(project) == [] ->
        log("The checkout moved to #{branch} (#{short}) without clawswap; nothing changed that needs a restart")
        note_update(project, head, [])
        soon(state)

      true ->
        log("The checkout moved to #{branch} (#{short}) without clawswap: catching up")
        state = %{state | view: %{state.view | current: %{branch: branch, sha: head}}}
        {_, state} = start_run(state, %{target: branch, pull: true, outside: true}, base)
        state
    end
  end

  defp start_run(state, run, before \\ nil) do
    run = Map.merge(run, %{phase: "running", step: "Stopping servers", error: nil, notes: [], at: now()})
    state = changed(put_in(state.view.switch, run))
    watcher = self()
    %{project: project, servers: servers, run_step: run_step} = state
    before = before || (state.view.current && state.view.current.sha)
    Task.Supervisor.start_child(Clawswap.TaskSupervisor, Clawswap.ProjectLog.wrap(fn -> do_switch(watcher, project, servers, run_step, run, before) end))
    reply_ok(state)
  end

  defp do_switch(watcher, project, servers, run_step, run, before) do
    %{target: target} = run
    update = fn changes -> GenServer.cast(watcher, {:run, changes}) end

    log(
      cond do
        run[:outside] -> "Catching up with #{target}"
        run.pull -> "Pulling #{target}"
        true -> "Switching to #{target}"
      end
    )

    # The step is kept here too, so a failure can say where it happened.
    step = fn label ->
      Process.put(:clawswap_step, label)
      update.(%{step: label})
    end

    {phase, changed_paths} =
      try do
        note =
          cond do
            run[:outside] -> "The checkout moved to #{target}: catching up..."
            run.pull -> "Pulling #{target}..."
            true -> "Switching to #{target}..."
          end

        Process.put(:clawswap_step, "Stopping servers")
        Enum.each(project.server_names, &servers.stop.(&1, note))
        # A checkout that moved without clawswap is already there.
        unless run[:outside] do
          step.("Checking out #{target}")
          checkout!(project.root, target)
        end

        after_sha = Git.head(project.root)
        changed_paths = if before && before != after_sha, do: elem(Git.changed(project.root, before, after_sha), 1), else: []

        # With any steps an earlier run didn't finish. What's left is noted after each one, so a failure
        # leaves only the steps that didn't finish for next time.
        planned = Plan.steps(project.steps, changed_paths, owed: Config.owed(project))
        note_update(project, after_sha, planned)

        planned
        |> Enum.with_index(1)
        |> Enum.each(fn {planned_step, i} ->
          step.(planned_step.label)
          log(planned_step.label)

          case run_step.(planned_step) do
            :ok -> note_update(project, after_sha, Enum.drop(planned, i))
            {:error, message} -> raise RuntimeError, message
          end
        end)

        log("On #{target}")
        {:done, changed_paths}
      rescue
        error ->
          message = "#{Process.get(:clawswap_step)}: #{Exception.message(error)}"
          update.(%{phase: "failed", error: message, at: System.system_time(:millisecond)})
          log("Failed at #{message}")
          {:failed, []}
      end

    # Start the servers whatever happened, so a failed step doesn't leave you without them.
    start_failure =
      Enum.find_value(project.server_names, fn name ->
        try do
          servers.start.(name)
          nil
        rescue
          error ->
            log("Couldn't start #{name}: #{Exception.message(error)}")
            "Starting #{name}: #{Exception.message(error)}"
        end
      end)

    # Then wait for each server with a port to listen on it, so "done" means the app answers again (and a
    # page that reloads on it gets the new branch, not a connection error).
    start_failure = start_failure || (phase == :done && wait_for_ports(project, servers, step))

    cond do
      phase == :failed -> :ok
      start_failure -> update.(%{phase: "failed", error: start_failure, at: System.system_time(:millisecond)})
      true -> update.(%{phase: "done", doneAt: System.system_time(:millisecond)})
    end

    GenServer.cast(watcher, {:run_finished, changed_paths})
  end

  @port_wait_ms 180_000

  # The first server that didn't open its port in time, as an error; nil when they all did.
  defp wait_for_ports(project, servers, step) do
    Enum.find_value(project.server_names, fn name ->
      wait = Map.get(servers, :wait_for_port, fn _port, ms -> Ports.wait_for_server(project, name, ms) end)

      if port = project.servers[name][:port] do
        step.("Waiting for #{name} on port #{port}")

        case wait.(port, @port_wait_ms) do
          :ok ->
            nil

          # A dev server that moves when its port is taken (Vite) took the next one.
          {:ok, moved} ->
            log("#{name} is on port #{moved}: #{port} was taken")
            nil

          _ ->
            "#{name} didn't listen on port #{port} within #{div(@port_wait_ms, 60_000)} minutes"
        end
      end
    end)
  end

  defp checkout!(root, target) do
    git = &Git.git!(root, &1)

    if match?({:ok, _}, Git.git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/#{target}"])) do
      git.(["checkout", target])
      git.(["merge", "--ff-only", "origin/#{target}"])
    else
      git.(["checkout", "-b", target, "--track", "origin/#{target}"])
    end
  end

  defp note_update(project, sha, owed) do
    Config.mark_updated(project, sha, owed)
  rescue
    error -> log("Couldn't note the update in #{project.local_file}: #{Exception.message(error)}")
  end

  @doc "The real step runner: output goes to the watcher's pane (or the terminal, for `up` and `update`)."
  def step_runner(project) do
    env = Clawswap.HostEnv.for_project(project[:host_env])

    fn step ->
      prefix = "  #{step.name} | "
      started = System.monotonic_time(:millisecond)
      result = Clawswap.Run.stream(step.cmd, step.args, cwd: Path.expand(step.cwd, project.root), prefix: prefix, env: env)
      # How long it took, so a slow update shows which step to blame.
      IO.write("#{prefix}took #{duration(System.monotonic_time(:millisecond) - started)}\n")
      result
    end
  end

  @doc false
  def duration(ms) when ms < 60_000, do: "#{Float.round(ms / 1000, 1)}s"
  def duration(ms), do: "#{div(ms, 60_000)}m #{rem(div(ms, 1000), 60)}s"
end

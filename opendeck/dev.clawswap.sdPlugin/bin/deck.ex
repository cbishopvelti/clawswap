defmodule Clawswap.Deck do
  @moduledoc """
  The "clawswap branch" keys: each shows a branch from a clawswap watcher (the base branch, then the newest
  open PRs) and switches to it when pressed; "clawswap pull" pulls whatever branch the checkout is on;
  "clawswap walkthrough" plays the checkout's walkthrough (the first one its branch added, else the first);
  "clawswap project" shows the selected project and selects the next one.

  The Claude Code keys drive Claude Code on the web in Firefox, through the daemon (`Clawswap.ClaudeWeb`)
  and clawswap's Firefox extension: "Claude voice" presses Claude's mic button, "Claude send" sends the
  prompt, "Claude clear" empties it, "Claude words" types the words set on the key (its `words`
  setting: "merge", "screenshot", …) into the prompt, and Claude takes it from there (with its `send`
  setting on, the key sends them straight away), "Claude focus" brings the
  Claude Code tab forward with the cursor in the prompt, and "Claude next thread" / "Claude previous
  thread" move through Claude's thread list, and "Claude orchestrator" puts the cursor in the orchestrator's
  prompt box (the project's own chat), and "Claude threads" shows the project's list of threads (pressed again, the thread again). They follow no project: they serve the Claude Code tab.

  Each key follows the daemon's selected project, or is pinned to one by its `project` setting (the
  project's id, /p/<id>). Keys on the same project share its list. A key can name another daemon's URL
  (`url`), for a project that runs on a port of its own. See ../../../docs/opendeck.html.

  Options: `send` (posts one event to OpenDeck), `fetch` (`fn method, url, body -> {:ok, status, map} |
  {:error, reason}`, :httpc by default), `url` (the watcher for keys that don't name one), `schedule`
  (`fn ms -> ... end`, sends `:poll` after ms; tests pass a no-op), `later` (`fn ms, message -> ... end`,
  sends the deck `message` after ms: the long press timer), `log`.

  A tap switches (or pulls) when the key is let go; holding it for half a second opens the Claude Code
  thread that made the key's branch instead (the checkout's branch, on a pull or walkthrough key).
  """

  use GenServer

  @branch_action "dev.clawswap.branch"
  @pull_action "dev.clawswap.pull"
  @walk_action "dev.clawswap.walk"
  @project_action "dev.clawswap.project"
  @claude_actions %{
    "dev.clawswap.voice" => :voice,
    "dev.clawswap.send" => :send,
    "dev.clawswap.clear" => :clear,
    "dev.clawswap.words" => :words,
    "dev.clawswap.focus" => :focus,
    "dev.clawswap.next-thread" => :next,
    "dev.clawswap.previous-thread" => :previous,
    # The Orchestrator key, under the id it had as "Project chat", so a key already on a deck stays.
    "dev.clawswap.project-chat" => :orchestrator,
    "dev.clawswap.threads" => :threads
  }
  @claude_kinds Map.values(@claude_actions)
  @default_url "http://127.0.0.1:27390"
  @poll_ms 1000
  @retry_ms 3000
  @get_timeout_ms 5000
  # Holding a key this long opens its branch's Claude Code thread instead of switching.
  @hold_ms 500
  # A failed switch stays on its key this long.
  @failed_ms 60_000
  @colours %{current: "#3fb950", switching: "#e3b341", failed: "#e0503f", behind: "#58a6ff"}
  @muted "#a3abb8"

  def branch_action, do: @branch_action
  def pull_action, do: @pull_action
  def walk_action, do: @walk_action
  def project_action, do: @project_action
  def claude_actions, do: @claude_actions

  @doc """
  Up to `lines` lines of about `width` characters, breaking at spaces, slashes and dashes, and always
  at a line break in `text` (a words key's words can run to several lines); blank lines are left out.
  """
  def wrap(text, width, lines) do
    out =
      text
      |> String.split(~r/\R/u)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.flat_map(&wrap_line(&1, width))
      |> case do
        [] -> [""]
        out -> out
      end

    if length(out) > lines do
      {kept, _} = Enum.split(out, lines)
      List.update_at(kept, -1, &(String.slice(&1, 0, width - 1) <> "…"))
    else
      out
    end
  end

  defp wrap_line(text, width) do
    words = Regex.scan(~r{[^\s/-]+[\s/-]*}u, text) |> Enum.map(&hd/1)

    Enum.reduce(words, [""], fn word, [line | done] ->
      if line != "" and String.length(String.trim_trailing(line <> word)) > width, do: [word, line | done], else: [line <> word | done]
    end)
    |> Enum.reverse()
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.map(&if(String.length(&1) > width, do: String.slice(&1, 0, width - 1) <> "…", else: &1))
  end

  # The title's lines, and the font size and line spacing they're drawn at: 18 px when it fits that way,
  # else 15 px with more to a line and one more line, so a long branch name shows whole.
  defp fit(title, header) do
    lines = if header, do: 3, else: 4
    big = wrap(title, 11, lines)
    squash = &String.replace(&1, ~r/\s/u, "")

    if squash.(Enum.join(big)) == squash.(title),
      do: {18, 21, big},
      else: {15, 18, wrap(title, 14, lines + 1)}
  end

  defp escape_xml(text), do: String.replace(text, ~r/[<>&"]/, &%{"<" => "&lt;", ">" => "&gt;", "&" => "&amp;", ~s(") => "&quot;"}[&1])

  @doc """
  One key: a coloured bar for its state, the PR number, the merge status mark (top right) and tint, the
  title (the branch's short name, on a branch key), a status line, and a green outline on the checkout's branch.
  """
  def branch_image(look) do
    number = look[:number]
    mark = look[:mark]
    bar = look[:bar]
    status = look[:status]
    # The first row is the number and the mark's, when there are any.
    header = number || mark
    top = if header, do: 52, else: 34

    {size, step, lines} = fit(look.title, header)

    text =
      lines
      |> Enum.with_index()
      |> Enum.map_join(fn {l, i} ->
        ~s(<text x="10" y="#{top + i * step}" font-family="sans-serif" font-size="#{size}" font-weight="600" fill="#eef1f5">#{escape_xml(l)}</text>)
      end)

    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" width="144" height="144" viewBox="0 0 144 144"><rect width="144" height="144" fill="#{look[:background] || "#20242c"}"/>) <>
        if(bar, do: ~s(<rect width="144" height="10" fill="#{bar}"/>), else: "") <>
        if(number, do: ~s(<text x="10" y="30" font-family="sans-serif" font-size="16" fill="#{@muted}">##{number}</text>), else: "") <>
        if(mark,
          do: ~s(<text x="132" y="33" text-anchor="end" font-family="sans-serif" font-size="26" fill="#{look[:mark_colour] || @muted}">#{mark}</text>),
          else: ""
        ) <>
        text <>
        if(status && status != "",
          do: ~s(<text x="10" y="132" font-family="sans-serif" font-size="14" fill="#{bar || @muted}">#{escape_xml(String.slice(status, 0, 16))}</text>),
          else: ""
        ) <>
        if(look[:current], do: ~s(<rect x="3" y="3" width="138" height="138" rx="6" fill="none" stroke="#{@colours.current}" stroke-width="6"/>), else: "") <>
        "</svg>"

    "data:image/svg+xml," <> URI.encode(svg, &URI.char_unreserved?/1)
  end

  defp now, do: System.system_time(:millisecond)
  defp recently_failed?(run), do: run["phase"] == "failed" and now() - (run["at"] || 0) < @failed_ms

  @doc "What a key shows for `entry` (a branch from the watcher's state), or for no branch at all."
  def key_look(_state, nil), do: %{title: "No branch", status: ""}

  def key_look(state, entry) do
    look =
      Map.merge(
        # A key is named by its branch, as the page's rows are; the PR's number goes above it.
        %{title: entry["short"] || entry["branch"], number: get_in(entry, ["pr", "number"])},
        merge_mark(state, entry)
      )

    run = state["switch"] || %{}
    current = state["current"] || %{}
    targeted = run["target"] == entry["branch"]

    cond do
      targeted and run["phase"] == "running" ->
        Map.merge(look, %{bar: @colours.switching, status: run["step"] || "Switching"})

      targeted and recently_failed?(run) ->
        Map.merge(look, %{bar: @colours.failed, status: "Failed"})

      (current["branch"] == entry["branch"] and entry["sha"]) && current["sha"] != entry["sha"] ->
        Map.merge(look, %{bar: @colours.behind, status: "New commits", current: true})

      current["branch"] == entry["branch"] ->
        Map.merge(look, %{bar: @colours.current, status: if(state["dirty"], do: "Uncommitted", else: "Current"), current: true})

      true ->
        look
    end
  end

  @doc """
  The branch's merge status, with the page's marks in GitHub's colours, and a tint on the key so it shows
  from across the desk: ⎇ the base branch, ✓ merged into it (purple), ● open PR (green), ◌ draft PR
  (grey), ○ neither.
  """
  def merge_mark(state, entry) do
    cond do
      entry["branch"] == state["base"] -> %{mark: "⎇"}
      entry["merged"] -> %{mark: "✓", mark_colour: "#a371f7", background: "#2b2440"}
      get_in(entry, ["pr", "draft"]) -> %{mark: "◌", mark_colour: "#8b949e"}
      entry["pr"] -> %{mark: "●", mark_colour: "#3fb950", background: "#1d2e25"}
      true -> %{mark: "○"}
    end
  end

  @doc "What a pull key shows: the checkout's branch and whether GitHub has anything new for it."
  def pull_look(state) do
    branch = get_in(state, ["current", "branch"])
    short = branch && Enum.find_value(state["branches"] || [], branch, &(&1["branch"] == branch && &1["short"]))
    look = %{title: String.trim("Pull #{short}")}
    run = state["switch"] || %{}
    mine = run["pull"] == true and run["target"] == branch

    cond do
      mine and run["phase"] == "running" ->
        Map.merge(look, %{bar: @colours.switching, status: run["step"] || "Pulling"})

      mine and recently_failed?(run) ->
        Map.merge(look, %{bar: @colours.failed, status: "Failed"})

      state["upstream"] == nil ->
        Map.put(look, :status, "Not on GitHub")

      state["upstream"]["behind"] > 0 ->
        Map.merge(look, %{bar: @colours.behind, status: "#{state["upstream"]["behind"]} new commit#{if state["upstream"]["behind"] == 1, do: "", else: "s"}"})

      true ->
        Map.put(look, :status, "Up to date")
    end
  end

  @doc """
  The walkthrough a walkthrough key plays: the first one the checkout's branch added or changed, else the
  first one (the watcher lists the new ones first), or nil.
  """
  def walkthrough(state), do: List.first(state["walkthroughs"] || [])

  @doc "What a walkthrough key shows: the walkthrough's name, and how its last run went."
  def walk_look(state) do
    case walkthrough(state) do
      nil ->
        %{title: "No walkthrough", status: ""}

      w ->
        look = %{title: w["name"], mark: "▶", mark_colour: @colours.current}
        run = state["walk"] || %{}

        cond do
          run["name"] != w["name"] -> Map.put(look, :status, if(w["new"], do: "New", else: "Walkthrough"))
          run["phase"] == "running" -> Map.merge(look, %{bar: @colours.switching, status: run["step"] || "Opening Chrome"})
          run["phase"] == "failed" -> Map.merge(look, %{bar: @colours.failed, status: "Failed"})
          true -> Map.merge(look, %{bar: @colours.current, status: "Ran to the end"})
        end
    end
  end

  @doc "What a project key shows: the project the keys that follow the selected one show now."
  def project_look(state), do: %{title: state["project"] || "No project", mark: "⇄", mark_colour: @colours.behind, status: "Next project", bar: @colours.behind}

  @doc """
  What a Claude Code key shows, from the daemon's /claude/web (`claude`: nil until it answers): whether
  there's a Claude Code tab, whether it's listening, the PR its session made, the app's tab.
  """
  def claude_look(kind, claude, settings \\ %{}) do
    words = words(settings)

    look =
      case kind do
        :voice -> %{title: "Voice", mark: "●", mark_colour: @muted}
        :send -> %{title: "Send", mark: "↵", mark_colour: @colours.current}
        :clear -> %{title: "Clear", mark: "⌫", mark_colour: @colours.switching}
        :words -> %{title: words || "Words", mark: "✎", mark_colour: @colours.behind}
        :focus -> %{title: "Claude", mark: "◎", mark_colour: @colours.behind}
        :next -> %{title: "Next thread", mark: "↓", mark_colour: @muted}
        :previous -> %{title: "Previous thread", mark: "↑", mark_colour: @muted}
        :orchestrator -> %{title: "Orchestrator", mark: "⌂", mark_colour: @colours.behind}
        :threads -> %{title: "Threads", mark: "☰", mark_colour: @colours.behind}
      end

    cond do
      claude == nil ->
        Map.put(look, :status, "Connecting")

      claude["error"] ->
        Map.merge(look, %{status: "No Firefox", bar: @colours.failed})

      claude["claude"] == nil ->
        Map.put(look, :status, "No Claude tab")

      kind == :voice and claude["listening"] ->
        Map.merge(look, %{status: "Listening", bar: @colours.failed, mark_colour: @colours.failed, background: "#3a1f1f"})

      kind == :voice ->
        Map.put(look, :status, "Tap to talk")

      kind in [:send, :clear] ->
        Map.put(look, :status, "Prompt")

      kind == :words ->
        Map.put(look, :status, if(words, do: if(settings["send"] == true, do: "Types and sends", else: "Types it"), else: "Set the words"))

      kind == :focus ->
        Map.put(look, :status, claude["claude"]["title"] || "")

      true ->
        look
    end
  end

  @doc """
  Which branch each key shows: keys on "next branch" take the list in deck order (row by row), the first
  one the base branch; keys set to a branch name show that branch. `instances` are one watcher's keys.
  """
  def assign(instances, branches) do
    auto =
      instances
      |> Enum.filter(fn {_, i} -> i.kind == :branch and blank?(i.settings["branch"]) end)
      |> Enum.sort_by(fn {_, i} -> {i.coordinates["row"] || 0, i.coordinates["column"] || 0} end)
      |> Enum.with_index()
      |> Map.new(fn {{context, _}, n} -> {context, Enum.at(branches, n)} end)

    Enum.reduce(instances, auto, fn {context, i}, acc ->
      name = i.settings["branch"]

      if i.kind == :branch and not blank?(name),
        do: Map.put(acc, context, Enum.find(branches, &(&1["branch"] == name)) || %{"branch" => name, "missing" => true}),
        else: acc
    end)
  end

  defp blank?(value), do: value in [nil, ""]

  @doc """
  Where a key's API is: its daemon (its `url`, else the default), and on it the project the key is pinned
  to (/p/<project>), or none: the paths without one answer for the selected project.
  """
  def url_of(instance, fallback) do
    url = instance.settings["url"]
    url = if is_binary(url) and String.trim(url) != "", do: String.trim(url), else: fallback
    url = String.trim_trailing(url, "/")
    project = instance.settings["project"]

    if instance.kind not in [:project | @claude_kinds] and is_binary(project) and String.trim(project) != "",
      do: "#{url}/p/#{URI.encode(String.trim(project), &URI.char_unreserved?/1)}",
      else: url
  end

  # The GenServer: keys come and go as OpenDeck says, and their watchers are polled every second.

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  Passes one OpenDeck event to the keys. It waits as long as the deck is busy (a poll gives up after a
  few seconds): a timeout here would stop the plugin, and every key with it.
  """
  def handle(deck, message), do: GenServer.call(deck, {:message, message}, :infinity)

  @doc "Polls the watchers now and redraws."
  def poll(deck), do: GenServer.call(deck, :poll)

  @impl true
  def init(opts) do
    me = self()

    {:ok,
     %{
       send: Keyword.fetch!(opts, :send),
       fetch: opts[:fetch] || (&fetch/3),
       url: opts[:url] || @default_url,
       schedule: opts[:schedule] || fn ms -> Process.send_after(me, :poll, ms) end,
       later: opts[:later] || fn ms, message -> Process.send_after(me, message, ms) end,
       log: opts[:log] || fn _ -> :ok end,
       # context -> %{settings, coordinates, kind (:branch, :pull, :walk or :project), image}
       instances: %{},
       # url -> %{state} | %{error}
       watchers: %{},
       # context -> branch entry
       shown: %{},
       # context -> the long press timer's ref while the key is down, :held once it has fired
       down: %{},
       timer: nil
     }}
  end

  @impl true
  def handle_call(:poll, _from, s), do: {:reply, :ok, do_poll(s)}
  def handle_call({:message, message}, _from, s), do: {:reply, :ok, on_message(message, s)}

  @impl true
  def handle_info(:poll, s), do: {:noreply, do_poll(%{s | timer: nil})}

  def handle_info({:held, context, ref}, s) do
    cond do
      s.down[context] != ref -> {:noreply, s}
      true -> {:noreply, open_claude(context, put_in(s.down[context], :held))}
    end
  end

  def handle_info({:answer, {:pressed, kind}, context, answer}, s), do: {:noreply, pressed(context, kind, answer, s)}
  def handle_info({:answer, :claude, context, answer}, s), do: {:noreply, claude_opened(context, answer, s)}

  defp on_message(%{"event" => "willAppear", "context" => context} = m, s) do
    payload = m["payload"] || %{}
    kind = Map.merge(%{@pull_action => :pull, @walk_action => :walk, @project_action => :project}, @claude_actions)[m["action"]] || :branch
    instance = %{settings: payload["settings"] || %{}, coordinates: payload["coordinates"] || %{}, kind: kind, image: nil}
    s.send.(%{event: "setTitle", context: context, payload: %{title: "", target: 0}})
    s |> put_in([:instances, context], instance) |> draw() |> schedule(0)
  end

  defp on_message(%{"event" => "willDisappear", "context" => context}, s) do
    s = %{s | instances: Map.delete(s.instances, context)}
    if s.instances == %{}, do: s, else: draw(s)
  end

  defp on_message(%{"event" => "didReceiveSettings", "context" => context} = m, s) do
    payload = m["payload"] || %{}

    s =
      case s.instances[context] do
        nil -> s
        i -> put_in(s.instances[context], %{i | settings: payload["settings"] || %{}, coordinates: payload["coordinates"] || i.coordinates, image: nil})
      end

    s |> draw() |> schedule(0)
  end

  # The Claude Code keys act as they go down (talking starts at once).
  defp on_message(%{"event" => "keyDown", "context" => context}, %{instances: instances} = s)
       when is_map_key(instances, context) and
              :erlang.map_get(context, instances).kind in [:voice, :send, :clear, :words, :focus, :next, :previous, :orchestrator, :threads] do
    claude_press(context, s)
  end

  defp on_message(%{"event" => "keyDown", "context" => context}, s) do
    ref = make_ref()
    s.later.(@hold_ms, {:held, context, ref})
    put_in(s.down[context], ref)
  end

  defp on_message(%{"event" => "keyUp", "context" => context}, s) do
    {was, down} = Map.pop(s.down, context)
    s = %{s | down: down}

    cond do
      not is_reference(was) ->
        s

      true ->
        press(context, s)
    end
  end

  # A key's settings page opened: tell it the daemon's projects, for its Project menu.
  defp on_message(%{"event" => "propertyInspectorDidAppear", "context" => context} = m, s) do
    with %{} = instance <- s.instances[context] do
      daemon = url_of(%{instance | kind: :project}, s.url)

      projects =
        case s.fetch.(:get, "#{daemon}/projects", nil) do
          {:ok, 200, %{"projects" => list}} when is_list(list) -> for p <- list, is_map(p), do: Map.take(p, ["id", "name"])
          _ -> nil
        end

      s.send.(%{event: "sendToPropertyInspector", action: m["action"], context: context, payload: %{projects: projects}})
    end

    s
  end

  defp on_message(_, s), do: s

  defp groups(s), do: Enum.group_by(s.instances, fn {_, i} -> url_of(i, s.url) end)

  defp set_image(s, context, image) do
    if s.instances[context].image == image do
      s
    else
      s.send.(%{event: "setImage", context: context, payload: %{image: image, target: 0}})
      put_in(s.instances[context].image, image)
    end
  end

  defp draw(s) do
    Enum.reduce(groups(s), %{s | shown: %{}}, fn {url, group}, s ->
      case s.watchers[url] do
        %{state: state} ->
          shown = assign(group, state["branches"] || [])
          s = %{s | shown: Map.merge(s.shown, shown)}

          Enum.reduce(group, s, fn {context, i}, s ->
            entry = shown[context]

            look =
              cond do
                i.kind in @claude_kinds -> claude_look(i.kind, s.watchers[url][:claude], i.settings)
                i.kind == :pull -> pull_look(state)
                i.kind == :walk -> walk_look(state)
                i.kind == :project -> project_look(state)
                entry && entry["missing"] -> %{title: entry["branch"], status: "Not listed"}
                true -> key_look(state, entry)
              end

            set_image(s, context, branch_image(look))
          end)

        other ->
          error = other && other[:error]
          look = %{title: "clawswap", status: error || "Connecting", bar: error && @colours.failed}

          Enum.reduce(group, s, fn {context, i}, s ->
            look = if i.kind in @claude_kinds, do: Map.merge(claude_look(i.kind, nil, i.settings), Map.take(look, [:status, :bar])), else: look
            set_image(s, context, branch_image(look))
          end)
      end
    end)
  end

  defp schedule(s, ms) do
    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | timer: if(s.instances != %{}, do: s.schedule.(ms))}
  end

  defp do_poll(s) do
    {watchers, failed} =
      Enum.reduce(Map.keys(groups(s)), {s.watchers, false}, fn url, {watchers, failed} ->
        case s.fetch.(:get, "#{url}/state", nil) do
          {:ok, 200, state} ->
            {Map.put(watchers, url, Map.merge(%{state: state}, claude_status(s, url))), failed}

          _ ->
            if watchers[url][:error] != "Not running", do: s.log.("clawswap at #{url}: not running")
            {Map.put(watchers, url, %{error: "Not running"}), true}
        end
      end)

    %{s | watchers: watchers} |> draw() |> schedule(if failed, do: @retry_ms, else: @poll_ms)
  end

  # The daemon's view of the Claude Code tab, for a group with Claude Code keys in it.
  defp claude_status(s, url) do
    if Enum.any?(s.instances, fn {_, i} -> i.kind in @claude_kinds and url_of(i, s.url) == url end) do
      case s.fetch.(:get, "#{url}/claude/web", nil) do
        {:ok, 200, claude} -> %{claude: claude}
        _ -> %{claude: %{"error" => "Not running"}}
      end
    else
      %{}
    end
  end

  defp claude_press(context, s) do
    instance = s.instances[context]

    path =
      %{
        voice: "/claude/voice",
        send: "/claude/send",
        clear: "/claude/clear",
        words: "/claude/type",
        focus: "/claude/focus",
        next: "/claude/next",
        previous: "/claude/previous",
        orchestrator: "/claude/orchestrator",
        threads: "/claude/threads"
      }[instance.kind]

    words = words(instance.settings)

    # A words key with no words set has nothing to type.
    if instance.kind == :words and words == nil do
      s.send.(%{event: "showAlert", context: context})
    else
      body =
        cond do
          instance.kind != :words -> %{}
          instance.settings["send"] == true -> %{words: words, send: true}
          true -> %{words: words}
        end

      request(context, {:pressed, instance.kind}, fn -> s.fetch.(:post, url_of(instance, s.url) <> path, body) end)
    end

    s
  end

  # The words a words key types: its `words` setting, or nil when it's empty.
  defp words(settings) do
    with words when is_binary(words) <- settings["words"], trimmed when trimmed != "" <- String.trim(words) do
      trimmed
    else
      _ -> nil
    end
  end

  defp press(context, s) do
    instance = s.instances[context]
    entry = s.shown[context]

    walk = instance && instance.kind == :walk && walkthrough(get_in(s.watchers, [url_of(instance, s.url), :state]) || %{})

    if instance == nil or (instance.kind == :branch and (entry == nil or entry["missing"] == true)) or (instance.kind == :walk and walk == nil) do
      s.send.(%{event: "showAlert", context: context})
      s
    else
      url = url_of(instance, s.url)

      {path, body} =
        case instance.kind do
          :project -> {"/select", %{next: true}}
          :pull -> {"/pull", %{}}
          :walk -> {"/walk", %{name: walk["name"]}}
          :branch -> {"/switch", %{branch: entry["branch"]}}
        end

      # A switch or pull answers once the watcher has fetched (up to a minute), so it runs beside the
      # deck: the keys keep redrawing (to "Fetching", then each step) and OpenDeck's events keep coming.
      request(context, {:pressed, instance.kind}, fn -> s.fetch.(:post, url <> path, body) end)
      schedule(s, 0)
    end
  end

  defp pressed(context, kind, answer, s) do
    case answer do
      {:ok, status, body} when status in 200..299 ->
        # Nothing new: a tick, since the key doesn't change.
        if (kind == :pull and get_in(body, ["switch", "phase"]) == "done") or
             kind in [:send, :clear, :words, :focus, :next, :previous, :orchestrator, :threads],
           do: s.send.(%{event: "showOk", context: context})

      {:ok, _, body} ->
        s.log.("clawswap: #{body["error"]}")
        s.send.(%{event: "showAlert", context: context})

      {:error, _} ->
        s.send.(%{event: "showAlert", context: context})
    end

    schedule(s, 0)
  end

  # Runs `fun` (a POST to the watcher) in a process of its own and sends the deck `{tag, context, answer}`.
  defp request(context, tag, fun) do
    me = self()

    Task.start(fn ->
      answer =
        try do
          fun.()
        catch
          kind, reason -> {:error, {kind, reason}}
        end

      send(me, {:answer, tag, context, answer})
    end)
  end

  defp open_claude(context, s) do
    instance = s.instances[context]
    entry = s.shown[context]

    if instance == nil or instance.kind == :project or (instance.kind == :branch and (entry == nil or entry["missing"])) do
      s.send.(%{event: "showAlert", context: context})
    else
      branch = if instance.kind == :branch, do: entry["branch"]
      request(context, :claude, fn -> s.fetch.(:post, "#{url_of(instance, s.url)}/claude", %{branch: branch}) end)
    end

    s
  end

  defp claude_opened(context, answer, s) do
    case answer do
      {:ok, 200, _} ->
        s.send.(%{event: "showOk", context: context})

      other ->
        with {:ok, _, body} <- other, do: s.log.("clawswap: #{body["error"]}")
        s.send.(%{event: "showAlert", context: context})
    end

    s
  end

  # The :httpc profile for presses: started once, with no keep-alive, so each press has its own connection.
  defp presses do
    case :inets.start(:httpc, profile: :clawswap_presses) do
      {:ok, _} -> :httpc.set_options([max_keep_alive_length: 0, max_sessions: 100], :clawswap_presses)
      {:error, {:already_started, _}} -> :ok
    end

    :clawswap_presses
  end

  @doc "The watcher's API over :httpc."
  def fetch(method, url, body) do
    request =
      case method do
        :get -> {String.to_charlist(url), []}
        :post -> {String.to_charlist(url), [], ~c"application/json", JSON.encode!(body)}
      end

    # A GET (the state, every second) gives up soon, so a stuck daemon shows "Not running" rather than
    # holding every key; a POST waits for the watcher's fetch and steps. POSTs go through a profile of
    # their own, each on its own connection: on :httpc's shared keep-alive connection the GETs queued
    # behind a slow press (Clear waiting for the mic to stop, up to 20 s) and timed out, so every key
    # showed "Not running" until it finished.
    {timeout, profile} = if method == :get, do: {@get_timeout_ms, :default}, else: {120_000, presses()}
    http = [timeout: timeout, connect_timeout: 3_000, ssl: [verify: :verify_none]]

    case :httpc.request(method, request, http, [body_format: :binary], profile) do
      {:ok, {{_, status, _}, _, text}} ->
        case JSON.decode(text) do
          {:ok, map} -> {:ok, status, map}
          _ -> {:error, :bad_json}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end

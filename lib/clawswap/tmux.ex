defmodule Clawswap.Tmux do
  @moduledoc """
  The project's tmux session (tmux 3.1 or newer, for split sizes in %): the panes `up` opens, and restarting
  the servers' panes in it. Each pane carries its name in the @clawswap pane option (a title would be
  overwritten by what runs there), shown on its border.
  """

  alias Clawswap.{Ports, Run}

  import Clawswap.Multiplexer, only: [keep: 0]

  def version do
    with {:ok, out} <- Run.capture("tmux", ["-V"]),
         [_ | v] <- Regex.run(~r/(\d+)\.(\d+)/, out) do
      Enum.map(v, &String.to_integer/1)
    else
      _ -> nil
    end
  end

  def version_ok?([major, minor]), do: major > 3 or (major == 3 and minor >= 1)
  def version_ok?(_), do: false

  def check do
    version = version()

    if version_ok?(version),
      do: :ok,
      else: {:error, "clawswap needs tmux 3.1 or newer (found #{if version, do: Enum.join(version, "."), else: "none"})"}
  end

  # tmux reads an argument ending in ; as the end of a command; \; keeps it.
  defp arg(s), do: s |> to_string() |> String.replace(~r/;$/, "\\;")

  # tmux turns . and : in a session's name into _, since they separate a target's parts.
  defp session(%{session: name}), do: session(name)
  defp session(name), do: String.replace(name, ~r/[.:]/, "_")
  defp target(project), do: "=" <> session(project)

  @doc "Ends the tmux session named `session` (`clawswap down`): `:ok`, or `:none` when there's no such session."
  def kill_session(session) do
    case Run.capture("tmux", ["has-session", "-t", target(session)]) do
      {:ok, _} ->
        Run.capture("tmux", ["kill-session", "-t", target(session)])
        :ok

      _ ->
        :none
    end
  end

  @doc """
  The tmux commands that build the session, as one argument list joined by ";": the servers on
  the left (`Clawswap.Multiplexer.server_groups/1`), the watcher and the other panes on the right, as zellij's layout. The watcher finds the
  servers' panes by these names. Each command names its target, since run from inside tmux they would
  otherwise act on the pane they were run from. With a `gate`, the servers wait for it to go
  (`Clawswap.Multiplexer.gated/2`).
  """
  def commands(project, gate \\ nil) do
    pane = fn
      # A pane with no command opens tmux's default shell there.
      name, %{command: nil, cwd: cwd} -> {name, ["-c", Path.expand(cwd, project.root)]}
      name, %{command: command, cwd: cwd} -> {name, ["-c", Path.expand(cwd, project.root), "--", keep() | List.wrap(command)]}
    end

    server = fn name ->
      {name,
       [
         "-c",
         Path.expand(project.servers[name].cwd, project.root),
         "--" | Clawswap.Multiplexer.gated(Clawswap.Multiplexer.server_command(project, name), gate)
       ]}
    end

    {main, helpers} = Clawswap.Multiplexer.server_groups(project)
    {main, helpers} = {Enum.map(main, server), Enum.map(helpers, server)}

    # From the config's folder, so the watcher loads the same config.
    watcher = pane.("clawswap", %{command: Clawswap.Multiplexer.watch(project), cwd: Path.dirname(project.file)})
    side = [watcher | Enum.map(project.pane_names, &pane.(&1, project.panes[&1]))]
    t = target(project) <> ":"
    name = fn {n, _} -> ["set-option", "-p", "-t", t, "@clawswap", n] end

    add = fn direction, percent, {_, spec} = p -> [["split-window", direction, "-t", t, "-l", "#{percent}%" | spec], name.(p)] end

    # Splits the pane it's in between `panes`, the first of which is already there. Each split takes its
    # share from the pane before, so they end up even.
    split = fn direction, [_ | rest] = panes ->
      n = length(panes)
      rest |> Enum.with_index(1) |> Enum.flat_map(fn {p, k} -> add.(direction, div(100 * (n - k), n - k + 1), p) end)
    end

    right =
      case side do
        [_] -> []
        [_, next | _] = all -> add.("-v", 100 - Clawswap.Multiplexer.watcher_share(length(all)), next) ++ split.("-v", tl(all))
      end

    [{_, first_spec} = first | _] = main ++ side
    top_left = ["select-pane", "-t", t <> ".{top-left}"]

    first_pane = [
      ["new-session", "-s", session(project), "-n", project.name | first_spec],
      name.(first),
      ["set-option", "-w", "-t", t, "pane-border-status", "top"],
      ["set-option", "-w", "-t", t, "pane-border-format", " \#{@clawswap} "]
    ]

    rest =
      if main == [] do
        right
      else
        # The right-hand column, then back to the first server for the helpers' row, and again for the rest.
        row = if helpers == [], do: [], else: [top_left | add.("-v", Clawswap.Multiplexer.helpers_share(), hd(helpers))] ++ split.("-h", helpers)
        add.("-h", 40, watcher) ++ right ++ row ++ if(length(main) > 1, do: [top_left | split.("-v", main)], else: [])
      end

    first_pane ++ rest ++ [top_left]
  end

  defp join(commands), do: commands |> Enum.map(&Enum.map(&1, fn a -> arg(a) end)) |> Enum.intersperse([";"]) |> Enum.concat()

  @doc "What `clawswap layout` prints for tmux: the command `up` runs for a new session."
  def layout(project) do
    quote = fn a -> if a =~ ~r{^[\w@%=./:-]+$}, do: a, else: "'" <> String.replace(a, "'", ~S('\'')) <> "'" end
    "tmux " <> Enum.map_join(join(commands(project)), " ", quote) <> "\n"
  end

  @doc """
  tmux's command for `up`: attach to the running session, or build it. Inside tmux already, it builds the
  session detached and switches this client to it, since tmux won't nest.
  """
  def up(project, catch_up) do
    inside = System.get_env("TMUX") not in [nil, ""]

    case Run.capture("tmux", ["has-session", "-t", target(project)]) do
      {:ok, _} ->
        ["tmux", if(inside, do: "switch-client", else: "attach-session"), "-t", target(project)]

      _ ->
        gate = catch_up.(true)
        [["new-session" | spec] | commands] = commands(project, gate)
        spec = if inside, do: ["-d" | spec], else: spec
        switch = if inside, do: [["switch-client", "-t", target(project)]], else: []
        ["tmux" | join([["new-session" | spec] | commands] ++ switch)]
    end
  end

  @doc """
  `%{stop: fn name, note -> ... end, start: fn name -> ... end}` for the watcher: respawns a server's pane
  in place, with a note while the switch runs, then with the server again. A server with no pane in the
  session (one the config gained after `up`) gets a new one.
  """
  def servers(project, log \\ &IO.puts/1) do
    # The tmux server the project was registered from (the daemon may have been started from another).
    socket = [{"TMUX", (project[:host_env] || %{})["TMUX"]}]
    # -u: without a UTF-8 locale (a daemon started with no LANG) tmux prints the tabs in list-panes' format
    # as _, and no pane would be found.
    tmux = fn args -> Run.capture!("tmux", ["-u" | Enum.map(args, &arg/1)], env: socket) end

    list = fn ->
      tmux.(["list-panes", "-s", "-t", target(project), "-F", "\#{pane_id}\t\#{@clawswap}\t\#{pane_start_command} \#{pane_current_command}"])
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, "\t"))
    end

    find = fn panes, name ->
      match = project.servers[name][:match]

      Enum.find(panes, &(Enum.at(&1, 1) == name)) ||
        (match && Enum.find(panes, &Regex.match?(match, Enum.at(&1, 2, ""))))
    end

    # Kills what runs in the pane and starts `command` there. A server the session has no pane for (added to
    # the config after the session started) gets a new pane, named as `up` names them.
    respawn = fn name, command, cwd ->
      panes = list.()

      case find.(panes, name) do
        nil ->
          log.(~s(No "#{name}" pane in tmux session #{project.session}; opening one))
          ids = for n <- project.server_names, [id | _] <- [find.(panes, n)], into: %{}, do: {n, id}

          split =
            case Clawswap.Multiplexer.place(project, name, Map.keys(ids)) do
              nil -> ["-t", target(project) <> ":"]
              {neighbour, direction, share} -> [if(direction == :down, do: "-v", else: "-h"), "-t", ids[neighbour], "-l", "#{share}%"]
            end

          id = tmux.(["split-window", "-d" | split] ++ ["-c", cwd, "-P", "-F", "\#{pane_id}", "--" | command]) |> String.trim()
          tmux.(["set-option", "-p", "-t", id, "@clawswap", name])

        [id | _] ->
          tmux.(["respawn-pane", "-k", "-t", id, "-c", cwd, "--" | command])
      end
    end

    %{
      stop: fn name, note ->
        server = project.servers[name]
        respawn.(name, Clawswap.Multiplexer.hold(note), Path.expand(server.cwd, project.root))
        if server.port, do: Ports.free_port(server.port, log)
        :ok
      end,
      # Through bin/keep, as in the layout, so the pane stays when the server stops.
      start: fn name ->
        server = project.servers[name]
        respawn.(name, Clawswap.Multiplexer.server_command(project, name), Path.expand(server.cwd, project.root))
        :ok
      end
    }
  end
end

defmodule Clawswap.Zellij do
  @moduledoc """
  The project's zellij session (zellij 0.44 or newer, for --pane-id): the layout `up` opens, and restarting
  the servers' panes in it.
  """

  alias Clawswap.{Ports, Run}

  import Clawswap.Multiplexer, only: [keep: 0]

  def version do
    with {:ok, out} <- Run.capture("zellij", ["--version"]),
         [_ | v] <- Regex.run(~r/(\d+)\.(\d+)\.(\d+)/, out) do
      Enum.map(v, &String.to_integer/1)
    else
      _ -> nil
    end
  end

  def version_ok?([major, minor, _]), do: major > 0 or minor >= 44
  def version_ok?(_), do: false

  @doc false
  def near_pane?([major, minor, _]), do: major > 0 or minor >= 45
  def near_pane?(_), do: false

  def check do
    version = version()

    if version_ok?(version),
      do: :ok,
      else:
        {:error,
         "clawswap needs zellij 0.44 or newer (found #{if version, do: Enum.join(version, "."), else: "none"}): https://github.com/zellij-org/zellij/releases"}
  end

  @doc """
  Ends the zellij session named `session` (`clawswap down`), and deletes it so it doesn't come back as an
  exited one: `:ok`, or `:none` when there's no such session.
  """
  def kill_session(session) do
    case session_line(session) do
      nil ->
        :none

      line ->
        unless line =~ "EXITED", do: Run.capture("zellij", ["kill-session", session])
        Run.capture("zellij", ["delete-session", "--force", session])
        :ok
    end
  end

  defp session_line(session) do
    case Run.capture("zellij", ["list-sessions", "--no-formatting"]) do
      {:ok, out} -> out |> String.split("\n") |> Enum.find(&(hd(String.split(&1, " ")) == session))
      _ -> nil
    end
  end

  @doc "zellij's command for `up`: attach to the running session, or start it from the layout."
  def up(project, catch_up) do
    line = session_line(project.session)
    # An exited session would come back with its panes waiting for Enter; start it fresh instead.
    if line && line =~ "EXITED", do: Run.capture("zellij", ["delete-session", project.session])

    if line != nil and not (line =~ "EXITED") do
      ["zellij", "attach", project.session]
    else
      # Only the generated layout's server panes know to wait for the clawswap pane to catch up: with the
      # config's own layout, it's done here first.
      gate = catch_up.(project.layout == nil)

      layout =
        if project.layout do
          Path.expand(project.layout, project.root)
        else
          path = String.replace_suffix(project.local_file, ".json", ".kdl")
          File.write!(path, layout(project, gate))
          path
        end

      ["zellij", "--session", project.session, "--new-session-with-layout", layout]
    end
  end

  defp kdl(s), do: ~s(") <> (s |> to_string() |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))) <> ~s(")
  defp indent(text, n), do: String.replace(text, ~r/^/m, String.duplicate(" ", n))

  @doc """
  The layout `up` opens when the config names none: the servers on the left
  (`Clawswap.Multiplexer.server_groups/1`), the watcher and the other panes on the right. The watcher finds
  the servers' panes by these names. With a `gate`, the servers wait for it to go
  (`Clawswap.Multiplexer.gated/2`).
  """
  def layout(project, gate \\ nil) do
    run = fn name, cwd, [program | args], focus ->
      ~s(pane name=#{kdl(name)} command=#{kdl(program)} cwd=#{kdl(Path.expand(cwd, project.root))}#{if focus, do: " focus=true"} {\n) <>
        ~s(    args #{Enum.map_join(args, " ", &kdl/1)}\n})
    end

    {main, helpers} = Clawswap.Multiplexer.server_groups(project)

    pane = fn
      # A pane with no command opens zellij's default shell there.
      name, %{command: nil, cwd: cwd}, focus ->
        ~s(pane name=#{kdl(name)} cwd=#{kdl(Path.expand(cwd, project.root))}#{if focus, do: " focus=true"})

      name, %{command: command, cwd: cwd}, focus ->
        run.(name, cwd, [keep() | List.wrap(command)], focus)
    end

    server = fn n ->
      run.(n, project.servers[n].cwd, Clawswap.Multiplexer.gated(Clawswap.Multiplexer.server_command(project, n), gate), n == hd(main))
    end

    # From the config's folder, so the watcher loads the same config.
    watcher = pane.("clawswap", %{command: Clawswap.Multiplexer.watch(project), cwd: Path.dirname(project.file)}, main == [])
    size = &if(&1, do: ~s( size="#{&1}%"))
    group = fn direction, panes, share -> ~s(pane split_direction="#{direction}"#{size.(share)} {\n#{indent(Enum.join(panes, "\n"), 4)}\n}) end
    # "horizontal" stacks panes, "vertical" puts them side by side.
    column = &group.("horizontal", &1, &2)
    row = &group.("vertical", &1, &2)

    side =
      case Enum.map(project.pane_names, &pane.(&1, project.panes[&1], false)) do
        [] ->
          column.([watcher], nil)

        others ->
          share = Clawswap.Multiplexer.watcher_share(length(others) + 1)
          column.([column.([watcher], share), column.(others, 100 - share)], nil)
      end

    helpers_share = Clawswap.Multiplexer.helpers_share()

    servers =
      if helpers == [],
        do: column.(Enum.map(main, server), 60),
        else: column.([column.(Enum.map(main, server), 100 - helpers_share), row.(Enum.map(helpers, server), helpers_share)], 60)

    body = if main == [], do: side, else: row.([servers, side], nil)

    """
    // Written by clawswap for #{project.name}; set layout in #{project.file} to use your own.
    layout {
        default_tab_template {
            pane size=1 borderless=true {
                plugin location="zellij:tab-bar"
            }
            children
            pane size=2 borderless=true {
                plugin location="zellij:status-bar"
            }
        }
        tab name=#{kdl(project.name)} focus=true {
    #{indent(body, 8)}
        }
    }
    """
  end

  # Where zellij looks for its sessions' sockets: ZELLIJ_SOCKET_DIR, else XDG_RUNTIME_DIR (Linux), else
  # TMPDIR (macOS, whose TMPDIR is per user and missing over ssh). Taken from the shell the project was
  # registered from, as tmux's TMUX is, since the daemon may have been started from another, which sees
  # none of this session's sockets ("There is no active session!").
  @socket_vars ~w(ZELLIJ_SOCKET_DIR XDG_RUNTIME_DIR TMPDIR)

  @doc false
  def socket_env(project) do
    case project[:host_env] do
      nil -> []
      host -> for name <- @socket_vars, do: {name, host[name]}
    end
  end

  @doc """
  Names the tab this process's pane is in. With several tabs, `rename-tab` alone would rename whichever
  one is focused, so the tab is found from the pane (ZELLIJ_PANE_ID) when zellij can say which it is.
  """
  def rename_tab(project, name) do
    sockets = socket_env(project)
    action = fn args -> Run.capture("zellij", ["--session", project.session, "action" | args], env: sockets) end
    pane_id = System.get_env("ZELLIJ_PANE_ID")

    tab =
      with id when id != nil <- pane_id,
           {:ok, out} <- action.(["list-panes", "--json", "--tab"]),
           {:ok, panes} <- JSON.decode(out) do
        Enum.find_value(panes, fn p -> (not p["is_plugin"] and to_string(p["id"]) == id) && p["tab_id"] end)
      else
        _ -> nil
      end

    action.(["rename-tab" | if(tab, do: ["--tab-id", to_string(tab)], else: []) ++ [name]])
  end

  @doc """
  `%{stop: fn name, note -> ... end, start: fn name -> ... end}` for the watcher: replaces a server's
  pane in place, with a note while the switch runs, then with the server again. A server with no pane
  in the session (one the config gained after `up`) gets a new one.
  """
  def servers(project, log \\ &IO.puts/1) do
    sockets = socket_env(project)
    action_as = fn env, args -> Run.capture!("zellij", ["--session", project.session, "action" | args], env: env ++ sockets) end
    action = &action_as.([], &1)

    # A pane's id is found again each time, since replacing a pane gives the new one a new id.
    list = fn -> action.(["list-panes", "--json"]) |> JSON.decode!() |> Enum.reject(& &1["is_plugin"]) end

    find = fn panes, name ->
      match = project.servers[name][:match]

      Enum.find(panes, &(&1["title"] == name)) ||
        (match && Enum.find(panes, &Regex.match?(match, "#{&1["terminal_command"]} #{&1["pane_command"]}")))
    end

    # A new pane by the servers', not in the biggest space (zellij's own choice), which would halve the
    # main server's width. Before 0.45, zellij loses a pane opened with --near-current-pane.
    open = fn name, command, cwd, panes ->
      at = for n <- project.server_names, p = find.(panes, n), into: %{}, do: {n, p}
      place = if near_pane?(version()), do: Clawswap.Multiplexer.place(project, name, Map.keys(at))
      args = ["--name", name, "--cwd", cwd, "--" | command]

      case place do
        nil ->
          action.(["new-pane" | args])

        {neighbour, direction, share} ->
          out =
            action_as.([{"ZELLIJ_PANE_ID", to_string(at[neighbour]["id"])}], ["new-pane", "--near-current-pane", "--direction", to_string(direction) | args])

          # It opens at half the neighbour's space, and each resize takes 5% of the tab's height off it. Cosmetic: a
          # zellij that won't is left at that.
          tab = panes |> Enum.map(&(&1["pane_y"] + &1["pane_rows"])) |> Enum.max()
          steps = round((50 - share) / 5 * at[neighbour]["pane_rows"] / tab)
          resize = &["--session", project.session, "action", "resize", "--pane-id", &1, "decrease", "up"]

          with [id] <- Regex.run(~r/terminal_\d+/, out) do
            for _ <- 1..steps//1, do: Run.capture("zellij", resize.(id), env: sockets)
          end
      end
    end

    # Replaces a pane with one running `command`, closing the old pane (which ends what ran in it). A server
    # the session has no pane for (added to the config after the session started) gets a new pane.
    replace = fn name, command, cwd ->
      panes = list.()

      case find.(panes, name) do
        nil ->
          log.(~s(No "#{name}" pane in zellij session #{project.session}; opening one))
          open.(name, command, cwd, panes)

        pane ->
          action.(["new-pane", "--in-place", "--pane-id", "terminal_#{pane["id"]}", "--close-replaced-pane", "--name", name, "--cwd", cwd, "--" | command])
      end
    end

    %{
      stop: fn name, note ->
        server = project.servers[name]
        replace.(name, Clawswap.Multiplexer.hold(note), Path.expand(server.cwd, project.root))
        if server.port, do: Ports.free_port(server.port, log)
        :ok
      end,
      # Through bin/keep, as in the layout, so the pane stays when the server stops.
      start: fn name ->
        server = project.servers[name]
        replace.(name, Clawswap.Multiplexer.server_command(project, name), Path.expand(server.cwd, project.root))
        :ok
      end
    }
  end
end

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
  The layout `up` opens when the config names none: the servers stacked on the left, the watcher and the
  other panes on the right. The watcher finds the servers' panes by these names. With a `gate`, the servers
  wait for it to go (`Clawswap.Multiplexer.gated/2`).
  """
  def layout(project, gate \\ nil) do
    run = fn name, cwd, [program | args], focus ->
      ~s(pane name=#{kdl(name)} command=#{kdl(program)} cwd=#{kdl(Path.expand(cwd, project.root))}#{if focus, do: " focus=true"} {\n) <>
        ~s(    args #{Enum.map_join(args, " ", &kdl/1)}\n})
    end

    pane = fn
      # A pane with no command opens zellij's default shell there.
      name, %{command: nil, cwd: cwd}, focus ->
        ~s(pane name=#{kdl(name)} cwd=#{kdl(Path.expand(cwd, project.root))}#{if focus, do: " focus=true"})

      name, %{command: command, cwd: cwd}, focus ->
        run.(name, cwd, [keep() | List.wrap(command)], focus)
    end

    servers =
      project.server_names
      |> Enum.with_index()
      |> Enum.map(fn {n, i} -> run.(n, project.servers[n].cwd, Clawswap.Multiplexer.gated(Clawswap.Multiplexer.server_command(project, n), gate), i == 0) end)

    # From the config's folder, so the watcher loads the same config.
    watcher = pane.("clawswap", %{command: Clawswap.Multiplexer.watch(project), cwd: Path.dirname(project.file)}, servers == [])
    side = [watcher | Enum.map(project.pane_names, &pane.(&1, project.panes[&1], false))]
    column = fn panes, size -> ~s(pane split_direction="horizontal"#{if size, do: ~s( size="#{size}")} {\n#{indent(Enum.join(panes, "\n"), 4)}\n}) end

    body =
      if servers == [],
        do: column.(side, nil),
        else: ~s(pane split_direction="vertical" {\n#{indent(column.(servers, "60%"), 4)}\n#{indent(column.(side, nil), 4)}\n})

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
    action = fn args -> Run.capture!("zellij", ["--session", project.session, "action" | args], env: sockets) end

    # A pane's id is found again each time, since replacing a pane gives the new one a new id.
    find_pane = fn name ->
      panes = action.(["list-panes", "--json"]) |> JSON.decode!() |> Enum.reject(& &1["is_plugin"])
      match = project.servers[name][:match]

      Enum.find(panes, &(&1["title"] == name)) ||
        (match && Enum.find(panes, &Regex.match?(match, "#{&1["terminal_command"]} #{&1["pane_command"]}")))
    end

    # Replaces a pane with one running `command`, closing the old pane (which ends what ran in it). A server
    # the session has no pane for (added to the config after the session started) gets a new pane.
    replace = fn name, command, cwd ->
      case find_pane.(name) do
        nil ->
          log.(~s(No "#{name}" pane in zellij session #{project.session}; opening one))
          action.(["new-pane", "--name", name, "--cwd", cwd, "--" | command])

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

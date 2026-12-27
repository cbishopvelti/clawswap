defmodule Clawswap.TmuxTest do
  use ExUnit.Case, async: true

  alias Clawswap.{Config, Multiplexer, TestRepo, Tmux, Zellij}

  test "with a gate, the servers wait for it" do
    [first | _] = Tmux.commands(Config.normalise(TestRepo.bmx_config(), root: "/work/bmx"), "/g")

    assert ["new-session", "-s", "bmx", "-n", "bmx", "-c", "/work/bmx/backend", "--", "sh", "-c", _, "sh", "/g", _note, "env", "CLAWSWAP_SERVER=bmx/phx" | _] =
             first
  end

  test "builds the servers on the left, the watcher and the other panes on the right" do
    cmds = Tmux.commands(Config.normalise(TestRepo.bmx_config(), root: "/work/bmx"))
    names = for ["set-option", "-p", "-t", "=bmx:", "@clawswap", n] <- cmds, do: n
    # vite has no helpers under it: both have ports.
    assert names == ["phx", "clawswap", "docker", "shell", "vite"]
    # Under env with the marker that finds the port it's on (Clawswap.Ports.marker/2).
    assert ["new-session", "-s", "bmx", "-n", "bmx", "-c", "/work/bmx/backend", "--", "env", "CLAWSWAP_SERVER=bmx/phx", _keep, "iex -S mix phx.server"] =
             hd(cmds)

    assert Enum.any?(cmds, &match?(["split-window", "-h", "-t", "=bmx:", "-l", "40%" | _], &1))
    assert List.last(cmds) == ["select-pane", "-t", "=bmx:.{top-left}"]
  end

  test "a pane with no command is a plain shell" do
    assert ["split-window", "-v", "-t", "=r:", "-l", "65%", "-c", "/r"] in Tmux.commands(Config.normalise([panes: [shell: nil]], root: "/r"))
    assert Config.normalise([panes: [shell: [command: ""]]], root: "/r").panes["shell"].command == nil
  end

  test "splits a column evenly" do
    p = Config.normalise([panes: [a: [command: "a"], b: [command: "b"], c: [command: "c"]]], root: "/r")
    assert for(["split-window", "-v", "-t", "=r:", "-l", size | _] <- Tmux.commands(p), do: size) == ["75%", "66%", "50%"]
  end

  test "a server without a port goes in a short row under the ones with one" do
    p = Config.normalise([servers: [w: [command: "w", port: 1], a: [command: "a"], v: [command: "v", port: 2], b: [command: "b"]]], root: "/r")
    cmds = Tmux.commands(p)
    assert for(["set-option", "-p", "-t", "=r:", "@clawswap", n] <- cmds, do: n) == ["w", "clawswap", "a", "b", "v"]
    assert for(["split-window", way, "-t", "=r:", "-l", size | _] <- cmds, do: {way, size}) == [{"-h", "40%"}, {"-v", "25%"}, {"-h", "50%"}, {"-v", "50%"}]
  end

  test "keeps a ; at the end of an argument" do
    assert Tmux.layout(Config.normalise([servers: [w: [command: "echo hi;"]]], root: "/r")) =~ ~S('echo hi\;')
  end

  test "needs tmux 3.1 or newer" do
    refute Tmux.version_ok?([3, 0])
    assert Tmux.version_ok?([3, 1])
    assert Tmux.version_ok?([4, 0])
    refute Tmux.version_ok?(nil)
  end

  test "picks the configured multiplexer, else the one it runs in, else what's installed" do
    p = Config.normalise([], root: "/r")
    none = fn _ -> false end
    assert Multiplexer.pick(%{p | multiplexer: :tmux}, %{"ZELLIJ" => "0"}, none) == Tmux
    assert Multiplexer.pick(%{p | multiplexer: "zellij"}, %{"TMUX" => "x"}, none) == Zellij
    assert Multiplexer.pick(p, %{"TMUX" => "x"}, none) == Tmux
    assert Multiplexer.pick(p, %{"ZELLIJ" => "0"}, none) == Zellij
    assert Multiplexer.pick(%{p | layout: "my.kdl"}, %{}, &(&1 == Tmux)) == Zellij
    assert Multiplexer.pick(p, %{}, &(&1 == Tmux)) == Tmux
    assert Multiplexer.pick(p, %{}, fn _ -> true end) == Zellij
    assert_raise ArgumentError, fn -> Multiplexer.pick(%{p | multiplexer: :screen}, %{}, none) end
  end

  test "ends a session by name in whichever multiplexer has it" do
    assert Multiplexer.kill_session("clawswap-none", fn _ -> false end) == []

    if System.find_executable("tmux") do
      session = "clawswap-test-#{System.unique_integer([:positive])}.x"
      {_, 0} = System.cmd("tmux", ["new-session", "-d", "-s", String.replace(session, ".", "_"), "sleep 60"])
      assert Tmux.kill_session(session) == :ok
      assert Tmux.kill_session(session) == :none
    end
  end

  test "opens a pane for a server the session has none for (added to the config after up)" do
    if System.find_executable("tmux") do
      session = "clawswap-test-#{System.unique_integer([:positive])}"
      {_, 0} = System.cmd("tmux", ["new-session", "-d", "-s", session, "sleep 60"])

      try do
        project = Config.normalise([session: session, servers: [loader: [command: "sleep 61"]]], root: System.tmp_dir!())
        servers = Tmux.servers(project, fn _ -> :ok end)
        panes = fn -> System.cmd("tmux", ["list-panes", "-t", "=" <> session, "-F", "\#{@clawswap}"]) |> elem(0) |> String.split() end

        assert servers.stop.("loader", "Switching") == :ok
        assert panes.() == ["loader"]
        # Found by its name next time: no second pane.
        assert servers.start.("loader") == :ok
        assert panes.() == ["loader"]
      after
        Tmux.kill_session(session)
      end
    end
  end

  test "a server added to the config after up goes under the main one, not beside it" do
    if System.find_executable("tmux") do
      session = "clawswap-test-#{System.unique_integer([:positive])}"
      {_, 0} = System.cmd("tmux", ["new-session", "-d", "-x", "200", "-y", "50", "-s", session, "sleep 60"])
      {_, 0} = System.cmd("tmux", ["set-option", "-p", "-t", "=#{session}:", "@clawswap", "web"])

      try do
        config = [session: session, servers: [web: [command: "sleep 61", port: 1], app: [command: "sleep 61"], tunnel: [command: "sleep 61"]]]
        servers = Tmux.servers(Config.normalise(config, root: System.tmp_dir!()), fn _ -> :ok end)
        for name <- ["app", "tunnel"], do: servers.start.(name)

        {out, 0} = System.cmd("tmux", ["list-panes", "-t", "=" <> session, "-F", "\#{@clawswap} \#{pane_width} \#{pane_height}"])
        assert [["web", "200", web], ["app", _, app], ["tunnel", _, app]] = out |> String.split("\n", trim: true) |> Enum.map(&String.split/1)
        assert String.to_integer(app) * 2 < String.to_integer(web)
      after
        Tmux.kill_session(session)
      end
    end
  end

  test "takes the multiplexer from a YAML config" do
    %{dir: dir, work: work} = TestRepo.setup()

    try do
      File.write!("#{work}/clawswap.yml", "multiplexer: tmux\n")
      assert {:ok, p} = Config.load(work)
      assert Multiplexer.pick(p, %{"ZELLIJ" => "0"}, fn _ -> true end) == Tmux
    after
      File.rm_rf!(dir)
    end
  end
end

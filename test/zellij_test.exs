defmodule Clawswap.ZellijTest do
  use ExUnit.Case, async: true

  alias Clawswap.{Config, TestRepo, Zellij}

  test "writes a layout with the servers, the watcher and the other panes" do
    kdl = Zellij.layout(Config.normalise(TestRepo.bmx_config(), root: "/work/bmx"))
    for name <- ["phx", "vite", "clawswap", "docker"], do: assert(kdl =~ ~s(pane name="#{name}"))
    assert kdl =~ ~s(cwd="/work/bmx/backend" focus=true)
    assert kdl =~ ~r{pane name="phx" command="env" .*\n\s+args "CLAWSWAP_SERVER=bmx/phx" ".*bin/keep" "iex -S mix phx.server"}
    assert kdl =~ ~r{bin/clawswap" "watch"}
    # The servers come first, in the config's order.
    assert :binary.match(kdl, "\"phx\"") < :binary.match(kdl, "\"vite\"")
    # Quotes in commands survive.
    assert Zellij.layout(Config.normalise([panes: [q: [command: ~s(echo "hi")]]], root: "/r")) =~ ~s(args "echo \\"hi\\"")
  end

  test "with a gate, the servers wait for it and the other panes don't" do
    kdl = Zellij.layout(Config.normalise(TestRepo.bmx_config(), root: "/work/bmx"), "/work/bmx/.git/clawswap.catching-up")
    assert kdl =~ ~r{pane name="phx" command="sh" .*\n\s+args "-c" .* "/work/bmx/.git/clawswap.catching-up" .* "env" "CLAWSWAP_SERVER=bmx/phx"}
    refute kdl =~ ~r{pane name="clawswap" command="sh"}
  end

  test "a server without a port goes in a short row under the ones with one" do
    kdl = fn servers -> Zellij.layout(Config.normalise([servers: servers, panes: [shell: []]], root: "/r")) end
    a = kdl.(web: [command: "w", port: 1], app: [command: "a"])
    assert a =~ ~r/size="75%" \{\s+pane name="web".*size="25%" \{\s+pane name="app"/s
    assert length(Regex.scan(~r/focus=true/, a)) == 2
    # With no ports at all, they're all main servers.
    refute kdl.(web: [command: "w"], app: [command: "a"]) =~ ~s(size="25%")
  end

  test "a pane with no command is a plain shell" do
    kdl = Zellij.layout(Config.normalise([panes: [shell: [], sub: [cwd: "web"]]], root: "/r"))
    assert kdl =~ ~s(pane name="shell" cwd="/r"\n)
    assert kdl =~ ~s(pane name="sub" cwd="/r/web"\n)
  end

  test "needs zellij 0.44 or newer" do
    refute Zellij.version_ok?([0, 43, 1])
    assert Zellij.version_ok?([0, 44, 0])
    assert Zellij.version_ok?([1, 0, 0])
    refute Zellij.version_ok?(nil)
    # Placing a pane beside another one needs 0.45.
    refute Zellij.near_pane?([0, 44, 3])
    assert Zellij.near_pane?([0, 45, 0])
  end

  test "zellij's actions look for the session's sockets where the shell it was registered from does" do
    host = %{"XDG_RUNTIME_DIR" => "/run/user/1000", "TMPDIR" => "/var/folders/x/T/", "PATH" => "/bin"}
    assert Zellij.socket_env(%{host_env: host}) == [{"ZELLIJ_SOCKET_DIR", nil}, {"XDG_RUNTIME_DIR", "/run/user/1000"}, {"TMPDIR", "/var/folders/x/T/"}]
    assert Zellij.socket_env(%{host_env: nil}) == []
  end
end

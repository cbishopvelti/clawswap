defmodule Clawswap.TmuxLocaleTest do
  # Not async: it takes the locale out of the whole VM's environment.
  use ExUnit.Case, async: false

  alias Clawswap.{Config, Tmux}

  test "finds a server's pane when the daemon has no UTF-8 locale" do
    if System.find_executable("tmux") do
      session = "clawswap-test-#{System.unique_integer([:positive])}"
      locale = for k <- ~w(LANG LC_ALL LC_CTYPE), do: {k, System.get_env(k)}

      try do
        {_, 0} = System.cmd("tmux", ["new-session", "-d", "-s", session, "sleep 60"])
        {_, 0} = System.cmd("tmux", ["set-option", "-p", "-t", "#{session}:", "@clawswap", "web"])
        Enum.each(locale, fn {k, _} -> System.delete_env(k) end)

        project = Config.normalise([session: session, servers: [web: [command: "sleep 60"]]], root: "/tmp")
        assert Tmux.servers(project, fn _ -> :ok end).stop.("web", "Switching") == :ok
      after
        Enum.each(locale, fn {k, v} -> if v, do: System.put_env(k, v) end)
        System.cmd("tmux", ["kill-session", "-t", "=#{session}"])
      end
    end
  end
end

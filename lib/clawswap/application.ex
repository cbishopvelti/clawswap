defmodule Clawswap.Application do
  @moduledoc """
  clawswap's OTP app. On its own it runs the task supervisor and an empty list of projects
  (`Clawswap.Projects`); `clawswap daemon` adds the web endpoint, which serves every project registered
  with it (`start_daemon/1`).
  """

  use Application

  @impl true
  def start(_type, _args) do
    # clawswap may run on another Elixir than your project: what it starts in your repo gets yours back.
    # (The daemon leaves its own alone: each project's commands get the environment it was registered with.)
    Clawswap.HostEnv.restore()

    children = [
      {Task.Supervisor, name: Clawswap.TaskSupervisor},
      {Registry, keys: :unique, name: Clawswap.Registry},
      # GET /p/<id>/events streams, by project id (ClawswapWeb.Api.notify/2), and GET /focus/events streams,
      # under Clawswap.Projects.focus_listeners/0.
      {Registry, keys: :duplicate, name: Clawswap.Listeners},
      {DynamicSupervisor, name: Clawswap.ProjectSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Clawswap.Supervisor)
  end

  @doc """
  Starts the daemon on `port`: the projects, the Stream Deck's owner, the shared smee.io channel and the endpoint, under the app's
  supervisor. Options: `idle_ms` (the daemon stops after that long with no projects; nil for never).
  """
  def start_daemon(port, opts \\ []) do
    endpoint = Application.get_env(:clawswap, ClawswapWeb.Endpoint, [])
    # A stopping daemon closes the pages' event streams at once rather than after Bandit's 15 seconds: a
    # page only reconnects (to the daemon `clawswap up` starts next) once its stream has closed.
    # Every IPv4 address, so a page at this machine's network address reaches it there; ClawswapWeb.ThisMachine
    # turns away every other machine but the devices signed in to it.
    http = [ip: {0, 0, 0, 0}, port: port, thousand_island_options: [shutdown_timeout: 500]]
    Application.put_env(:clawswap, ClawswapWeb.Endpoint, Keyword.merge(endpoint, http: http, server: true))
    :persistent_term.put({__MODULE__, :port}, port)

    # How long a project `clawswap up` registered waits for its pane to follow it (the daemon's default
    # when unset). The browser tests shorten it to see a slow catch-up keep its project.
    first_attach_ms = env_ms("CLAWSWAP_FIRST_ATTACH_MS")

    projects =
      {Clawswap.Projects,
       on_change: &ClawswapWeb.View.projects_changed/0,
       idle_ms: Keyword.get(opts, :idle_ms),
       first_attach_ms: first_attach_ms,
       on_idle: fn ->
         Clawswap.Watcher.log("No projects for a while; the daemon stops (clawswap up starts it again)")
         System.stop(0)
       end,
       project_opts: [on_change: &ClawswapWeb.View.broadcast/2, on_debug: &ClawswapWeb.DebugView.broadcast/2]}

    {:ok, _} = Supervisor.start_child(Clawswap.Supervisor, {Clawswap.DeckOwner, on_change: &ClawswapWeb.View.deck_changed/0})
    {:ok, _} = Supervisor.start_child(Clawswap.Supervisor, {Clawswap.Devices, on_change: &ClawswapWeb.View.devices_changed/1})
    # Before the projects, whose watchers follow it.
    {:ok, _} = Supervisor.start_child(Clawswap.Supervisor, Clawswap.SharedSmee)
    {:ok, _} = Supervisor.start_child(Clawswap.Supervisor, projects)
    # The Claude Code keys' link to the Firefox extension.
    {:ok, _} = Supervisor.start_child(Clawswap.Supervisor, Clawswap.ClaudeWeb)
    {:ok, _} = Supervisor.start_child(Clawswap.Supervisor, ClawswapWeb.Endpoint)
    Clawswap.Watcher.log("clawswap daemon on http://127.0.0.1:#{port}")
    :ok
  end

  defp env_ms(name) do
    case Integer.parse(System.get_env(name) || "") do
      {ms, ""} when ms > 0 -> ms
      _ -> nil
    end
  end

  @doc "The daemon's port (nil outside it)."
  def port, do: :persistent_term.get({__MODULE__, :port}, nil)
end

defmodule ClawswapWeb.Api do
  @moduledoc """
  The daemon's JSON API. Each project's is under /p/<id> (its id: `Clawswap.Config`'s, from its session's
  name); the same paths without it answer for the selected project (`Clawswap.Projects.selected/0`), so a
  Stream Deck key or a script that names no project follows whichever is selected.

      GET  /p/<id>/state                    the watcher's state (see docs/api.html)
      GET  /p/<id>/events                   the same state as Server-Sent Events: now, then each time it
                                            changes, so a page can listen rather than poll /state
      POST /p/<id>/switch  {"branch": ...}  202, then follow /state's switch
      POST /p/<id>/pull                     the checkout's branch; 202 (switch.pull), or "Already up to date"
      POST /p/<id>/refresh                  look at GitHub now
      POST /p/<id>/claude  {"branch": ...}  open the Claude Code thread that made the branch (the checkout's
                                            without one) in the browser; 200 {"url": ...} or 404
      POST /p/<id>/walk    {"name": ...}    202, then follow /state's walk
      POST /p/<id>/smee    {"url": ...}     follow this smee.io channel from now on (clawswap smee <url> sends it),
                           {"shared": true}  or the daemon's shared one (clawswap smee)
      POST /p/<id>/focus                    the project's page is in view: makes it the focused project, and
                                            selects it (the branch page and the debug panel send it); 200
                                            {project, root, at}
      GET  /p/<id>/debug/screenshot.png     the debug panel's last screenshot of its Chrome (404 when none)
      POST /p/<id>/down                     stops the project (clawswap down) and keeps its session's panes
                                            from registering it again until clawswap up; 200 {down, projects}
      GET  /p/<id>/log                      the project's log, then each new line as it comes (the
                                            session's clawswap pane follows it; the project stays while one does)

      GET  /projects                        {"projects": [{id, name, root, port}], "selected": id,
                                            "focused": {project, root, at} or null}
      GET  /focus/events                    the focused project as Server-Sent Events: now, then each time
                                            a page reports, so a tool can follow the project you're looking at
      POST /select  {"project": id}         selects a project ({"next": true}: the one after the selected one)
      GET  /daemon                          {"clawswap": "daemon", "port": ..., "pid": ...}
      POST /daemon/devices {"token", "user_agent", "ip", "via"}
                                            for an app on this machine that has signed its user in: the
                                            device's token back if it's still signed in, else a new one
                                            ({token, cookie, max_age}), for the app to set as that cookie
      POST /daemon/devices/forget {"token"} the app's sign-out: forgets that device
      GET  /claude/web                      the Claude Code keys' view of Firefox: {claude, app, listening,
                                            pr} (Clawswap.ClaudeWeb.status/0), or {"error"}
      POST /claude/voice                    presses Claude's mic button (starts or stops listening)
      POST /claude/send                     presses Claude's Send button
      POST /claude/clear                    empties the prompt
      POST /claude/type {"words": ..., "send": true?}
                                            types the words at the end of the prompt (a words key's), and with
                                            send presses Claude's Send button straight away
      POST /claude/focus                    brings the Claude Code tab forward, the cursor in the prompt
      POST /claude/next, /claude/previous   opens the next (or previous) thread in Claude's list
      POST /claude/orchestrator             puts the cursor in the orchestrator's prompt box (the project's own chat)
      POST /claude/threads                  shows the project's list of threads; again, the thread it left
                                            (each 200 with what it did, or 422 {"error"}; this machine only)
      GET  /claude/extension/events         for the Firefox extension: the keys' commands, as Server-Sent
                                            Events ({id, op})
      POST /claude/extension/report {...}   for the extension: what it sees ({claude, app, listening})
      POST /claude/extension/done {"id", "ok", "result" | "error"}
                                            for the extension: how a command went
      POST /daemon/projects {"cwd", "env"}  registers the project whose config is found from cwd, with the
                                            shell's environment (`clawswap up` and `clawswap watch` do);
                                            with "from_pane": true (watch), 410 for a project taken down

  It answers this machine and the devices signed in to it (`ClawswapWeb.ThisMachine`; one that hasn't
  gets a 401 with `"signin": true`), and browsers only from a project's origins (its servers', and any its
  config adds), for that project's paths: a page elsewhere can't make the browser send a JSON POST here
  without a preflight, which only those origins pass. Registering takes no browser at all, and only
  this machine, as it runs the config's code. The Host check stops DNS rebinding. Other paths go on to the pages.
  """

  @behaviour Plug

  import Plug.Conn

  alias Clawswap.{Project, ProjectLog, Projects, Watcher}

  @project_paths ["/state", "/switch", "/pull", "/refresh", "/claude", "/walk", "/smee", "/focus", "/debug/screenshot.png"]
  @claude_paths ["/claude/web", "/claude/voice", "/claude/send", "/claude/clear", "/claude/type"] ++
                  ["/claude/focus", "/claude/next", "/claude/previous", "/claude/orchestrator", "/claude/threads"]
  # The Firefox extension's (firefox/): its command stream, its reports and its answers. A page may not call
  # them, but the extension may: its origin is moz-extension://<id>.
  @extension_paths ["/claude/extension/events", "/claude/extension/report", "/claude/extension/done"]
  @daemon_paths [
    "/projects",
    "/select",
    "/daemon",
    "/daemon/projects",
    "/daemon/devices",
    "/daemon/devices/forget",
    "/focus/events" | @claude_paths ++ @extension_paths
  ]
  # For programs on this machine, never a browser: they run a config's code, or let a device in.
  # And the Claude Code keys': they drive Claude Code in Firefox.
  @machine_only [{:daemon, "/daemon/projects"}, {:daemon, "/daemon/devices"}, {:daemon, "/daemon/devices/forget"}] ++
                  for(path <- @claude_paths ++ @extension_paths, do: {:daemon, path})
  # The log's stream says something this often, so a pane that went away is noticed.
  @log_beat_ms 15_000

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{request_path: path} = conn, _opts) do
    case route(path) do
      nil -> conn
      route -> serve(conn, route)
    end
  end

  @doc "Whether `path` is one of the API's (not a page's)."
  def api_path?(path), do: route(path) != nil

  # {:project, id or "selected", path} | {:daemon, path} | nil (a page's)
  defp route("/p/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [id, sub] when id != "" -> if(("/" <> sub) in ["/log", "/events", "/down" | @project_paths], do: {:project, id, "/" <> sub})
      _ -> nil
    end
  end

  defp route(path) when path in @project_paths, do: {:project, "selected", path}
  defp route(path) when path in @daemon_paths, do: {:daemon, path}
  defp route(_), do: nil

  defp serve(conn, route) do
    project = with {:project, id, _} <- route, do: Projects.get(id)
    port = Clawswap.Application.port() || conn.port
    origin = conn |> get_req_header("origin") |> List.first()
    own = ["http://localhost:#{port}", "http://127.0.0.1:#{port}"]
    origins = if is_map(project), do: MapSet.union(project.origins, MapSet.new(own)), else: MapSet.new(own)

    extension = route in for(path <- @extension_paths, do: {:daemon, path}) and origin != nil and String.starts_with?(origin, "moz-extension://")

    allowed =
      origin &&
        (extension || MapSet.member?(origins, origin) || moved_server_origin?(project, origin) || own_address_origin?(project, origin)) &&
        origin

    # With credentials: a page on another device sends its clawswap_device cookie (ClawswapWeb.ThisMachine).
    conn =
      if allowed,
        do:
          conn
          |> put_resp_header("access-control-allow-origin", allowed)
          |> put_resp_header("access-control-allow-credentials", "true")
          |> put_resp_header("vary", "Origin"),
        else: conn

    peer = conn.assigns[:clawswap_peer] || :this_machine

    cond do
      not ClawswapWeb.ThisMachine.own_host?(conn.host) || (origin && !allowed) || (origin != nil and route in @machine_only and not extension) ->
        json(conn, 403, %{error: "Forbidden"})

      route in @machine_only and peer != :this_machine ->
        json(conn, 403, %{error: "Forbidden"})

      conn.method == "OPTIONS" ->
        conn
        |> put_resp_header("access-control-allow-methods", "GET, POST")
        |> put_resp_header("access-control-allow-headers", "Content-Type")
        |> send_resp(204, "")
        |> halt()

      # Another device that hasn't signed in: its clawswap bar offers to (ClawswapWeb.ThisMachine's form).
      peer == :guest ->
        json(conn, 401, %{error: "Sign this device in first", signin: true})

      match?({:project, _, _}, route) and project == nil ->
        {:project, id, _} = route
        json(conn, 404, %{error: if(id == "selected", do: "No projects yet (clawswap up starts one)", else: "No project #{id} (clawswap up starts it)")})

      true ->
        dispatch(conn, route, project)
    end
  end

  # A page from one of the project's servers that took another port because its own was taken (Vite moves
  # to the next one). Only looked for when the origin isn't one of the project's, as it reads /proc.
  defp moved_server_origin?(project, origin) when is_map(project) do
    Enum.any?(project.server_names, fn name ->
      port = project.servers[name][:port]
      moved = port && Clawswap.Ports.server_port(project, name)
      moved != port and origin in ["http://localhost:#{moved}", "http://127.0.0.1:#{moved}"]
    end)
  end

  defp moved_server_origin?(_, _), do: false

  # A page from one of the project's servers opened at this machine's own network address
  # (http://192.168.1.20:4000, in a browser on this machine), not localhost: the same server, so the
  # same as its localhost origin. Only this machine's own addresses, and only the servers' ports.
  defp own_address_origin?(project, origin) when is_map(project) do
    case URI.parse(origin) do
      %URI{scheme: "http", host: host, port: port} when is_binary(host) ->
        server_ports =
          for name <- project.server_names, port = project.servers[name][:port], port, do: [port, Clawswap.Ports.server_port(project, name)]

        port in [Clawswap.Application.port() | List.flatten(server_ports)] and host != "localhost" and
          ClawswapWeb.ThisMachine.own_host?(host)

      _ ->
        false
    end
  end

  defp own_address_origin?(_, _), do: false

  defp dispatch(conn, {:daemon, "/daemon"}, _), do: json(conn, 200, %{clawswap: "daemon", port: Clawswap.Application.port(), pid: System.pid()})
  defp dispatch(conn, {:daemon, "/projects"}, _), do: json(conn, 200, %{projects: Projects.list(), selected: Projects.selected(), focused: Projects.focused()})
  defp dispatch(conn, {:daemon, "/focus/events"}, _) when conn.method == "GET", do: stream_focus(conn)

  defp dispatch(conn, {:daemon, "/claude/extension/events"}, _) when conn.method == "GET", do: stream_commands(conn)

  defp dispatch(conn, {:daemon, "/claude/web"}, _) when conn.method == "GET" do
    case Clawswap.ClaudeWeb.status() do
      {:error, message} -> json(conn, 200, %{error: message})
      status -> json(conn, 200, status)
    end
  end

  defp dispatch(conn, {:project, _, "/state"}, project) when conn.method == "GET", do: json(conn, 200, Watcher.state(watcher(project)))

  defp dispatch(conn, {:project, _, "/debug/screenshot.png"}, project) when conn.method == "GET" do
    case Clawswap.Walkthrough.Debugger.screenshot(Project.via(project.id, :debugger)) do
      nil -> json(conn, 404, %{error: "No screenshot yet"})
      png -> conn |> put_resp_header("content-type", "image/png") |> put_resp_header("cache-control", "no-store") |> send_resp(200, png) |> halt()
    end
  end

  defp dispatch(conn, {:project, _, "/log"}, project) when conn.method == "GET", do: follow_log(conn, project.id)
  defp dispatch(conn, {:project, _, "/events"}, project) when conn.method == "GET", do: stream_state(conn, project)

  defp dispatch(conn, route, project) do
    if conn.method != "POST" or not String.starts_with?(conn |> get_req_header("content-type") |> List.first() || "", "application/json") do
      json(conn, 404, %{error: "Not found"})
    else
      {:ok, body, conn} = read_body(conn, length: 4_000_000)
      post(conn, route, decode(body), project)
    end
  end

  defp post(conn, {:daemon, "/daemon/projects"}, body, _) do
    env = for {k, v} <- body["env"] || %{}, is_binary(k) and is_binary(v), into: %{}, do: {k, v}

    case body["cwd"] do
      cwd when is_binary(cwd) and cwd != "" ->
        case Projects.register(cwd, env, from_pane: body["from_pane"] == true) do
          {:ok, project} -> json(conn, 200, %{id: project.id, name: project.name, root: project.root, url: Clawswap.Config.url(project, :clawswap, "")})
          {:error, :down} -> json(conn, 410, %{error: "Taken down with clawswap down; clawswap up starts it again", down: true})
          {:error, message} -> json(conn, 422, %{error: message})
        end

      _ ->
        json(conn, 400, %{error: ~s(Expected {"cwd": "...", "env": {...}})})
    end
  end

  # An app on this machine that has signed its user in lets the user's device in too (Clawswap.Devices.vouch/4).
  defp post(conn, {:daemon, "/daemon/devices"}, body, _) do
    name = ClawswapWeb.ThisMachine.device_name(string(body["user_agent"]) || "")
    name = if is_binary(body["via"]) and body["via"] != "", do: "#{name}, via #{body["via"]}", else: name
    token = Clawswap.Devices.vouch(string(body["token"]), name, string(body["ip"]))
    json(conn, 200, %{token: token, cookie: Clawswap.Devices.cookie(), max_age: Clawswap.Devices.cookie_max_age()})
  end

  defp post(conn, {:daemon, "/daemon/devices/forget"}, body, _) do
    Clawswap.Devices.forget_token(string(body["token"]) || "")
    json(conn, 200, %{})
  end

  defp post(conn, {:daemon, "/select"}, body, _) do
    result =
      if body["next"] == true, do: {:ok, Projects.select_next()}, else: with(:ok <- Projects.select(to_string(body["project"])), do: {:ok, body["project"]})

    case result do
      {:ok, nil} -> json(conn, 404, %{error: "No projects yet"})
      {:ok, id} -> json(conn, 200, %{selected: id})
      {:error, message} -> json(conn, 404, %{error: message})
    end
  end

  defp post(conn, {:daemon, "/claude/extension/report"}, body, _) do
    Clawswap.ClaudeWeb.report(body)
    json(conn, 200, %{})
  end

  defp post(conn, {:daemon, "/claude/extension/done"}, body, _) do
    answer = if body["ok"] == true, do: {:ok, body["result"] || %{}}, else: {:error, to_string(body["error"] || "The extension couldn't")}
    if is_integer(body["id"]), do: Clawswap.ClaudeWeb.done(body["id"], answer)
    json(conn, 200, %{})
  end

  defp post(conn, {:daemon, "/claude/type"}, body, _) do
    with words when is_binary(words) <- body["words"], words when words != "" <- String.trim(words) do
      type = if body["send"] == true, do: &Clawswap.ClaudeWeb.type_and_send/1, else: &Clawswap.ClaudeWeb.type/1
      claude_answer(conn, type.(words))
    else
      _ -> json(conn, 422, %{error: "No words to type"})
    end
  end

  defp post(conn, {:daemon, "/claude/" <> key}, _body, _)
       when key in ["voice", "send", "clear", "focus", "next", "previous", "orchestrator", "threads"] do
    fun =
      %{
        "voice" => :voice,
        "send" => :submit,
        "clear" => :clear,
        "focus" => :focus,
        "next" => :next_thread,
        "previous" => :previous_thread,
        "orchestrator" => :orchestrator,
        "threads" => :threads
      }[key]

    claude_answer(conn, apply(Clawswap.ClaudeWeb, fun, []))
  end

  defp post(conn, {:project, _, "/down"}, _body, project) do
    Projects.down(project.id)
    json(conn, 200, %{down: project.id, projects: Projects.list()})
  end

  defp post(conn, {:project, _, "/refresh"}, _body, project), do: json(conn, 200, Watcher.refresh(watcher(project)))
  defp post(conn, {:project, _, "/switch"}, body, project), do: answer(conn, Watcher.switch_to(watcher(project), string(body["branch"])))
  defp post(conn, {:project, _, "/pull"}, _body, project), do: answer(conn, Watcher.pull(watcher(project)))

  defp post(conn, {:project, _, "/claude"}, body, project) do
    case Watcher.open_claude(watcher(project), string(body["branch"])) do
      {:ok, url} -> json(conn, 200, %{url: url})
      {:error, status, message} -> json(conn, status, %{error: message})
    end
  end

  defp post(conn, {:project, _, "/focus"}, _body, project) do
    case Projects.focus(project.id) do
      {:ok, focused} -> json(conn, 200, focused)
      {:error, message} -> json(conn, 404, %{error: message})
    end
  end

  defp post(conn, {:project, _, "/walk"}, body, project), do: answer(conn, Watcher.walk(watcher(project), string(body["name"])))

  defp post(conn, {:project, _, "/smee"}, body, project) do
    case body do
      %{"url" => "http" <> _ = url} -> answer(conn, Watcher.set_smee(watcher(project), url))
      %{"shared" => true} -> answer(conn, Watcher.set_smee(watcher(project), nil))
      _ -> json(conn, 400, %{error: "Expected {\"url\": \"https://smee.io/...\"} or {\"shared\": true}"})
    end
  end

  defp post(conn, _route, _body, _project), do: json(conn, 404, %{error: "Not found"})

  defp decode(body) do
    case JSON.decode(if(body == "", do: "{}", else: body)) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp watcher(project), do: Project.via(project.id, :watcher)
  defp string(nil), do: ""
  defp string(value), do: to_string(value)

  @doc """
  A project's state changed (its watcher's on_change, through `ClawswapWeb.View.broadcast/2`): sends it to
  each open /p/<id>/events stream.
  """
  def notify(id, state) do
    if Process.whereis(Clawswap.Listeners),
      do: Registry.dispatch(Clawswap.Listeners, id, fn entries -> for {pid, _} <- entries, do: send(pid, {:clawswap_state, state}) end)

    :ok
  end

  # The state now, then each change, as Server-Sent Events, until the browser goes. A comment line every
  # beat (@log_beat_ms; config :events_beat_ms for tests) keeps proxies and idle timeouts from closing it, and notices a browser that went away.
  # A project that's gone ends the stream; the page's EventSource then gets a 404 and stops.
  defp stream_state(conn, project) do
    {:ok, _} = Registry.register(Clawswap.Listeners, project.id, nil)

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-store")
      |> send_chunked(200)

    try do
      case event(conn, Watcher.state(watcher(project))) do
        {:ok, conn} -> state_loop(conn, project.id)
        {:error, _} -> halt(conn)
      end
    catch
      :exit, _ -> halt(conn)
    after
      Registry.unregister(Clawswap.Listeners, project.id)
    end
  end

  defp state_loop(conn, id) do
    receive do
      {:clawswap_state, state} -> next_event(conn, id, event(conn, state))
    after
      Application.get_env(:clawswap, :events_beat_ms, @log_beat_ms) ->
        if Projects.get(id), do: next_event(conn, id, chunk(conn, ": beat\n\n")), else: halt(conn)
    end
  end

  defp next_event(_conn, id, {:ok, conn}), do: state_loop(conn, id)
  defp next_event(conn, _id, {:error, _}), do: halt(conn)

  defp event(conn, state), do: chunk(conn, "data: " <> JSON.encode!(state) <> "\n\n")

  # The focused project now (null for none), then each time a page reports one, as Server-Sent Events,
  # until the client goes or the daemon's projects stop. Beats as /events does.
  defp stream_focus(conn) do
    {:ok, _} = Registry.register(Clawswap.Listeners, Projects.focus_listeners(), nil)

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-store")
      |> send_chunked(200)

    try do
      case event(conn, Projects.focused()) do
        {:ok, conn} -> focus_loop(conn)
        {:error, _} -> halt(conn)
      end
    catch
      :exit, _ -> halt(conn)
    after
      Registry.unregister(Clawswap.Listeners, Projects.focus_listeners())
    end
  end

  # The keys' commands for the Firefox extension, as they come, until it goes. The newest stream gets them.
  defp stream_commands(conn) do
    :ok = Clawswap.ClaudeWeb.listen()

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-store")
      |> send_chunked(200)

    # First, a hash of the extension's files in clawswap's checkout: an extension loaded straight from the
    # checkout (clawswap firefox --dev) reloads itself when it's not what it loaded.
    with {:ok, conn} <- chunk(conn, ": listening\n\n"),
         {:ok, conn} <- event(conn, %{op: "hello", files: Clawswap.Firefox.hash()}) do
      command_loop(conn)
    else
      {:error, _} -> halt(conn)
    end
  end

  # A Claude Code key's answer: 200 and what was done, or 422 and why not.
  defp claude_answer(conn, {:ok, done}), do: json(conn, 200, done)
  defp claude_answer(conn, {:error, message}), do: json(conn, 422, %{error: if(is_binary(message), do: message, else: inspect(message))})

  defp command_loop(conn) do
    receive do
      {:claude_command, command} ->
        case event(conn, command) do
          {:ok, conn} -> command_loop(conn)
          {:error, _} -> halt(conn)
        end
    after
      Application.get_env(:clawswap, :events_beat_ms, @log_beat_ms) ->
        with true <- Process.whereis(Clawswap.ClaudeWeb) != nil,
             {:ok, conn} <- chunk(conn, ": beat\n\n") do
          command_loop(conn)
        else
          _ -> halt(conn)
        end
    end
  end

  defp focus_loop(conn) do
    receive do
      {:clawswap_focus, focused} -> next_focus(conn, event(conn, focused))
    after
      Application.get_env(:clawswap, :events_beat_ms, @log_beat_ms) ->
        if Process.whereis(Projects), do: next_focus(conn, chunk(conn, ": beat\n\n")), else: halt(conn)
    end
  end

  defp next_focus(_conn, {:ok, conn}), do: focus_loop(conn)
  defp next_focus(conn, {:error, _}), do: halt(conn)

  # The log so far, then each write as it comes, until the pane goes. A reload starts the project's log
  # again; the stream carries on with the new one.
  defp follow_log(conn, id) do
    :ok = Projects.attach(id)
    conn = conn |> put_resp_header("content-type", "text/plain; charset=utf-8") |> put_resp_header("cache-control", "no-store") |> send_chunked(200)

    try do
      log_loop(conn, id, attach_log(id))
    after
      Projects.detach(id)
    end
  end

  defp attach_log(id, tries \\ 50) do
    case Project.whereis(id, :log) do
      nil when tries > 0 ->
        Process.sleep(100)
        attach_log(id, tries - 1)

      nil ->
        nil

      log ->
        :ok = ProjectLog.attach(log)
        Process.monitor(log)
    end
  end

  defp log_loop(conn, _id, nil) do
    chunk(conn, "\e[36m[clawswap]\e[0m The project stopped\n")
    halt(conn)
  end

  defp log_loop(conn, id, ref) do
    receive do
      {:clawswap_log, text} ->
        continue(conn, id, ref, chunk(conn, text))

      {:DOWN, ^ref, :process, _, _} ->
        log_loop(conn, id, attach_log(id))
    after
      @log_beat_ms -> continue(conn, id, ref, chunk(conn, "\e[0m"))
    end
  end

  defp continue(_conn, id, ref, {:ok, conn}), do: log_loop(conn, id, ref)
  defp continue(conn, _id, _ref, {:error, _}), do: halt(conn)

  defp answer(conn, {:ok, state}), do: json(conn, 202, state)
  defp answer(conn, {:error, status, message}), do: json(conn, status, %{error: message})

  defp json(conn, status, body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, JSON.encode!(body))
    |> halt()
  end
end

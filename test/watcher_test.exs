defmodule Clawswap.WatcherTest do
  # The watcher against a throwaway origin and clone, with stand-ins for the zellij panes and update steps.
  use ExUnit.Case

  alias Clawswap.{Config, TestRepo, Watcher}

  setup do
    repo = TestRepo.setup()
    project = Config.normalise(TestRepo.bmx_config(), root: repo.work)
    me = self()

    # No gh and no token, so the list is every branch.
    path = System.get_env("PATH")
    token = System.get_env("GITHUB_TOKEN")
    System.put_env("PATH", "/usr/bin:/bin")
    System.delete_env("GITHUB_TOKEN")

    on_exit(fn ->
      System.put_env("PATH", path)
      if token, do: System.put_env("GITHUB_TOKEN", token)
      File.rm_rf!(repo.dir)
    end)

    start = fn opts ->
      servers = %{
        stop: fn name, _note -> send(me, {:call, "stop #{name}"}) end,
        start: fn name -> send(me, {:call, "start #{name}"}) end,
        wait_for_port: fn _port, _ms -> :ok end
      }

      start_supervised!(
        {Watcher,
         Keyword.merge(
           [
             name: nil,
             project: project,
             servers: servers,
             run_step: fn step ->
               send(me, {:call, step.name})
               :ok
             end,
             exit: &send(me, {:exit, &1}),
             quiet: true,
             head_ms: nil
           ],
           opts
         )}
      )
    end

    Map.merge(repo, %{project: project, start: start})
  end

  defp calls(acc \\ []) do
    receive do
      {:call, c} -> calls([c | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp finished?(w), do: match?(%{phase: p} when p != "running", Watcher.state(w).switch)

  test "lists branches, switches, runs only the needed steps and restarts the servers", %{work: work, start: start} do
    w = start.([])
    state = Watcher.refresh(w)
    assert Enum.map(state.branches, & &1.branch) == ["claude-main", "claude/new-thing"]
    assert Enum.at(state.branches, 1).short == "new-thing"
    assert state.current.branch == "claude-main"
    assert state.project == "bmx"

    assert {:ok, _} = Watcher.switch_to(w, "claude/new-thing")
    TestRepo.until(fn -> finished?(w) end)
    assert Watcher.state(w).switch.phase == "done"
    assert calls() == ["stop phx", "stop vite", "npm", "schema", "access", "start phx", "start vite"]
    TestRepo.until(fn -> Watcher.state(w).current.branch == "claude/new-thing" end)

    # An unknown branch is refused, and so is a switch with uncommitted changes.
    assert {:error, 404, _} = Watcher.switch_to(w, "nope")
    File.write!("#{work}/frontend/package.json", "{ }\n")
    assert {:error, 409, "Uncommitted" <> _} = Watcher.switch_to(w, "claude-main")
    assert Watcher.state(w).switch.phase == "failed"
  end

  test "a failed step leaves it and the steps after it owed for next time", %{project: project, start: start} do
    me = self()

    fail = fn
      %{name: "schema"} ->
        {:error, "boom"}

      step ->
        send(me, {:call, step.name})
        :ok
    end

    w = start.(run_step: fail)
    Watcher.refresh(w)

    assert {:ok, _} = Watcher.switch_to(w, "claude/new-thing")
    TestRepo.until(fn -> finished?(w) end)
    assert Watcher.state(w).switch.phase == "failed"
    assert Config.owed(project) == ["schema", "access"]
    {_, pending} = Config.pending_steps(project)
    assert Enum.map(pending, & &1.name) == ["schema", "access"]
  end

  test "shows a switch as running as soon as it's asked for, before the refresh it waits for", %{start: start} do
    me = self()
    w = start.(on_change: &send(me, {:changed, &1.switch}))
    Watcher.refresh(w)

    flush = fn flush ->
      receive do
        {:changed, _} -> flush.(flush)
      after
        0 -> :ok
      end
    end

    flush.(flush)

    assert {:ok, _} = Watcher.switch_to(w, "claude/new-thing")
    # The first thing it broadcasts is the queued switch, before the fetch; then the real one.
    assert_received {:changed, %{phase: "running", step: "Fetching", queued: true, target: "claude/new-thing"}}
    TestRepo.until(fn -> finished?(w) end)
    assert Watcher.state(w).switch.phase == "done"
    refute Map.has_key?(Watcher.state(w).switch, :queued)

    # A branch that isn't listed puts back the switch it showed over.
    assert {:error, 404, _} = Watcher.switch_to(w, "nope")
    assert %{phase: "done", target: "claude/new-thing"} = Watcher.state(w).switch
  end

  test "waits for the servers' ports before a switch is done, and fails one that never opens", %{project: project, start: start} do
    me = self()

    servers = fn answer ->
      %{
        stop: fn _, _ -> :ok end,
        start: fn name -> send(me, {:call, "start #{name}"}) end,
        wait_for_port: fn port, _ms ->
          send(me, {:call, "wait #{port}"})
          answer
        end
      }
    end

    w = start.(servers: servers.(:ok))
    assert {:ok, _} = Watcher.switch_to(w, "claude/new-thing")
    TestRepo.until(fn -> finished?(w) end)
    assert %{phase: "done", doneAt: at} = Watcher.state(w).switch
    assert is_integer(at)

    assert Enum.filter(calls(), &String.starts_with?(&1, ["start", "wait"])) == [
             "start phx",
             "start vite",
             "wait #{project.servers["phx"].port}",
             "wait #{project.servers["vite"].port}"
           ]

    stop_supervised!(Watcher)

    w = start.(servers: servers.(:timeout))
    assert {:ok, _} = Watcher.switch_to(w, "claude-main")
    TestRepo.until(fn -> finished?(w) end)
    assert %{phase: "failed", error: "phx didn't listen on port " <> _} = switch = Watcher.state(w).switch
    refute Map.has_key?(switch, :doneAt)
  end

  # PR #40: a page or app that polls /state reloads when switch.doneAt changes to a new time. doneAt is
  # gone while the next switch runs, so reloading on it going away loads the app while its server is down.
  test "each finished switch gets a new doneAt, with none while the next one runs", %{start: start} do
    me = self()
    # Once set, the next step waits for the test's :go, so the test can look at a switch that's running.
    hold = :atomics.new(1, [])

    run_step = fn _step ->
      if :atomics.exchange(hold, 1, 0) == 1 do
        send(me, {:holding, self()})

        receive do
          :go -> :ok
        after
          5000 -> :ok
        end
      end

      :ok
    end

    w = start.(run_step: run_step)

    assert {:ok, _} = Watcher.switch_to(w, "claude/new-thing")
    TestRepo.until(fn -> finished?(w) end)
    assert %{phase: "done", doneAt: first} = Watcher.state(w).switch

    :atomics.put(hold, 1, 1)
    assert {:ok, _} = Watcher.switch_to(w, "claude-main")
    assert_receive {:holding, step}, 5000
    assert %{phase: "running"} = switch = Watcher.state(w).switch
    refute Map.has_key?(switch, :doneAt)

    send(step, :go)
    TestRepo.until(fn -> finished?(w) end)
    assert %{phase: "done", doneAt: second} = Watcher.state(w).switch
    assert second > first
  end

  test "restarts itself after a switch that changed the config", %{work: work, start: start} do
    TestRepo.write("#{work}/clawswap.exs", "[]\n")
    TestRepo.git(work, ["add", "."])
    TestRepo.git(work, ["commit", "-qm", "config"])
    TestRepo.git(work, ["push", "-q", "origin", "claude-main:claude/config"])
    TestRepo.git(work, ["reset", "-q", "--hard", "HEAD~1"])
    w = start.([])
    assert {:ok, _} = Watcher.switch_to(w, "claude/config")
    assert_receive {:exit, 75}, 5000
  end

  test "restarts itself after the settings page saved the config, and not when nothing changed", %{start: start} do
    w = start.([])
    assert {:ok, :unchanged} = Watcher.save_config(w, fn -> {:ok, :unchanged} end)
    assert {:error, "bad"} = Watcher.save_config(w, fn -> {:error, "bad"} end)
    refute_receive {:exit, _}, 700
    assert {:ok, :saved} = Watcher.save_config(w, fn -> {:ok, :saved} end)
    assert_receive {:exit, 75}, 2000
  end

  test "a refused pull clears once its cause is gone, or after a while", %{work: work, start: start} do
    TestRepo.git(work, ["checkout", "-qb", "local-only"])
    w = start.([])
    assert {:error, 404, "local-only isn't on GitHub"} = Watcher.pull(w)
    assert %{phase: "failed", refused: true, pull: true} = Watcher.state(w).switch
    # Still not on GitHub: a refresh leaves it.
    assert %{switch: %{refused: true}} = Watcher.refresh(w)
    # Checked out a branch that is: the next refresh clears it.
    TestRepo.git(work, ["checkout", "-q", "claude-main"])
    assert %{switch: nil} = Watcher.refresh(w)

    stop_supervised!(Watcher)
    TestRepo.git(work, ["checkout", "-q", "local-only"])
    w = start.(refused_ms: 50)
    assert {:error, 404, _} = Watcher.pull(w)
    TestRepo.until(fn -> Watcher.state(w).switch == nil end)
  end

  test "a pull whose fetch fails says why instead of waiting on it", %{work: work, start: start} do
    TestRepo.git(work, ["remote", "set-url", "origin", "/nonexistent/origin.git"])
    w = start.([])
    assert {:error, 502, "Couldn't fetch from origin: " <> _} = Watcher.pull(w)
    assert %{phase: "failed", refused: true, pull: true} = Watcher.state(w).switch
    assert is_binary(Watcher.state(w).fetchError)
  end

  test "tells on_change about every change", %{start: start} do
    me = self()
    w = start.(on_change: &send(me, {:view, &1}))
    Watcher.refresh(w)
    assert_receive {:view, %{branches: [_ | _]}}
  end

  test "pulls the checkout's branch, and leaves the servers alone when there's nothing new", %{dir: dir, start: start} do
    w = start.([])
    assert {:ok, %{switch: %{notes: ["Already up to date"]}}} = Watcher.pull(w)
    assert calls() == []

    # Someone else pushes a deps change to claude-main.
    TestRepo.git(dir, ["clone", "-q", "origin.git", "other"])
    TestRepo.write("#{dir}/other/backend/mix.lock", "%{}\n")
    TestRepo.git("#{dir}/other", ["add", "."])
    TestRepo.git("#{dir}/other", ["commit", "-qm", "deps"])
    TestRepo.git("#{dir}/other", ["push", "-q", "origin", "claude-main"])

    assert {:ok, %{upstream: %{behind: 1}}} = Watcher.pull(w)
    TestRepo.until(fn -> finished?(w) end)
    assert Watcher.state(w).switch.phase == "done"
    assert calls() == ["stop phx", "stop vite", "deps", "start phx", "start vite"]
    TestRepo.until(fn -> Watcher.refresh(w).upstream.behind == 0 end)
  end

  test "a pull with nothing new catches up with a move no watcher saw", %{dir: dir, work: work, project: project, start: start} do
    Config.mark_updated(project, String.trim(TestRepo.git(work, ["rev-parse", "HEAD"])))

    # A deps change is pulled in a shell while nothing follows the checkout (the daemon was down, or older).
    TestRepo.git(dir, ["clone", "-q", "origin.git", "other"])
    TestRepo.write("#{dir}/other/backend/mix.lock", "%{}\n")
    TestRepo.git("#{dir}/other", ["add", "."])
    TestRepo.git("#{dir}/other", ["commit", "-qm", "deps"])
    TestRepo.git("#{dir}/other", ["push", "-q", "origin", "claude-main"])
    TestRepo.git(work, ["pull", "-q", "--ff-only"])

    w = start.([])
    assert {:ok, %{upstream: %{behind: 0}}} = Watcher.pull(w)
    TestRepo.until(fn -> finished?(w) end)
    assert %{outside: true, phase: "done"} = Watcher.state(w).switch
    assert calls() == ["stop phx", "stop vite", "deps", "start phx", "start vite"]
    assert Config.read_local(project)["updated"] == String.trim(TestRepo.git(work, ["rev-parse", "HEAD"]))

    # Caught up: the next pull has nothing to do.
    assert {:ok, %{switch: %{notes: ["Already up to date"]}}} = Watcher.pull(w)
    assert calls() == []
  end

  test "catches up when the checkout moves without clawswap, as a pull would", %{dir: dir, work: work, project: project, start: start} do
    w = start.(head_ms: 20)
    Watcher.refresh(w)

    # Someone else pushes a config and deps change to claude-main, and it's pulled in a shell.
    TestRepo.git(dir, ["clone", "-q", "origin.git", "other"])
    TestRepo.write("#{dir}/other/backend/config/dev.exs", "import Config\n")
    TestRepo.write("#{dir}/other/backend/mix.lock", "%{}\n")
    TestRepo.git("#{dir}/other", ["add", "."])
    TestRepo.git("#{dir}/other", ["commit", "-qm", "config"])
    TestRepo.git("#{dir}/other", ["push", "-q", "origin", "claude-main"])
    TestRepo.git(work, ["pull", "-q", "--ff-only"])

    TestRepo.until(fn -> match?(%{outside: true, phase: "done"}, Watcher.state(w).switch) end)
    assert calls() == ["stop phx", "stop vite", "deps", "start phx", "start vite"]
    assert Config.read_local(project)["updated"] == String.trim(TestRepo.git(work, ["rev-parse", "HEAD"]))

    # A checkout of another branch by hand (which hasn't that mix.lock): its steps run, and the servers restart.
    TestRepo.git(work, ["checkout", "-q", "claude/new-thing"])
    TestRepo.until(fn -> match?(%{target: "claude/new-thing", outside: true, phase: "done"}, Watcher.state(w).switch) end)
    assert calls() == ["stop phx", "stop vite", "npm", "deps", "schema", "access", "start phx", "start vite"]
    assert Watcher.state(w).current.branch == "claude/new-thing"
  end

  test "leaves the servers alone after a commit made in the checkout, or a move that changes nothing", %{work: work, start: start} do
    w = start.(head_ms: 20)
    Watcher.refresh(w)

    TestRepo.write("#{work}/backend/mix.lock", "%{}\n")
    TestRepo.git(work, ["add", "."])
    TestRepo.git(work, ["commit", "-qm", "deps"])
    TestRepo.git(work, ["commit", "-q", "--amend", "-m", "deps, again"])
    TestRepo.until(fn -> Watcher.refresh(w).current.sha == String.trim(TestRepo.git(work, ["rev-parse", "HEAD"])) end)
    Process.sleep(100)
    assert calls() == []

    # A new branch where HEAD is: HEAD didn't move.
    TestRepo.git(work, ["checkout", "-qb", "claude/same"])
    Process.sleep(100)
    assert calls() == []

    # Taking the commit back out by hand does change a file: the deps step runs.
    TestRepo.git(work, ["reset", "-q", "--hard", "HEAD~1"])
    TestRepo.until(fn -> match?(%{outside: true, phase: "done"}, Watcher.state(w).switch) end)
    assert calls() == ["stop phx", "stop vite", "deps", "start phx", "start vite"]
  end

  test "doesn't follow the checkout with follow_checkout: false", %{work: work, start: start} do
    project = Config.normalise(TestRepo.bmx_config() ++ [follow_checkout: false], root: work)
    w = start.(head_ms: 20, project: project)
    Watcher.refresh(w)
    TestRepo.git(work, ["checkout", "-q", "claude/new-thing"])
    Process.sleep(150)
    assert calls() == []
    assert Watcher.state(w).switch == nil
  end

  test "opens the Claude Code session in a branch's commits", %{work: work, start: start} do
    TestRepo.git(work, ["checkout", "-qb", "claude/by-claude"])
    TestRepo.write("#{work}/x", "x\n")
    TestRepo.git(work, ["add", "."])
    TestRepo.git(work, ["commit", "-qm", "By Claude\n\nClaude-Session: https://claude.ai/code/session_42"])
    TestRepo.git(work, ["push", "-q", "origin", "claude/by-claude"])
    TestRepo.git(work, ["checkout", "-q", "claude-main"])

    me = self()

    w =
      start.(
        open_url: fn url ->
          send(me, {:opened, url})
          :ok
        end
      )

    Watcher.refresh(w)
    assert Watcher.open_claude(w, "claude/by-claude") == {:ok, "https://claude.ai/code/session_42"}
    assert_received {:opened, "https://claude.ai/code/session_42"}
    # The base branch's commits name no session of their own, and nor does a branch without one.
    assert {:error, 404, _} = Watcher.open_claude(w, nil)
    assert {:error, 404, _} = Watcher.open_claude(w, "claude/new-thing")
  end

  # A smee-style stream that says it's ready and stays open; tells the test when a GET arrives.
  defp fake_channel(name) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, _request} = :gen_tcp.recv(socket, 0)
      send(test, {:channel, name})
      :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\nevent: ready\ndata: {}\n\n")
      receive do: (:never -> :ok)
    end)

    "http://127.0.0.1:#{port}/#{name}"
  end

  test "follows a new smee channel without restarting", %{start: start} do
    w = start.(smee_url: fake_channel("old"))
    assert_receive {:channel, "old"}, 3000

    new = fake_channel("new")
    assert {:ok, %{webhook: "connecting"}} = Watcher.set_smee(w, new)
    assert_receive {:channel, "new"}, 3000
    Process.sleep(200)
    assert Watcher.state(w).webhook == "connected"

    # The same channel again changes nothing.
    assert {:ok, %{webhook: "connected"}} = Watcher.set_smee(w, new)
    refute_received {:exit, _}
  end

  test "follows the daemon's shared channel, and moves onto it from a channel of its own", %{start: start} do
    file = Path.join(System.tmp_dir!(), "clawswap-watcher-smee-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(file) end)

    hub =
      start_supervised!(
        {Clawswap.SharedSmee,
         name: nil,
         file: file,
         new_channel: fn -> {:ok, "https://smee.io/shared"} end,
         ensure_hook: fn _, _ -> {:ok, :exists} end,
         listen: fn _ -> {:ok, spawn(fn -> Process.sleep(:infinity) end)} end}
      )

    w = start.(smee_url: fake_channel("own"), shared_smee: hub)
    assert_receive {:channel, "own"}, 3000

    # The test repo's origin is a folder, not GitHub, so the shared channel has nothing to send it.
    assert {:ok, %{webhook: "off", webhookError: "origin isn't a GitHub repo"}} = Watcher.set_smee(w, nil)
    assert [{_, {nil, _}}] = Map.to_list(:sys.get_state(hub).subs)

    # What the shared channel says is what the page shows; connecting looks again for what was missed.
    Watcher.refresh(w)
    send(w, {:shared_smee, {:status, %{webhook: "connected", error: nil}}})
    assert %{webhook: "connected", webhookError: nil} = Watcher.state(w)
    send(w, {:shared_smee, {:log, "hello"}})
    send(w, {:shared_smee, {:delivery, "push"}})
    assert Watcher.state(w).webhook == "connected"
  end
end

defmodule Clawswap.DaemonStartTest do
  use ExUnit.Case, async: true

  alias Clawswap.DaemonStart

  @moduletag :tmp_dir

  test "of several that want to start the daemon at once, one does and the rest wait for it", %{tmp_dir: dir} do
    lock = Path.join(dir, "state/daemon-1.log.starting")
    {:ok, starts} = Agent.start_link(fn -> 0 end)
    start = fn -> Agent.update(starts, &(&1 + 1)) end
    up? = fn -> Agent.get(starts, & &1) > 0 end
    wait = fn -> Enum.any?(1..100, fn _ -> up?.() or (Process.sleep(10) && false) end) end
    slow_start = fn -> Process.sleep(200) && start.() end

    results = 1..5 |> Enum.map(fn _ -> Task.async(fn -> DaemonStart.once(lock, slow_start, wait) end) end) |> Task.await_many()

    assert results == [true, true, true, true, true]
    assert Agent.get(starts, & &1) == 1
    refute File.exists?(lock)
  end

  test "takes over a lock whose owner has gone", %{tmp_dir: dir} do
    lock = Path.join(dir, "daemon.starting")
    # A pid no process has (above Linux's highest).
    File.write!(lock, "999999999")
    test = self()

    assert DaemonStart.once(lock, fn -> send(test, :started) end, fn -> true end)
    assert_received :started
  end

  test "waits, without starting, while a live process holds the lock", %{tmp_dir: dir} do
    lock = Path.join(dir, "daemon.starting")
    File.write!(lock, System.pid())
    test = self()

    assert DaemonStart.once(lock, fn -> send(test, :started) end, fn -> true end)
    refute_received :started
    assert File.exists?(lock)
  end
end

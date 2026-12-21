defmodule Clawswap.DaemonStart do
  @moduledoc """
  Starts the daemon once, when several want to at the same moment.

  After a reload (or a crash) every session's clawswap pane notices the daemon has gone and starts it
  again, and so does `clawswap reload` itself. Without this, two or more daemons boot together: each builds
  Hologram's files in the same `_build` (and trips over the other's), and all but one then find the port
  taken. So whoever wants to start it first takes a lock file (made with `:exclusive`, which only one can);
  the rest just wait for that one's daemon. A lock whose owner has gone (its process isn't running, or it's
  older than the longest a start takes) is taken over.
  """

  @stale_ms 240_000

  @doc """
  Runs `start` (which starts the daemon in the background) unless another process is starting it already,
  then `wait` (which answers whether the daemon came up). Answers what `wait` answers. The lock is given up
  once the wait is over.
  """
  def once(lock, start, wait) do
    case take(lock) do
      :ok ->
        try do
          start.()
          wait.()
        after
          File.rm(lock)
        end

      :busy ->
        wait.()
    end
  end

  defp take(lock, retry? \\ true) do
    File.mkdir_p!(Path.dirname(lock))

    case File.open(lock, [:write, :exclusive]) do
      {:ok, file} ->
        IO.write(file, System.pid())
        File.close(file)
        :ok

      {:error, :eexist} ->
        if retry? and stale?(lock) do
          File.rm(lock)
          take(lock, false)
        else
          :busy
        end

      {:error, _} ->
        # Can't make the lock (a read-only state folder, say): start it, as before there was one.
        :ok
    end
  end

  defp stale?(lock) do
    with {:ok, pid} <- File.read(lock),
         {:ok, %{mtime: mtime}} <- File.stat(lock, time: :posix) do
      System.os_time(:second) - mtime > div(@stale_ms, 1000) or not alive?(String.trim(pid))
    else
      _ -> true
    end
  end

  # Empty: its owner made it a moment ago and hasn't written its pid yet.
  defp alive?(""), do: true
  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
end

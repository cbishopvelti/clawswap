defmodule Clawswap.Test.Cdp do
  @moduledoc """
  A small Chrome DevTools Protocol client for the tests that drive a real Chromium: the page code of the
  Firefox extension (firefox/) runs against stand-in pages in it.
  """

  alias Clawswap.WebSocket

  @call_ms 10_000

  @doc "Chrome's tabs at `address` (host:port)."
  def targets(address) do
    :inets.start()
    {:ok, {{_, 200, _}, _, body}} = :httpc.request(:get, {~c"http://#{address}/json/list", []}, [timeout: 3000], body_format: :binary)
    body |> to_string() |> JSON.decode!() |> Enum.filter(&(&1["type"] == "page"))
  end

  # A small client for one tab's DevTools WebSocket: one call at a time, answers matched by id, events
  # skipped.

  @doc "Runs `fun` with a connection to `tab`'s DevTools, and closes it."
  def with_tab(tab, fun) do
    %URI{host: host, port: port, path: path} = URI.parse(tab["webSocketDebuggerUrl"])

    case WebSocket.connect(host, port, path) do
      {:ok, socket, rest} ->
        Process.put({__MODULE__, socket}, {rest, 0})

        try do
          fun.(socket)
        after
          Process.delete({__MODULE__, socket})
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:error, "Couldn't reach the tab's DevTools: #{inspect(reason)}"}
    end
  end

  @doc "Sends one DevTools command and waits for its answer: `{:ok, result}` or `{:error, message}`."
  def call(socket, method, params, timeout \\ @call_ms) do
    {buffer, last} = Process.get({__MODULE__, socket})
    id = last + 1
    Process.put({__MODULE__, socket}, {buffer, id})

    with :ok <- :gen_tcp.send(socket, WebSocket.frame(JSON.encode!(%{id: id, method: method, params: params}))) do
      await(socket, id, System.monotonic_time(:millisecond) + timeout)
    end
  end

  defp await(socket, id, deadline) do
    {buffer, last} = Process.get({__MODULE__, socket})
    {frames, rest} = WebSocket.decode(buffer)
    Process.put({__MODULE__, socket}, {rest, last})

    answer =
      Enum.find_value(frames, fn
        {:text, text} ->
          case JSON.decode(text) do
            {:ok, %{"id" => ^id, "error" => %{"message" => message}}} -> {:error, message}
            {:ok, %{"id" => ^id} = reply} -> {:ok, reply["result"] || %{}}
            _ -> nil
          end

        _ ->
          nil
      end)

    left = deadline - System.monotonic_time(:millisecond)

    cond do
      answer ->
        answer

      left <= 0 ->
        {:error, :timeout}

      true ->
        case :gen_tcp.recv(socket, 0, left) do
          {:ok, data} ->
            {rest, last} = Process.get({__MODULE__, socket})
            Process.put({__MODULE__, socket}, {rest <> data, last})
            await(socket, id, deadline)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc "Evaluates a JS expression in the tab: `{:ok, value}` or `{:error, message}`."
  def evaluate(socket, expression, opts \\ []) do
    params = %{expression: expression, returnByValue: true, awaitPromise: Keyword.get(opts, :await, false), userGesture: true}

    case call(socket, "Runtime.evaluate", params) do
      {:ok, %{"exceptionDetails" => details}} -> {:error, get_in(details, ["exception", "description"]) || details["text"]}
      {:ok, %{"result" => result}} -> {:ok, result["value"]}
      error -> error
    end
  end
end

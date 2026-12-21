defmodule Clawswap.Test.Bidi do
  @moduledoc "Just enough WebDriver BiDi (Firefox's remote protocol) for the tests: one session, one call at a time."

  alias Clawswap.WebSocket

  @doc "Connects to Firefox's /session and starts a session. Returns the socket."
  def connect(port) do
    {:ok, socket, rest} = WebSocket.connect("127.0.0.1", port, "/session")
    Process.put({__MODULE__, socket}, {rest, 0})
    {:ok, _} = call(socket, "session.new", %{capabilities: %{}})
    socket
  end

  @doc "Sends one command and waits for its answer: `{:ok, result}` or `{:error, message}`."
  def call(socket, method, params, timeout \\ 15_000) do
    {buffer, last} = Process.get({__MODULE__, socket})
    id = last + 1
    Process.put({__MODULE__, socket}, {buffer, id})
    :ok = :gen_tcp.send(socket, WebSocket.frame(JSON.encode!(%{id: id, method: method, params: params})))
    await(socket, id, System.monotonic_time(:millisecond) + timeout)
  end

  defp await(socket, id, deadline) do
    {buffer, last} = Process.get({__MODULE__, socket})
    {frames, rest} = WebSocket.decode(buffer)
    Process.put({__MODULE__, socket}, {rest, last})

    answer =
      Enum.find_value(frames, fn
        {:text, text} ->
          case JSON.decode!(text) do
            %{"id" => ^id, "type" => "error"} = e -> {:error, "#{e["error"]}: #{e["message"]}"}
            %{"id" => ^id} = reply -> {:ok, reply["result"]}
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
        {:ok, data} = :gen_tcp.recv(socket, 0, left)
        {rest, last} = Process.get({__MODULE__, socket})
        Process.put({__MODULE__, socket}, {rest <> data, last})
        await(socket, id, deadline)
    end
  end

  @doc "Evaluates `expression` in a browsing context, awaiting a promise: `{:ok, value}` (JSON-like) or `{:error, message}`."
  def evaluate(socket, context, expression) do
    params = %{expression: expression, target: %{context: context}, awaitPromise: true, serializationOptions: %{maxObjectDepth: 5}}

    case call(socket, "script.evaluate", params) do
      {:ok, %{"type" => "success", "result" => result}} -> {:ok, value(result)}
      {:ok, %{"type" => "exception"} = e} -> {:error, get_in(e, ["exceptionDetails", "text"])}
      error -> error
    end
  end

  # BiDi's remote values, as plain Elixir.
  defp value(%{"type" => type, "value" => v}) when type in ["string", "number", "boolean"], do: v
  defp value(%{"type" => t}) when t in ["undefined", "null"], do: nil
  defp value(%{"type" => "array", "value" => list}), do: Enum.map(list, &value/1)
  defp value(%{"type" => "object", "value" => pairs}), do: Map.new(pairs, fn [k, v] -> {if(is_binary(k), do: k, else: value(k)), value(v)} end)
  defp value(other), do: other
end

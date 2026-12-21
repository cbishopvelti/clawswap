defmodule Clawswap.Test.Marionette do
  @moduledoc "Firefox's Marionette protocol, for the one thing the tests need it for: installing a temporary add-on."

  @doc "Installs the unpacked extension at `path` as a temporary add-on: `{:ok, %{\"value\" => id}}` or `{:error, error}`."
  def install_temporary(port, path) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5000)
    {_hello, rest} = read(socket, "")
    {[_, 1, nil, _], rest} = command(socket, rest, 1, "WebDriver:NewSession", %{})
    {[_, 2, error, result], _} = command(socket, rest, 2, "Addon:Install", %{path: path, temporary: true})
    :gen_tcp.close(socket)
    if error, do: {:error, error}, else: {:ok, result}
  end

  defp command(socket, rest, id, name, params) do
    json = JSON.encode!([0, id, name, params])
    :ok = :gen_tcp.send(socket, "#{byte_size(json)}:#{json}")
    read(socket, rest)
  end

  # Messages are `<length>:<json>`.
  defp read(socket, buffer) do
    with [size, body] <- :binary.split(buffer, ":"),
         {size, ""} <- Integer.parse(size),
         true <- byte_size(body) >= size do
      <<json::binary-size(^size), rest::binary>> = body
      {JSON.decode!(json), rest}
    else
      _ ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 15_000)
        read(socket, buffer <> data)
    end
  end
end

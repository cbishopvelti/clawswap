defmodule ClawswapWeb.ThisMachineTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias ClawswapWeb.ThisMachine

  defp call(remote_ip, host) do
    %{conn(:get, "/p/shop") | remote_ip: remote_ip, host: host} |> ThisMachine.call([])
  end

  defp lan_addresses, do: ThisMachine.own_addresses() |> Enum.reject(&String.starts_with?(&1, "127."))

  test "a browser on this machine, at localhost or at one of its own addresses, gets through" do
    refute call({127, 0, 0, 1}, "localhost").halted
    refute call({0, 0, 0, 0, 0, 0, 0, 1}, "127.0.0.1").halted

    for address <- lan_addresses() do
      {:ok, ip} = :inet.parse_address(to_charlist(address))
      refute call(ip, "#{address}").halted
      refute call({127, 0, 0, 1}, address).halted
    end
  end

  test "another machine is turned away, at whatever address it asks for" do
    for host <- ["localhost" | lan_addresses()] do
      conn = call({203, 0, 113, 9}, host)
      assert conn.halted and conn.status == 403
    end
  end

  test "a name that isn't this machine's is turned away, even from this machine (DNS rebinding)" do
    conn = call({127, 0, 0, 1}, "evil.example")
    assert conn.halted and conn.status == 403
  end
end

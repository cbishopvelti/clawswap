defmodule ClawswapWeb.ThisMachine do
  @moduledoc """
  Keeps the daemon to browsers on this machine. It listens on every IPv4 address, so that a page opened at
  this machine's own network address (http://192.168.1.20:4000, not localhost) can reach it at that same
  address: Chrome won't let a plain-http page at a network address fetch localhost. A connection from
  anywhere but this machine gets a 403, and so does a Host header that is neither localhost nor one of
  this machine's addresses: a site that DNS-rebinds its name to 127.0.0.1 could otherwise use the
  settings page to write a config, which runs as code.
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if own_peer?(conn.remote_ip) and own_host?(conn.host),
      do: conn,
      else: conn |> send_resp(403, "Forbidden") |> halt()
  end

  @doc "Whether `host` (no port) names this machine: localhost, 127.0.0.1 or one of its own IPv4 addresses."
  def own_host?(host) when host in ["localhost", "127.0.0.1"], do: true
  def own_host?(host) when is_binary(host), do: host in own_addresses()
  def own_host?(_), do: false

  @doc "Whether a connection from `ip` comes from this machine."
  def own_peer?({127, _, _, _}), do: true
  def own_peer?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def own_peer?({0, 0, 0, 0, 0, 0xFFFF, _, _} = ip), do: own_peer?(:inet.ipv4_mapped_ipv6_address(ip))
  def own_peer?(ip) when tuple_size(ip) == 4, do: (ip |> :inet.ntoa() |> to_string()) in own_addresses()
  def own_peer?(_), do: false

  @doc "This machine's IPv4 addresses, as strings (127.0.0.1 among them)."
  def own_addresses do
    case :inet.getifaddrs() do
      {:ok, ifs} -> for {_name, opts} <- ifs, {:addr, ip} <- opts, tuple_size(ip) == 4, do: ip |> :inet.ntoa() |> to_string()
      _ -> []
    end
  end
end

defmodule ClawswapWeb.ThisMachine do
  @moduledoc """
  Keeps the daemon to browsers on this machine, and to the devices on its network that have signed in
  (`Clawswap.Devices`). It listens on every IPv4 address, so that a page opened at this machine's own
  network address (http://192.168.1.20:4000, not localhost) can reach it at that same address: Chrome
  won't let a plain-http page at a network address fetch localhost.

  A Host header that is neither localhost nor one of this machine's addresses gets a 403, from anywhere: a
  site that DNS-rebinds its name to 127.0.0.1 could otherwise use the settings page to write a config,
  which runs as code. So does a connection from outside the private networks (10/8, 172.16/12,
  192.168/16, 169.254/16, fc00::/7, fe80::/10).

  A device on a private network gets through once its `clawswap_device` cookie is a signed-in device's.
  Until then a page there is a form asking for the code that "Sign in a device" shows on this machine
  (POST /signin), and the API (`ClawswapWeb.Api`) answers it 401, so a page's clawswap bar can offer to
  sign in. `conn.assigns.clawswap_peer` says which it was: `:this_machine`, `:device` or `:guest`.
  """
  @behaviour Plug
  import Plug.Conn

  alias Clawswap.Devices

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    cond do
      not own_host?(conn.host) -> forbid(conn)
      own_peer?(conn.remote_ip) -> assign(conn, :clawswap_peer, :this_machine)
      not private_peer?(conn.remote_ip) -> forbid(conn)
      device?(conn) -> assign(conn, :clawswap_peer, :device)
      true -> guest(conn |> assign(:clawswap_peer, :guest))
    end
  end

  defp forbid(conn), do: conn |> send_resp(403, "Forbidden") |> halt()

  defp device?(conn) do
    conn = fetch_cookies(conn)
    Devices.known?(conn.req_cookies[Devices.cookie()])
  end

  defp guest(%{method: "POST", request_path: "/signin"} = conn) do
    {:ok, body, conn} = read_body(conn, length: 10_000)
    form = URI.decode_query(body)
    next = local_path(form["next"])
    name = device_name(conn |> get_req_header("user-agent") |> List.first() || "")
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    case Devices.sign_in(form["code"] || "", name, ip) do
      {:ok, token} ->
        conn
        |> put_resp_cookie(Devices.cookie(), token, http_only: true, same_site: "Lax", max_age: Devices.cookie_max_age())
        |> page(200, signed_in_html(next))

      {:error, message} ->
        page(conn, 401, form_html(next, message))
    end
  end

  defp guest(conn) do
    cond do
      ClawswapWeb.Api.api_path?(conn.request_path) -> conn
      conn.method in ["GET", "HEAD"] -> page(conn, 401, form_html(local_path(conn.request_path), nil))
      true -> forbid(conn)
    end
  end

  defp page(conn, status, html) do
    conn
    |> put_resp_content_type("text/html")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, html)
    |> halt()
  end

  # Where to go once signed in: a path on this daemon, never another site.
  defp local_path("/" <> rest = path), do: if(String.starts_with?(rest, ["/", "\\"]) or path == "/signin", do: "/", else: path)

  defp local_path(_), do: "/"

  @doc "A short name for the device a User-Agent is from, such as \"Chrome on Android\"."
  def device_name(ua) do
    os =
      Enum.find_value(
        [{"iPhone", "iPhone"}, {"iPad", "iPad"}, {"Android", "Android"}, {"CrOS", "ChromeOS"}, {"Mac OS", "Mac"}, {"Windows", "Windows"}, {"Linux", "Linux"}],
        fn {k, v} ->
          if String.contains?(ua, k), do: v
        end
      )

    browser =
      Enum.find_value(
        [
          {"Firefox/", "Firefox"},
          {"FxiOS", "Firefox"},
          {"Edg/", "Edge"},
          {"SamsungBrowser", "Samsung Internet"},
          {"Chrome/", "Chrome"},
          {"CriOS", "Chrome"},
          {"Safari/", "Safari"}
        ],
        fn {k, v} ->
          if String.contains?(ua, k), do: v
        end
      )

    case {browser, os} do
      {nil, nil} -> "A device"
      {b, nil} -> b
      {nil, o} -> o
      {b, o} -> "#{b} on #{o}"
    end
  end

  @style """
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <style>
    :root { color-scheme: light dark; font: 15px system-ui, sans-serif; }
    body { margin: 0; padding: 24px 18px; max-width: 360px; }
    h1 { font-size: 18px; margin: 0 0 8px; }
    p { margin: 0 0 14px; line-height: 1.4; opacity: .85; }
    .error { color: #d33; opacity: 1; }
    input { font: 24px ui-monospace, monospace; letter-spacing: 6px; width: 8.5em; padding: 6px 10px; }
    button { font: inherit; padding: 7px 16px; margin-left: 6px; }
  </style>
  """

  defp form_html(next, error) do
    """
    <!DOCTYPE html>
    <html><head><meta charset="utf-8"><title>clawswap: sign in</title>#{@style}</head>
    <body>
      <h1>Sign this device in to clawswap</h1>
      <p>clawswap switches branches on the computer, so it only answers devices you've let in. On the
      computer, open <b>http://localhost:#{Clawswap.Application.port() || 27390}</b> and press <b>Sign in a
      device</b>, then type the code it shows here.</p>
      #{if error, do: ~s(<p class="error" id="signin-error">#{escape(error)}</p>), else: ""}
      <form method="post" action="/signin">
        <input type="hidden" name="next" value="#{escape(next)}">
        <input name="code" id="signin-code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]*"
          maxlength="7" placeholder="000000" required autofocus><button type="submit">Sign in</button>
      </form>
    </body></html>
    """
  end

  # Tells the clawswap bar of the page this is framed in (it reloads), then goes on to the page it was for.
  defp signed_in_html(next) do
    """
    <!DOCTYPE html>
    <html><head><meta charset="utf-8"><title>clawswap: signed in</title>#{@style}</head>
    <body>
      <h1>Signed in</h1>
      <p>This device can use clawswap now.</p>
      <script>
        if (window.parent !== window) window.parent.postMessage({ clawswap: "signed-in" }, "*");
        location.replace(#{JSON.encode!(next)});
      </script>
    </body></html>
    """
  end

  defp escape(text), do: Plug.HTML.html_escape(text)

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

  @doc "Whether `ip` is on a private network (a home or office LAN), where a device may sign in."
  def private_peer?({10, _, _, _}), do: true
  def private_peer?({172, b, _, _}) when b in 16..31, do: true
  def private_peer?({192, 168, _, _}), do: true
  def private_peer?({169, 254, _, _}), do: true
  def private_peer?({0, 0, 0, 0, 0, 0xFFFF, _, _} = ip), do: private_peer?(:inet.ipv4_mapped_ipv6_address(ip))
  def private_peer?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF, do: true
  def private_peer?(_), do: false

  @doc "This machine's IPv4 addresses, as strings (127.0.0.1 among them)."
  def own_addresses do
    case :inet.getifaddrs() do
      {:ok, ifs} -> for {_name, opts} <- ifs, {:addr, ip} <- opts, tuple_size(ip) == 4, do: ip |> :inet.ntoa() |> to_string()
      _ -> []
    end
  end
end

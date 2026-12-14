defmodule Clawswap.DevicesTest do
  # The daemon's one Clawswap.Devices, by its name, as ClawswapWeb.ThisMachine finds it.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Clawswap.Devices
  alias ClawswapWeb.ThisMachine

  @phone {192, 168, 2, 50}
  @ua "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Mobile Safari/537.36"

  setup do
    path = Path.join(System.tmp_dir!(), "clawswap-devices-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    start_supervised!({Devices, path: path})
    %{path: path}
  end

  defp request(method, path, opts \\ []) do
    conn = conn(method, path, opts[:body])
    conn = %{conn | remote_ip: opts[:ip] || @phone, host: "localhost"} |> put_req_header("user-agent", @ua)
    conn = if opts[:body], do: put_req_header(conn, "content-type", "application/x-www-form-urlencoded"), else: conn
    conn = if opts[:token], do: put_req_cookie(conn, Devices.cookie(), opts[:token]), else: conn
    ThisMachine.call(conn, [])
  end

  defp sign_in(code), do: request(:post, "/signin", body: URI.encode_query(%{"code" => code, "next" => "/p/shop"}))

  test "a device on the network gets the sign-in form for a page, and is a guest to the API" do
    conn = request(:get, "/p/shop")
    assert conn.halted and conn.status == 401
    assert conn.resp_body =~ ~s(action="/signin")
    assert conn.resp_body =~ ~s(name="next" value="/p/shop")

    conn = request(:get, "/projects")
    refute conn.halted
    assert conn.assigns.clawswap_peer == :guest
    assert %{status: 401} = ClawswapWeb.Api.call(%{conn | port: 27390}, [])
  end

  test "a device outside the private networks is turned away, signed in or not" do
    conn = request(:get, "/p/shop", ip: {203, 0, 113, 9})
    assert conn.halted and conn.status == 403
  end

  test "the right code signs a device in, once, and its cookie lets it in from then on", %{path: path} do
    assert {:error, _} = Devices.sign_in("123456", "x", "1.2.3.4")
    %{code: code} = Devices.new_code()

    conn = sign_in(code)
    assert conn.status == 200
    assert conn.resp_body =~ "signed-in"
    token = conn.resp_cookies[Devices.cookie()].value
    assert conn.resp_cookies[Devices.cookie()].http_only

    conn = request(:get, "/p/shop", token: token)
    refute conn.halted
    assert conn.assigns.clawswap_peer == :device
    assert request(:get, "/p/shop", token: "made-up").status == 401

    # Spent: another device can't use it.
    assert sign_in(code).status == 401
    assert %{code: nil, devices: [%{name: "Chrome on Android", ip: "192.168.2.50", id: id}]} = Devices.status()

    # Kept as a hash, across restarts.
    refute File.read!(path) =~ token
    stop_supervised!(Devices)
    start_supervised!({Devices, path: path})
    assert Devices.known?(token)

    Devices.forget(id)
    refute Devices.known?(token)
    assert request(:get, "/p/shop", token: token).status == 401
  end

  test "five wrong tries spend the code" do
    %{code: code} = Devices.new_code()
    wrong = if code == "000000", do: "111111", else: "000000"

    for left <- 4..1//-1 do
      conn = sign_in(wrong)
      assert conn.status == 401 and conn.resp_body =~ "#{left} tr"
    end

    assert sign_in(wrong).resp_body =~ "last try"
    assert sign_in(code).status == 401
  end

  test "registering a project is for this machine only, even for a signed-in device" do
    %{code: code} = Devices.new_code()
    token = sign_in(code).resp_cookies[Devices.cookie()].value
    conn = request(:post, "/daemon/projects", token: token)
    assert %{status: 403} = ClawswapWeb.Api.call(%{conn | port: 27390}, [])
  end

  test "the form only sends a device on to a path on the daemon" do
    %{code: code} = Devices.new_code()
    conn = request(:post, "/signin", body: URI.encode_query(%{"code" => code, "next" => "//evil.example/"}))
    assert conn.resp_body =~ ~s|location.replace("/")|
  end

  test "device names" do
    assert ThisMachine.device_name(@ua) == "Chrome on Android"
    assert ThisMachine.device_name("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) Version/17.0 Mobile/15E148 Safari/604.1") == "Safari on iPhone"
    assert ThisMachine.device_name("") == "A device"
  end

  defp api(path, body, opts) do
    conn =
      %{conn(:post, path, JSON.encode!(body)) | remote_ip: opts[:ip] || {127, 0, 0, 1}, host: "localhost", port: 27390}
      |> put_req_header("content-type", "application/json")

    conn = if opts[:origin], do: put_req_header(conn, "origin", opts[:origin]), else: conn
    conn = ThisMachine.call(conn, [])
    if conn.halted, do: conn, else: ClawswapWeb.Api.call(conn, [])
  end

  test "an app on this machine lets its signed-in user's device in, and out again" do
    conn = api("/daemon/devices", %{user_agent: @ua, ip: "192.168.2.50", via: "bboard"}, [])
    assert conn.status == 200
    %{"token" => token, "cookie" => "clawswap_device"} = JSON.decode!(conn.resp_body)
    assert request(:get, "/p/shop", token: token).assigns.clawswap_peer == :device
    assert [%{name: "Chrome on Android, via bboard"}] = Devices.status().devices

    # Still signed in: the same token back, no second device.
    again = api("/daemon/devices", %{token: token, user_agent: @ua}, [])
    assert JSON.decode!(again.resp_body)["token"] == token
    assert length(Devices.status().devices) == 1

    assert api("/daemon/devices/forget", %{token: token}, []).status == 200
    assert request(:get, "/p/shop", token: token).status == 401
  end

  test "only a program on this machine can let a device in: not a browser, not a device" do
    assert api("/daemon/devices", %{}, origin: "http://localhost:27390").status == 403
    %{code: code} = Devices.new_code()
    token = sign_in(code).resp_cookies[Devices.cookie()].value
    conn = %{conn(:post, "/daemon/devices", "{}") | remote_ip: @phone, host: "localhost", port: 27390} |> put_req_cookie(Devices.cookie(), token)
    conn = conn |> put_req_header("content-type", "application/json") |> ThisMachine.call([])
    assert ClawswapWeb.Api.call(conn, []).status == 403
    assert length(Devices.status().devices) == 1
  end
end

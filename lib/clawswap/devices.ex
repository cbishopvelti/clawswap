defmodule Clawswap.Devices do
  @moduledoc """
  The other devices (a phone, a tablet) allowed to use the daemon over the network, past
  `ClawswapWeb.ThisMachine`, which otherwise answers browsers on this machine only.

  A device signs in with a code: "Sign in a device" on the daemon's front page (`new_code/1`) shows six
  digits for five minutes, and the device, opening any clawswap page at this machine's network address,
  gets a form that asks for them (`sign_in/4`). A right code makes the device a token, kept in its
  `clawswap_device` cookie for a year, and the code is spent; five wrong tries spend it too, so a guess has
  one chance in 200,000 per code shown, and there is no code to guess until someone on this machine asks
  for one. The front page lists the devices, and Sign out forgets one (`forget/2`).

  Only a token's SHA-256 is kept, in `path/0` with the device's name and address, so the daemon
  remembers them across restarts.

  Options: `on_change` (called with `status/1`'s answer when the code or the devices change), `path`, `name`.
  """

  use GenServer

  @code_ms 5 * 60_000
  @tries 5
  @cookie_days 365

  @doc "Where the devices are kept: `$XDG_STATE_HOME/clawswap/devices.json` (`~/.local/state` without it)."
  def path do
    state = System.get_env("XDG_STATE_HOME") || Path.expand("~/.local/state")
    Path.join([state, "clawswap", "devices.json"])
  end

  @doc "The cookie a device keeps its token in."
  def cookie, do: "clawswap_device"

  @doc "How long a device's cookie lasts, in seconds."
  def cookie_max_age, do: @cookie_days * 24 * 3600

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Whether `token` (a device's cookie) is a signed-in device's. False when the daemon isn't keeping devices."
  def known?(token, server \\ __MODULE__)
  def known?(token, server) when is_binary(token) and token != "", do: call(server, {:known?, token}, false)
  def known?(_, _), do: false

  @doc "A new code for a device to sign in with, for five minutes: `%{code, until}` (until in ms since the epoch)."
  def new_code(server \\ __MODULE__), do: GenServer.call(server, :new_code)

  @doc "Takes the code away before it's used."
  def cancel_code(server \\ __MODULE__), do: GenServer.call(server, :cancel_code)

  @doc """
  Signs a device in with `code`: `{:ok, token}`, for its cookie, or `{:error, message}`. `name` says
  which device it is on the front page (from its User-Agent), and `ip` where it was.
  """
  def sign_in(code, name, ip, server \\ __MODULE__), do: call(server, {:sign_in, to_string(code), name, ip}, {:error, "clawswap isn't letting devices in"})

  @doc """
  For an app on this machine that signs its own users in (`POST /daemon/devices`): `token` back when
  it's a signed-in device's still, else a new device's token, no code needed. The app has checked who's
  there, and puts the token in the device's `clawswap_device` cookie itself: cookies don't keep to a
  port, so one the app sets at this machine's address goes to the daemon there too.
  """
  def vouch(token, name, ip, server \\ __MODULE__), do: GenServer.call(server, {:vouch, token, name, ip})

  @doc "Forgets the device whose token this is (the app's sign-out)."
  def forget_token(token, server \\ __MODULE__), do: GenServer.call(server, {:forget_token, to_string(token)})

  @doc "Forgets a device (`id` from `status/1`'s devices): its cookie no longer lets it in."
  def forget(id, server \\ __MODULE__), do: GenServer.call(server, {:forget, id})

  @doc """
  `%{code, devices}`: the code being shown (`%{code, until}`, or nil), and the signed-in devices,
  `[%{id, name, ip, at}]`, newest first.
  """
  def status(server \\ __MODULE__), do: call(server, :status, %{code: nil, devices: []})

  defp call(server, message, default) do
    case GenServer.whereis(server) do
      nil -> default
      pid -> GenServer.call(pid, message)
    end
  end

  @impl true
  def init(opts) do
    path = opts[:path] || path()

    devices =
      with {:ok, text} <- File.read(path), {:ok, %{"devices" => list}} when is_list(list) <- JSON.decode(text) do
        for %{"hash" => hash} = d <- list, is_binary(hash), do: %{hash: hash, name: d["name"] || "A device", ip: d["ip"], at: d["at"]}
      else
        _ -> []
      end

    {:ok, %{path: path, on_change: opts[:on_change], devices: devices, code: nil}}
  end

  @impl true
  def handle_call({:known?, token}, _from, state) do
    hash = hash(token)
    {:reply, Enum.any?(state.devices, &Plug.Crypto.secure_compare(&1.hash, hash)), state}
  end

  def handle_call(:new_code, _from, state) do
    code = %{code: digits(), until: now() + @code_ms, tries: @tries}
    state = changed(%{state | code: code})
    {:reply, Map.take(code, [:code, :until]), state}
  end

  def handle_call(:cancel_code, _from, state), do: {:reply, :ok, changed(%{state | code: nil})}

  def handle_call({:sign_in, given, name, ip}, _from, state) do
    given = String.replace(given, ~r/\s/, "")

    case live(state.code) do
      nil ->
        {:reply, {:error, "No code to sign in with: press Sign in a device on clawswap's page on the computer"}, state}

      code ->
        if Plug.Crypto.secure_compare(given, code.code) do
          {token, state} = add(%{state | code: nil}, name, ip)
          {:reply, {:ok, token}, changed(state)}
        else
          tries = code.tries - 1

          if tries <= 0,
            do: {:reply, {:error, "Wrong code, and that was the last try: ask the computer for a new one"}, changed(%{state | code: nil})},
            else: {:reply, {:error, "Wrong code (#{tries} #{if tries == 1, do: "try", else: "tries"} left)"}, %{state | code: %{code | tries: tries}}}
        end
    end
  end

  def handle_call({:vouch, token, name, ip}, _from, state) do
    if is_binary(token) and token != "" and Enum.any?(state.devices, &(&1.hash == hash(token))) do
      {:reply, token, state}
    else
      {token, state} = add(state, name, ip)
      {:reply, token, changed(state)}
    end
  end

  def handle_call({:forget_token, token}, _from, state) do
    hash = hash(token)
    state = %{state | devices: Enum.reject(state.devices, &(&1.hash == hash))}
    save(state)
    {:reply, :ok, changed(state)}
  end

  def handle_call({:forget, id}, _from, state) do
    state = %{state | devices: Enum.reject(state.devices, &(id(&1) == id))}
    save(state)
    {:reply, :ok, changed(state)}
  end

  def handle_call(:status, _from, state), do: {:reply, status_of(state), state}

  defp status_of(state) do
    code = with %{} = c <- live(state.code), do: Map.take(c, [:code, :until])
    devices = for d <- state.devices, do: %{id: id(d), name: d.name, ip: d.ip, at: d.at}
    %{code: code, devices: devices}
  end

  defp add(state, name, ip) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    device = %{hash: hash(token), name: name, ip: ip, at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()}
    state = %{state | devices: [device | state.devices]}
    save(state)
    {token, state}
  end

  defp live(%{until: until} = code), do: if(until > now(), do: code)
  defp live(nil), do: nil

  # A device's id on the page: part of its token's hash, which says nothing about the token.
  defp id(device), do: binary_part(device.hash, 0, 12)

  defp hash(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

  defp digits, do: :crypto.strong_rand_bytes(4) |> :binary.decode_unsigned() |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")

  defp now, do: System.system_time(:millisecond)

  defp save(state) do
    File.mkdir_p!(Path.dirname(state.path))
    list = for d <- state.devices, do: %{hash: d.hash, name: d.name, ip: d.ip, at: d.at}
    File.write!(state.path, JSON.encode!(%{devices: list}) <> "\n")
    File.chmod(state.path, 0o600)
  end

  defp changed(state) do
    if state.on_change, do: state.on_change.(status_of(state))
    state
  end
end

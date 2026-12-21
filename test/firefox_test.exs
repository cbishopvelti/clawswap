defmodule Clawswap.FirefoxTest.Mozilla do
  @moduledoc false
  # A stand-in for Mozilla's add-on API: checks each request's JWT, takes an upload, validates it on the
  # second look, signs a version on the second look, and serves the signed file. It notes what it got.
  import Plug.Conn

  def init(state), do: state

  def call(conn, state) do
    note = fn entry -> Agent.update(state, &Map.update!(&1, :log, fn log -> log ++ [entry] end)) end
    settings = Agent.get(state, & &1)
    {:ok, body, conn} = read_body(conn, length: 10_000_000)

    with ["JWT " <> jwt] <- get_req_header(conn, "authorization"),
         [header, claims, mac] <- String.split(jwt, "."),
         true <- Base.url_decode64!(mac, padding: false) == :crypto.mac(:hmac, :sha256, settings.secret, header <> "." <> claims),
         %{"iss" => iss, "iat" => iat, "exp" => exp, "jti" => _} <- Jason.decode!(Base.url_decode64!(claims, padding: false)),
         true <- iss == settings.key and exp - iat <= 300 do
      route(conn, conn.method, conn.path_info, body, settings, note, state)
    else
      _ -> send_resp(conn, 401, ~s({"detail": "Incorrect authentication credentials."}))
    end
  end

  defp route(conn, "POST", ["api", "v5", "addons", "upload"], body, _, note, _) do
    [_, xpi] = Regex.run(~r/name="upload"; filename="[^"]+"\r\ncontent-type: [^\r]+\r\n\r\n(.*)\r\n--/s, body)
    channel = Regex.run(~r/name="channel"\r\n\r\n(\w+)\r\n/, body) |> List.last()
    {:ok, files} = :zip.unzip(xpi, [:memory])
    manifest = files |> List.keyfind(~c"manifest.json", 0) |> elem(1) |> Jason.decode!()
    note.({:upload, channel, manifest["version"], Enum.map(files, &to_string(elem(&1, 0)))})
    json(conn, %{uuid: "u1", processed: false})
  end

  defp route(conn, "GET", ["api", "v5", "addons", "upload", "u1"], _, settings, note, _) do
    note.(:check)

    cond do
      Enum.count(settings.log, &(&1 == :check)) < 1 -> json(conn, %{uuid: "u1", processed: false})
      settings.valid -> json(conn, %{uuid: "u1", processed: true, valid: true})
      true -> json(conn, %{processed: true, valid: false, validation: %{messages: [%{type: "error", message: "Bad <code>manifest</code>"}]}})
    end
  end

  defp route(conn, "GET", ["api", "v5", "addons", "addon", _], _, settings, note, _) do
    note.(:lookup)

    case settings.existing do
      nil -> send_resp(conn, 404, ~s({"detail": "Not found."}))
      version -> json(conn, %{latest_unlisted_version: version})
    end
  end

  defp route(conn, "PUT", ["api", "v5", "addons", "addon", id], body, _, note, _) do
    note.({:submit, id, Jason.decode!(body)})
    json(conn, %{guid: id, version: %{id: 42}})
  end

  defp route(conn, "GET", ["api", "v5", "addons", "addon", _, "versions", "42"], _, settings, note, _) do
    note.(:signing)

    cond do
      settings.review == :disabled -> json(conn, %{id: 42, file: %{status: "disabled"}})
      settings.review == :waiting or Enum.count(settings.log, &(&1 == :signing)) < 1 -> json(conn, %{id: 42, file: %{status: "unreviewed"}})
      true -> json(conn, %{id: 42, file: %{status: "public", url: "http://127.0.0.1:#{conn.port}/files/signed.xpi"}})
    end
  end

  defp route(conn, "GET", ["files", "signed.xpi"], _, _, note, _) do
    note.(:download)
    send_resp(conn, 200, "SIGNED-XPI")
  end

  defp json(conn, data), do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(data))
end

defmodule Clawswap.FirefoxTest do
  use ExUnit.Case, async: true

  alias Clawswap.Firefox
  alias Clawswap.FirefoxTest.Mozilla

  @moduletag :tmp_dir

  defp mozilla(settings \\ []) do
    settings = Map.merge(%{key: "user:1:2", secret: "s3cret", valid: true, review: :signs, existing: nil, log: []}, Map.new(settings))
    {:ok, state} = Agent.start_link(fn -> settings end)
    {:ok, server} = Bandit.start_link(plug: {Mozilla, state}, ip: :loopback, port: 0, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {state, "http://127.0.0.1:#{port}/api/v5/"}
  end

  defp source(dir, version \\ "1.0.0") do
    source = Path.join(dir, "ext")
    File.mkdir_p!(source)

    File.write!(Path.join(source, "manifest.json"), """
    {
      "manifest_version": 2,
      "version": "#{version}",
      "browser_specific_settings": {"gecko": {"id": "keys@example.dev"}}
    }
    """)

    File.write!(Path.join(source, "background.js"), "// keys\n")
    source
  end

  defp sign(dir, api, opts \\ []) do
    defaults = [source: Path.join(dir, "ext"), dir: Path.join(dir, "cache"), api: api, interval: 1, timeout: 1_000, time: 1_776_000_000]
    Firefox.sign({"user:1:2", "s3cret"}, Keyword.merge(defaults, opts))
  end

  test "the extension it ships is one Mozilla can file: an id and a version" do
    assert Firefox.id() == "claude-keys@clawswap.dev"
    assert Firefox.signed_version("1.0.0", 1_776_000_000) == "1.0.0.29600000"
    assert Firefox.signed_version("2.1.3.9", 60) == "2.1.3.1"
  end

  test "pack zips the extension's files", %{tmp_dir: dir} do
    xpi = Firefox.pack(Path.join(dir, "out/keys.xpi"), source(dir))
    {:ok, files} = :zip.unzip(String.to_charlist(xpi), [:memory])
    assert Enum.sort(for {name, _} <- files, do: to_string(name)) == ["background.js", "manifest.json"]
  end

  test "with_version changes only the manifest's own version" do
    json = ~s({"version": "1.0.0", "x": {"version": "keep"}})
    assert Firefox.with_version(json, "1.0.0.5") == ~s({"version": "1.0.0.5", "x": {"version": "keep"}})
  end

  test "the JWT is HS256 with the key as issuer, for a minute" do
    [header, claims, mac] = String.split(Firefox.jwt("user:1:2", "s3cret", 1000), ".")
    assert Jason.decode!(Base.url_decode64!(header, padding: false)) == %{"alg" => "HS256", "typ" => "JWT"}
    assert %{"iss" => "user:1:2", "iat" => 1000, "exp" => 1060, "jti" => _} = Jason.decode!(Base.url_decode64!(claims, padding: false))
    assert Base.url_decode64!(mac, padding: false) == :crypto.mac(:hmac, :sha256, "s3cret", header <> "." <> claims)
  end

  test "signs: uploads unlisted with a new version, adds it, waits for the signature, downloads it", %{tmp_dir: dir} do
    source(dir)
    {state, api} = mozilla()
    steps = self()

    assert {:ok, xpi, :signed} = sign(dir, api, log: &send(steps, {:step, &1}))
    assert xpi == Path.join(dir, "cache/clawswap-claude-keys-1.0.0.29600000.xpi")
    assert File.read!(xpi) == "SIGNED-XPI"
    assert_received {:step, "Uploading" <> _}

    assert [
             :lookup,
             {:upload, "unlisted", "1.0.0.29600000", ["background.js", "manifest.json"]},
             :check,
             :check,
             {:submit, "keys@example.dev", %{"version" => %{"upload" => "u1"}}},
             :signing,
             :signing,
             :download
           ] = Agent.get(state, & &1.log)

    # Signing the same files again keeps the copy; a change signs anew.
    assert {:ok, ^xpi, :kept} = sign(dir, api)
    File.write!(Path.join(dir, "ext/background.js"), "// keys, changed\n")
    assert {:ok, _, :signed} = sign(dir, api, time: 1_776_000_600)
    assert {:upload, _, "1.0.0.29600010", _} = Agent.get(state, &Enum.at(&1.log, 8))
  end

  test "a version Mozilla hasn't signed in time is picked up next time, not sent again", %{tmp_dir: dir} do
    source(dir)
    {state, api} = mozilla(review: :waiting)

    assert {:error, message} = sign(dir, api, timeout: 5)
    assert message =~ "hasn't signed version 1.0.0.29600000 yet"
    assert message =~ "https://addons.mozilla.org/developers/addons"

    Agent.update(state, &%{&1 | review: :signs, log: []})
    assert {:ok, xpi, :signed} = sign(dir, api)
    assert Path.basename(xpi) == "clawswap-claude-keys-1.0.0.29600000.xpi"
    log = Agent.get(state, & &1.log)
    refute Enum.any?(log, &match?({:upload, _, _, _}, &1))
    refute :lookup in log
  end

  test "picks up a version waiting for Mozilla that it has no note of", %{tmp_dir: dir} do
    source(dir)
    {state, api} = mozilla(existing: %{id: 42, version: "1.0.0.29599990", file: %{status: "unreviewed"}})

    assert {:ok, xpi, :signed} = sign(dir, api)
    assert Path.basename(xpi) == "clawswap-claude-keys-1.0.0.29599990.xpi"
    assert [:lookup, :signing, :signing, :download] = Agent.get(state, & &1.log)
  end

  test "a version Mozilla turned down is forgotten, so the next try sends a new one", %{tmp_dir: dir} do
    source(dir)
    {state, api} = mozilla(review: :disabled)
    assert {:error, message} = sign(dir, api)
    assert message =~ "turned down version 1.0.0.29600000"

    Agent.update(state, &%{&1 | review: :signs, log: []})
    assert {:ok, _, :signed} = sign(dir, api, time: 1_776_000_600)
    assert [:lookup, {:upload, _, "1.0.0.29600010", _} | _] = Agent.get(state, & &1.log)
  end

  test "says why Mozilla turned it down", %{tmp_dir: dir} do
    source(dir)
    {_, api} = mozilla(valid: false)
    assert {:error, message} = sign(dir, api)
    assert message =~ "Mozilla turned it down"
    assert message =~ "Bad manifest"
  end

  test "a wrong key says where to check it", %{tmp_dir: dir} do
    source(dir)
    {_, api} = mozilla()

    assert {:error, message} =
             Firefox.sign({"user:1:2", "wrong"}, source: Path.join(dir, "ext"), dir: Path.join(dir, "cache"), api: api, interval: 1)

    assert message =~ "turned down the API key"
    assert message =~ Firefox.keys_page()
  end

  test "credentials come from WEB_EXT_API_KEY/SECRET, else the saved file", %{tmp_dir: dir} do
    env = %{"XDG_CONFIG_HOME" => dir}
    assert Firefox.credentials(env) == :none
    file = Firefox.save_credentials("user:9", "abc", env)
    assert file == Path.join(dir, "clawswap/mozilla-api.json")
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600
    assert Firefox.credentials(env) == {:ok, {"user:9", "abc"}}
    env = Map.merge(env, %{"WEB_EXT_API_KEY" => "user:env", "WEB_EXT_API_SECRET" => "e"})
    assert Firefox.credentials(env) == {:ok, {"user:env", "e"}}
  end

  test "open opens a copy in Downloads, which snap Firefox can read", %{tmp_dir: dir} do
    xpi = Path.join(dir, ".cache/keys-1.0.0.1.xpi")
    File.mkdir_p!(Path.dirname(xpi))
    File.write!(xpi, "SIGNED")
    firefox = Path.join(dir, "firefox")
    File.write!(firefox, "#!/bin/sh\necho \"$1\" > \"$(dirname \"$0\")/opened\"\n")
    File.chmod!(firefox, 0o755)

    assert {:ok, copy} = Firefox.open(xpi, downloads: Path.join(dir, "Downloads"), firefox: firefox)
    assert copy == Path.join(dir, "Downloads/keys-1.0.0.1.xpi")
    assert File.read!(copy) == "SIGNED"
    opened = Path.join(dir, "opened")
    Enum.find(1..50, fn _ -> File.exists?(opened) or (Process.sleep(20) && false) end)
    assert File.read!(opened) == copy <> "\n"
  end

  describe "install_dev" do
    defp profiles_ini(root) do
      File.mkdir_p!(Path.join(root, "abc.dev-edition-default"))
      File.mkdir_p!(Path.join(root, "xyz.default-release"))

      File.write!(Path.join(root, "profiles.ini"), """
      [Install4F96D1932A9F858E]
      Default=abc.dev-edition-default

      [Profile1]
      Name=default-release
      IsRelative=1
      Path=xyz.default-release

      [Profile0]
      Name=dev-edition-default
      IsRelative=1
      Path=abc.dev-edition-default

      [General]
      StartWithLastProfile=1
      """)
    end

    test "links Developer Edition's profile to the checkout and lets it load unsigned", %{tmp_dir: dir} do
      root = Path.join(dir, "firefox")
      profiles_ini(root)
      profile = Path.join(root, "abc.dev-edition-default")
      File.write!(Path.join(profile, "user.js"), ~s|user_pref("mine", 1);\nuser_pref("xpinstall.signatures.required", true);\n|)
      source = source(dir)

      assert {:ok, ^profile} = Firefox.install_dev(root: root, source: source)
      assert File.read!(Path.join(profile, "extensions/keys@example.dev")) == source <> "\n"
      user_js = File.read!(Path.join(profile, "user.js"))
      assert user_js =~ ~s|user_pref("mine", 1);|
      assert user_js =~ ~s|user_pref("xpinstall.signatures.required", false);|
      refute user_js =~ ~s|"xpinstall.signatures.required", true|
      assert user_js =~ ~s|user_pref("extensions.startupScanScopes", 1);|
      assert user_js =~ ~s|user_pref("extensions.autoDisableScopes", 14);|

      # Again: the same, not twice.
      assert {:ok, ^profile} = Firefox.install_dev(root: root, source: source)
      assert File.read!(Path.join(profile, "user.js")) == user_js
    end

    test "takes a profile by name or folder, and says what's there when it can't find one", %{tmp_dir: dir} do
      root = Path.join(dir, "firefox")
      source = source(dir)
      assert {:error, message} = Firefox.install_dev(root: root, source: source)
      assert message =~ "No Firefox profiles"

      profiles_ini(root)
      release = Path.join(root, "xyz.default-release")
      assert {:ok, ^release} = Firefox.install_dev(root: root, source: source, profile: "default-release")
      assert {:ok, ^release} = Firefox.install_dev(root: root, source: source, profile: release)
      assert {:error, message} = Firefox.install_dev(root: root, source: source, profile: "nope")
      assert message =~ "dev-edition-default, default-release" or message =~ "default-release, dev-edition-default"

      File.write!(Path.join(root, "profiles.ini"), "[Profile0]\nName=default-release\nIsRelative=1\nPath=xyz.default-release\n")
      assert {:error, message} = Firefox.install_dev(root: root, source: source)
      assert message =~ "No Firefox Developer Edition profile"
    end
  end

  test "looks for profiles where Firefox 147 and later put them, and where they were before" do
    assert Firefox.profile_roots(%{"HOME" => "/h"}) == ["/h/.config/mozilla/firefox", "/h/.mozilla/firefox"]
    assert Firefox.profile_roots(%{"HOME" => "/h", "XDG_CONFIG_HOME" => "/c"}) == ["/c/mozilla/firefox", "/h/.mozilla/firefox"]
  end

  describe "restart" do
    test "finds the Firefox using the profile from its lock, asks it to quit, and starts it again", %{tmp_dir: dir} do
      profile = Path.join(dir, "profile")
      File.mkdir_p!(profile)
      assert Firefox.running(profile) == nil

      {out, 0} = System.cmd("sh", ["-c", "sleep 30 >/dev/null 2>&1 & echo $!"])
      pid = out |> String.trim() |> String.to_integer()
      on_exit(fn -> System.cmd("kill", ["#{pid}"], stderr_to_stdout: true) end)
      File.ln_s!("127.0.1.1:+#{pid}", Path.join(profile, "lock"))

      assert {^pid, exe} = Firefox.running(profile)
      assert Path.basename(exe) == "sleep"
      assert {:ok, :restarted} = Firefox.restart(profile, wait: 2_000)
      refute File.exists?("/proc/#{pid}")
    end

    test "starts Developer Edition on the profile when it isn't running", %{tmp_dir: dir} do
      profile = Path.join(dir, "profile")
      File.mkdir_p!(profile)
      firefox = Path.join(dir, "firefox-devedition")
      File.write!(firefox, "#!/bin/sh\necho \"$@\" > \"$(dirname \"$0\")/started\"\n")
      File.chmod!(firefox, 0o755)

      assert {:ok, :started} = Firefox.restart(profile, executable: firefox)
      started = Path.join(dir, "started")
      Enum.find(1..50, fn _ -> File.exists?(started) or (Process.sleep(20) && false) end)
      assert File.read!(started) == "--profile #{profile}\n"
    end
  end
end

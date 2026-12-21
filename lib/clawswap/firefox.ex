defmodule Clawswap.Firefox do
  @moduledoc """
  Packs the Claude Code keys' Firefox extension (`firefox/clawswap`) as an .xpi, and has Mozilla sign it.

  Release Firefox only installs an extension Mozilla signed. Signing it as your own (unlisted: it isn't on
  addons.mozilla.org's store, and nobody else sees it) goes through Mozilla's add-on API with an API key and
  secret from https://addons.mozilla.org/developers/addon/api/key/, the way `web-ext sign` does:

    1. upload the .xpi (`POST upload/`, channel unlisted) and wait until it's validated;
    2. make it a version of the add-on (`PUT addon/<id>/`, which also makes the add-on the first time);
    3. wait until the version's file is signed (its status turns public), then download it.

  Mozilla takes each version number once, so the signed copy's version is the manifest's with the minute
  it was signed after it (1.0.0 is signed as 1.0.0.29613420): signing again after the extension changed
  needs no edit to the manifest, and Firefox takes the newer copy as an update. The last signed copy is
  kept, with a hash of the files it came from, so signing the same files again only reuses it.
  """

  @source Path.expand("../../firefox/clawswap", __DIR__)
  @api "https://addons.mozilla.org/api/v5/"
  @keys_page "https://addons.mozilla.org/developers/addon/api/key/"

  @doc "The extension's folder: firefox/clawswap in clawswap's checkout (the `:firefox_source` app env, in tests)."
  def source, do: Application.get_env(:clawswap, :firefox_source, @source)

  @doc "Where Mozilla's API keys are made."
  def keys_page, do: @keys_page

  @doc "clawswap's cache folder (`$XDG_CACHE_HOME/clawswap`, `~/.cache/clawswap` without it)."
  def cache_dir(env \\ System.get_env()), do: Path.join(env["XDG_CACHE_HOME"] || Path.expand("~/.cache"), "clawswap")

  @doc "Zips `source` into `xpi` (unsigned, as it is). Returns `xpi`."
  def pack(xpi, source \\ source()), do: zip(xpi, files(source))

  # The extension's files as `{name, contents}`, in name order.
  defp files(source) do
    for name <- source |> File.ls!() |> Enum.sort(), File.regular?(Path.join(source, name)), do: {name, File.read!(Path.join(source, name))}
  end

  defp zip(xpi, files) do
    File.mkdir_p!(Path.dirname(xpi))
    File.rm(xpi)
    {:ok, _} = :zip.create(String.to_charlist(xpi), for({name, data} <- files, do: {String.to_charlist(name), data}))
    xpi
  end

  @doc "A hash of the extension's files, which says whether the last signed copy is still them."
  def hash(source \\ source()) do
    files(source)
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {name, data}, acc ->
      acc |> :crypto.hash_update(<<byte_size(name)::32, name::binary, byte_size(data)::64>>) |> :crypto.hash_update(data)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "The extension's id (the manifest's gecko id), which Mozilla files its versions under."
  def id(source \\ source()), do: manifest(source)["browser_specific_settings"]["gecko"]["id"]

  defp manifest(source), do: source |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

  @doc """
  The version a copy signed at `time` gets: the manifest's version (three numbers at most) with the minute
  after it, counted from 1970, so each signing has a new, higher number.
  """
  def signed_version(base, time \\ System.os_time(:second)) do
    base = base |> String.split(".") |> Enum.take(3) |> Enum.join(".")
    "#{base}.#{div(time, 60)}"
  end

  @doc "The manifest with its version set to `version`."
  def with_version(manifest_json, version) do
    Regex.replace(~r/("version"\s*:\s*")[^"]*(")/, manifest_json, "\\g{1}#{version}\\g{2}", global: false)
  end

  @doc """
  Mozilla's API key and secret: `WEB_EXT_API_KEY` and `WEB_EXT_API_SECRET` (as web-ext reads them), else
  the ones kept in `credentials_file/1`. `{:ok, {key, secret}}` or `:none`.
  """
  def credentials(env \\ System.get_env()) do
    with {:env, key, secret} when key in [nil, ""] or secret in [nil, ""] <- {:env, env["WEB_EXT_API_KEY"], env["WEB_EXT_API_SECRET"]},
         {:ok, json} <- File.read(credentials_file(env)),
         {:ok, %{"key" => key, "secret" => secret}} when key != "" and secret != "" <- Jason.decode(json) do
      {:ok, {key, secret}}
    else
      {:env, key, secret} -> {:ok, {key, secret}}
      _ -> :none
    end
  end

  @doc "Where `save_credentials/3` keeps the key and secret: `$XDG_CONFIG_HOME/clawswap/mozilla-api.json`."
  def credentials_file(env \\ System.get_env()) do
    Path.join([env["XDG_CONFIG_HOME"] || Path.join(env["HOME"] || Path.expand("~"), ".config"), "clawswap", "mozilla-api.json"])
  end

  @doc "Keeps the key and secret for next time, readable only by you."
  def save_credentials(key, secret, env \\ System.get_env()) do
    file = credentials_file(env)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "")
    File.chmod!(file, 0o600)
    File.write!(file, Jason.encode!(%{key: key, secret: secret}))
    file
  end

  @doc """
  A signed copy of the extension: the last one, if the extension's files haven't changed since, else a new
  one from Mozilla. `{:ok, path, :kept | :signed}` or `{:error, message}`.

  Mozilla can hold a new add-on for a person to review, which can take days. Waiting gives up after
  `:timeout`, and the version stays noted as waiting: signing the same files again picks that version up
  (and downloads it once Mozilla has signed it) rather than uploading another.

  Options: `:source`, `:dir` (where the copies go, clawswap's cache), `:api` (the API's base URL),
  `:interval` and `:timeout` (milliseconds, for the waits), `:time` (seconds, for the version) and `:log`
  (a one-argument function told each step).
  """
  def sign({key, secret}, opts \\ []) do
    source = Keyword.get_lazy(opts, :source, &source/0)
    dir = Keyword.get(opts, :dir, cache_dir())
    log = Keyword.get(opts, :log, fn _ -> :ok end)
    hash = hash(source)
    state_file = Path.join(dir, "firefox-signed.json")
    File.mkdir_p!(dir)

    client = %{
      api: Keyword.get(opts, :api, System.get_env("CLAWSWAP_AMO_API") || @api),
      key: key,
      secret: secret,
      interval: Keyword.get(opts, :interval, 2_000),
      timeout: Keyword.get(opts, :timeout, 900_000),
      log: log,
      time: Keyword.get(opts, :time, System.os_time(:second))
    }

    case state(state_file, hash) do
      %{"file" => file} when is_binary(file) ->
        {:ok, file, :kept}

      %{"version" => version, "version_id" => version_id} ->
        log.("Version #{version} is already with Mozilla; checking on it")
        finish(client, state_file, hash, id(source), version, version_id, Path.join(dir, "clawswap-claude-keys-#{version}.xpi"))

      :other ->
        upload_and_finish(client, source, dir, state_file, hash)

      nil ->
        case waiting(client, id(source)) do
          {version, version_id} ->
            log.("Version #{version} is already waiting for Mozilla; checking on it rather than sending another")
            File.write!(state_file, Jason.encode!(%{hash: hash, version: version, version_id: version_id}))
            finish(client, state_file, hash, id(source), version, version_id, Path.join(dir, "clawswap-claude-keys-#{version}.xpi"))

          nil ->
            upload_and_finish(client, source, dir, state_file, hash)
        end
    end
  end

  defp upload_and_finish(client, source, dir, state_file, hash) do
    log = client.log

    version = signed_version(manifest(source)["version"], client.time)
    files = for {name, data} <- files(source), do: {name, if(name == "manifest.json", do: with_version(data, version), else: data)}
    upload = zip(Path.join(dir, "clawswap-claude-keys-#{version}.unsigned.xpi"), files)

    with {:ok, uuid} <- upload(client, upload, log),
         {:ok, version_id} <- submit(client, id(source), uuid, log) do
      File.rm(upload)
      File.write!(state_file, Jason.encode!(%{hash: hash, version: version, version_id: version_id}))
      finish(client, state_file, hash, id(source), version, version_id, Path.join(dir, "clawswap-claude-keys-#{version}.xpi"))
    end
  end

  # The add-on's latest unlisted version, as `{version, id}`, if it's still waiting for Mozilla's review
  # (sent by an earlier run that gave up waiting, or that clawswap didn't note); nil otherwise, or when
  # there's no such add-on yet.
  defp waiting(client, id) do
    case call(client, :get, "addons/addon/#{id}/", nil, "Looking up the add-on") do
      {:ok, %{"latest_unlisted_version" => %{"id" => version_id, "version" => version, "file" => %{"status" => "unreviewed"}}}} ->
        {version, version_id}

      _ ->
        nil
    end
  end

  # Waits for Mozilla to sign the version, downloads it and notes it as the signed copy. If Mozilla
  # turned it down, forgets it, so the next try uploads again.
  defp finish(client, state_file, hash, id, version, version_id, signed) do
    case wait_signed(client, id, version_id) do
      {:ok, url} ->
        with :ok <- download(client, url, signed) do
          File.write!(state_file, Jason.encode!(%{hash: hash, file: signed, version: version}))
          {:ok, signed, :signed}
        end

      {:error, :timeout} ->
        {:error,
         """
         Mozilla hasn't signed version #{version} yet: it's waiting for review, which for a new add-on can \
         be a person's and take hours or days. Its status is on https://addons.mozilla.org/developers/addons \
         (clawswap: Claude Code keys). Run clawswap firefox --sign again later: it picks this version up \
         rather than sending another.\
         """}

      {:error, :disabled} ->
        File.rm(state_file)

        {:error,
         "Mozilla turned down version #{version} instead of signing it; https://addons.mozilla.org/developers/addons says why (and an email from Mozilla should)"}

      {:error, _} = error ->
        error
    end
  end

  # What the state file notes for these files: the signed copy (if it's still there), or the version
  # waiting for Mozilla. :other when it notes other files (so a version waiting for Mozilla isn't these
  # files), nil when there's nothing.
  defp state(state_file, hash) do
    with {:ok, json} <- File.read(state_file),
         {:ok, %{"hash" => noted} = state} <- Jason.decode(json) do
      case state do
        _ when noted != hash -> :other
        %{"file" => file} -> if File.regular?(file), do: state, else: :other
        %{"version_id" => _} -> state
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp upload(client, xpi, log) do
    log.("Uploading #{Path.basename(xpi)} to Mozilla")
    boundary = "clawswap" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    body =
      IO.iodata_to_binary([
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"channel\"\r\n\r\nunlisted\r\n",
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"upload\"; filename=\"#{Path.basename(xpi)}\"\r\n",
        "content-type: application/x-xpinstall\r\n\r\n",
        File.read!(xpi),
        "\r\n--#{boundary}--\r\n"
      ])

    with {:ok, %{"uuid" => uuid}} <- call(client, :post, "addons/upload/", {"multipart/form-data; boundary=#{boundary}", body}, "Uploading it") do
      log.("Waiting for Mozilla to check it")

      checked =
        poll(client, "addons/upload/#{uuid}/", "Mozilla's check", fn
          %{"processed" => true, "valid" => true} -> {:done, uuid}
          %{"processed" => true} = upload -> {:error, "Mozilla turned it down:\n" <> problems(upload)}
          _ -> :wait
        end)

      with {:error, :timeout} <- checked, do: {:error, "Mozilla didn't finish checking the upload in time; try again later"}
    end
  end

  defp problems(upload) do
    messages = get_in(upload, ["validation", "messages"]) || []

    case for(%{"type" => "error"} = m <- messages, do: "  * " <> strip_tags(m["message"] || "")) do
      [] -> "  " <> inspect(upload["validation"] || upload)
      lines -> Enum.join(lines, "\n")
    end
  end

  defp strip_tags(text), do: Regex.replace(~r/<[^>]*>/, text, "")

  defp submit(client, id, uuid, log) do
    log.("Adding it as an unlisted version of #{id}")
    body = Jason.encode!(%{version: %{upload: uuid}})

    case call(client, :put, "addons/addon/#{id}/", {"application/json", body}, "Adding the version") do
      {:ok, %{"version" => %{"id" => version_id}}} -> {:ok, version_id}
      {:ok, other} -> {:error, "Mozilla's answer had no version: #{inspect(other)}"}
      error -> error
    end
  end

  defp wait_signed(client, id, version_id) do
    client.log.("Waiting for Mozilla to sign it (often a minute or two; a new add-on can wait for a person's review)")

    poll(client, "addons/addon/#{id}/versions/#{version_id}/", "Signing", fn
      %{"file" => %{"status" => "public", "url" => url}} when is_binary(url) -> {:done, url}
      %{"file" => %{"status" => "disabled"}} -> {:error, :disabled}
      _ -> :wait
    end)
  end

  # Asks again every interval until `check` says done or failed; `{:error, :timeout}` after the timeout.
  # Says how long it's been each minute.
  defp poll(client, path, what, check, waited \\ 0) do
    with {:ok, body} <- call(client, :get, path, nil, what) do
      case check.(body) do
        {:done, value} ->
          {:ok, value}

        {:error, _} = error ->
          error

        :wait when waited >= client.timeout ->
          {:error, :timeout}

        :wait ->
          Process.sleep(client.interval)
          waited = waited + client.interval
          if div(waited, 60_000) > div(waited - client.interval, 60_000), do: client.log.("  still waiting (#{div(waited, 60_000)} min)")
          poll(client, path, what, check, waited)
      end
    end
  end

  defp download(client, url, path) do
    case request(client, :get, url, nil) do
      {:ok, status, body} when status in 200..299 ->
        File.write!(path, body)
        :ok

      {:ok, status, body} ->
        {:error, "Downloading the signed copy: HTTP #{status} #{String.slice(body, 0, 300)}"}

      {:error, reason} ->
        {:error, "Downloading the signed copy: #{reason}"}
    end
  end

  # A JSON call to the API: `{:ok, decoded}` or `{:error, message}` saying what failed.
  defp call(client, method, path, body, what) do
    case request(client, method, client.api <> path, body) do
      {:ok, status, response} when status in 200..299 ->
        case Jason.decode(response) do
          {:ok, decoded} -> {:ok, decoded}
          _ -> {:error, "#{what}: Mozilla's answer wasn't JSON: #{String.slice(response, 0, 300)}"}
        end

      {:ok, 401, response} ->
        {:error, "#{what}: Mozilla turned down the API key (#{String.slice(response, 0, 300)}). Check it on #{@keys_page}"}

      {:ok, status, response} ->
        {:error, "#{what}: HTTP #{status} #{String.slice(response, 0, 500)}"}

      {:error, reason} ->
        {:error, "#{what}: #{reason}"}
    end
  end

  defp request(client, method, url, body) do
    :inets.start()
    :ssl.start()

    headers = [
      {~c"authorization", String.to_charlist("JWT " <> jwt(client.key, client.secret))},
      {~c"accept", ~c"application/json"},
      {~c"user-agent", ~c"clawswap"}
    ]

    url = String.to_charlist(url)
    request = if body, do: {url, headers, String.to_charlist(elem(body, 0)), elem(body, 1)}, else: {url, headers}
    ssl = if String.starts_with?(client.api, "https:"), do: [ssl: Clawswap.GitHub.ssl_options()], else: []

    case :httpc.request(method, request, ssl ++ [timeout: 120_000], body_format: :binary) do
      {:ok, {{_, status, _}, _, response}} -> {:ok, status, response}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  @doc "A JWT for Mozilla's API: HS256 with the secret, the key as issuer, good for a minute."
  def jwt(key, secret, now \\ System.os_time(:second)) do
    encode = &Base.url_encode64(&1, padding: false)
    header = encode.(Jason.encode!(%{alg: "HS256", typ: "JWT"}))
    jti = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    claims = encode.(Jason.encode!(%{iss: key, jti: jti, iat: now, exp: now + 60}))
    "#{header}.#{claims}." <> encode.(:crypto.mac(:hmac, :sha256, secret, "#{header}.#{claims}"))
  end

  # The prefs `install_dev/1` sets in the profile's user.js: no signature needed (Developer Edition,
  # Nightly and ESR honour it; release Firefox doesn't), and look in the profile's extensions folder for
  # changes at startup, where the link to the checkout is; and turn on what's found there without asking
  # (Firefox's default, 15, asks for every scope; 14 leaves out the profile's own folder).
  @dev_prefs [
    {"xpinstall.signatures.required", "false"},
    {"extensions.startupScanScopes", "1"},
    {"extensions.autoDisableScopes", "14"}
  ]

  @doc """
  Installs the extension unsigned, straight from clawswap's checkout, in a Firefox profile: a link file
  named for the extension's id in the profile's `extensions` folder, holding the folder's path (Firefox
  reads the extension from there), and prefs in its user.js that let it load unsigned. Firefox picks it up
  when it next starts. After that, an update to clawswap's checkout is the extension's update: it reloads
  itself when the daemon's copy of its files differs from what it loaded.

  Only Firefox Developer Edition, Nightly and ESR load an unsigned extension. `{:ok, profile_dir}` or
  `{:error, message}`.

  Options: `:profile` (a profile's name or folder; the default is Developer Edition's,
  "dev-edition-default"), `:root` (where profiles.ini is; `profile_roots/1` without it) and `:source`.
  """
  def install_dev(opts \\ []) do
    source = Keyword.get_lazy(opts, :source, &source/0)
    roots = if root = opts[:root], do: [root], else: profile_roots()

    with {:ok, profile} <- profile(roots, Keyword.get(opts, :profile)) do
      extensions = Path.join(profile, "extensions")
      File.mkdir_p!(extensions)
      File.rm_rf(Path.join(extensions, id(source) <> ".xpi"))
      File.write!(Path.join(extensions, id(source)), source <> "\n")
      set_prefs(Path.join(profile, "user.js"), @dev_prefs)
      {:ok, profile}
    end
  end

  @doc """
  Where Firefox keeps its profiles (and profiles.ini) on Linux: `$XDG_CONFIG_HOME/mozilla/firefox`
  (`~/.config/mozilla/firefox`), where Firefox 147 and later make new ones, and `~/.mozilla/firefox`, where
  they were before.
  """
  def profile_roots(env \\ System.get_env()) do
    home = env["HOME"] || System.user_home() || Path.expand("~")
    config = if env["XDG_CONFIG_HOME"] in [nil, ""], do: Path.join(home, ".config"), else: env["XDG_CONFIG_HOME"]
    [Path.join(config, "mozilla/firefox"), Path.join(home, ".mozilla/firefox")]
  end

  @doc """
  The Firefox using `profile` now, as `{pid, executable}` (from the profile's lock, which names the
  process, and /proc), or nil when none is.
  """
  def running(profile) do
    with {:ok, target} <- :file.read_link(String.to_charlist(Path.join(profile, "lock"))),
         [_, pid] <- Regex.run(~r/:\+(\d+)$/, to_string(target)),
         {:ok, exe} <- :file.read_link(String.to_charlist("/proc/#{pid}/exe")) do
      {String.to_integer(pid), to_string(exe)}
    else
      _ -> nil
    end
  end

  @doc """
  Restarts the Firefox using `profile` (or starts one, `firefox-devedition` on the PATH, when none is), so
  it picks up the extension: asks it to quit (as closing its window does, so it restores your tabs if it's
  set to), waits for it to go, and starts it again on the same profile. `{:ok, :restarted | :started}` or
  `{:error, message}`.

  Options: `:executable` (the Firefox to start when none is running) and `:wait` (milliseconds to wait for
  it to quit, 20 s).
  """
  def restart(profile, opts \\ []) do
    {exe, how} =
      case running(profile) do
        {pid, exe} ->
          System.cmd("kill", ["-TERM", "#{pid}"])
          {(gone?(pid, Keyword.get(opts, :wait, 20_000)) && exe) || {:still_running, pid}, :restarted}

        nil ->
          {opts[:executable] || System.find_executable("firefox-devedition"), :started}
      end

    case exe do
      {:still_running, pid} ->
        {:error, "Firefox (#{pid}) didn't quit; quit it yourself and open it again"}

      nil ->
        {:error, "no firefox-devedition on the PATH to start"}

      exe ->
        # In the background, as Firefox runs until it's quit.
        System.cmd("sh", ["-c", ~s(nohup "$0" --profile "$1" >/dev/null 2>&1 &), exe, profile])
        {:ok, how}
    end
  end

  defp gone?(pid, wait) do
    Enum.any?(0..div(wait, 100), fn _ -> not File.exists?("/proc/#{pid}") or (Process.sleep(100) && false) end)
  end

  @doc "The Firefox profiles under `root` (from its profiles.ini), as `{name, folder}`."
  def profiles(root) do
    case File.read(Path.join(root, "profiles.ini")) do
      {:ok, ini} ->
        ini
        |> String.split(~r/^\[/m, trim: true)
        |> Enum.filter(&String.starts_with?(&1, "Profile"))
        |> Enum.map(fn section ->
          fields = for line <- String.split(section, "\n"), [k, v] <- [String.split(String.trim(line), "=", parts: 2)], into: %{}, do: {k, v}
          folder = if fields["IsRelative"] == "0", do: fields["Path"], else: Path.join(root, fields["Path"] || "")
          {fields["Name"], folder}
        end)

      {:error, _} ->
        []
    end
  end

  defp profile(roots, wanted) do
    profiles = Enum.flat_map(roots, &profiles/1)
    names = Enum.map_join(profiles, ", ", &elem(&1, 0))
    where = Enum.join(roots, " or ")

    cond do
      wanted && File.dir?(wanted) ->
        {:ok, Path.expand(wanted)}

      wanted ->
        case List.keyfind(profiles, wanted, 0) do
          {_, folder} -> {:ok, folder}
          nil -> {:error, "No Firefox profile named #{wanted} in #{where} (there are: #{names})"}
        end

      found = List.keyfind(profiles, "dev-edition-default", 0) ->
        {:ok, elem(found, 1)}

      profiles == [] ->
        {:error, "No Firefox profiles in #{where}: install Firefox Developer Edition and start it once, then run this again"}

      true ->
        {:error,
         "No Firefox Developer Edition profile (dev-edition-default) in #{where}: start Developer Edition once, or name a profile of a Nightly or ESR with --profile (there are: #{names})"}
    end
  end

  # Sets `prefs` in a user.js, replacing earlier lines for the same prefs and keeping the rest.
  defp set_prefs(user_js, prefs) do
    names = for {name, _} <- prefs, do: name

    old =
      case File.read(user_js) do
        {:ok, text} -> text
        {:error, _} -> ""
      end

    kept = for line <- String.split(old, "\n"), line != "", not Enum.any?(names, &String.contains?(line, ~s("#{&1}"))), do: line
    lines = kept ++ for({name, value} <- prefs, do: ~s|user_pref("#{name}", #{value}); // clawswap firefox --dev|)
    File.write!(user_js, Enum.join(lines, "\n") <> "\n")
  end

  @doc """
  Opens `xpi` in Firefox, which asks whether to add it (in the window you have open, if Firefox is running).
  It opens a copy in your Downloads folder: Ubuntu's snap Firefox can't read hidden folders such as
  `~/.cache` ("Access to the file was denied"). `{:ok, copy}`, or `{:error, message}` when there's no
  Firefox to open it in.

  Options: `:downloads` (the folder for the copy; `xdg-user-dir DOWNLOAD`, else `~/Downloads`) and
  `:firefox` (the Firefox to run; `firefox` on PATH).
  """
  def open(xpi, opts \\ []) do
    downloads = Keyword.get_lazy(opts, :downloads, &downloads_dir/0)
    File.mkdir_p!(downloads)
    copy = Path.join(downloads, Path.basename(xpi))
    File.cp!(xpi, copy)

    result =
      cond do
        opts[:firefox] == nil and :os.type() == {:unix, :darwin} ->
          System.cmd("open", ["-a", "Firefox", copy], stderr_to_stdout: true) |> opened()

        exe = opts[:firefox] || System.find_executable("firefox") ->
          # Firefox doesn't return until it quits if it wasn't running, so start it in the background.
          System.cmd("sh", ["-c", ~s(nohup "$0" "$1" >/dev/null 2>&1 &), exe, copy]) |> opened()

        true ->
          {:error, "no firefox on PATH"}
      end

    with :ok <- result, do: {:ok, copy}
  end

  @doc "The Downloads folder: `xdg-user-dir DOWNLOAD`, else `~/Downloads`."
  def downloads_dir do
    with exe when is_binary(exe) <- System.find_executable("xdg-user-dir"),
         {dir, 0} <- System.cmd(exe, ["DOWNLOAD"]),
         dir = String.trim(dir),
         true <- dir != "" and dir != System.user_home() do
      dir
    else
      _ -> Path.join(System.user_home() || Path.expand("~"), "Downloads")
    end
  end

  defp opened({_, 0}), do: :ok
  defp opened({output, _}), do: {:error, String.trim(output)}
end

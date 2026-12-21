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

  @doc "The extension's folder."
  def source, do: @source

  @doc "Where Mozilla's API keys are made."
  def keys_page, do: @keys_page

  @doc "clawswap's cache folder (`$XDG_CACHE_HOME/clawswap`, `~/.cache/clawswap` without it)."
  def cache_dir(env \\ System.get_env()), do: Path.join(env["XDG_CACHE_HOME"] || Path.expand("~/.cache"), "clawswap")

  @doc "Zips `source` into `xpi` (unsigned, as it is). Returns `xpi`."
  def pack(xpi, source \\ @source), do: zip(xpi, files(source))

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
  def hash(source \\ @source) do
    files(source)
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {name, data}, acc ->
      acc |> :crypto.hash_update(<<byte_size(name)::32, name::binary, byte_size(data)::64>>) |> :crypto.hash_update(data)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "The extension's id (the manifest's gecko id), which Mozilla files its versions under."
  def id(source \\ @source), do: manifest(source)["browser_specific_settings"]["gecko"]["id"]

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

  Options: `:source`, `:dir` (where the copies go, clawswap's cache), `:api` (the API's base URL),
  `:interval` and `:timeout` (milliseconds, for the waits), `:time` (seconds, for the version) and `:log`
  (a one-argument function told each step).
  """
  def sign({key, secret}, opts \\ []) do
    source = Keyword.get(opts, :source, @source)
    dir = Keyword.get(opts, :dir, cache_dir())
    log = Keyword.get(opts, :log, fn _ -> :ok end)
    hash = hash(source)
    state_file = Path.join(dir, "firefox-signed.json")

    case kept(state_file, hash) do
      {:ok, path} ->
        {:ok, path, :kept}

      :none ->
        client = %{
          api: Keyword.get(opts, :api, System.get_env("CLAWSWAP_AMO_API") || @api),
          key: key,
          secret: secret,
          interval: Keyword.get(opts, :interval, 2_000),
          timeout: Keyword.get(opts, :timeout, 600_000)
        }

        version = signed_version(manifest(source)["version"], Keyword.get(opts, :time, System.os_time(:second)))
        files = for {name, data} <- files(source), do: {name, if(name == "manifest.json", do: with_version(data, version), else: data)}
        upload = zip(Path.join(dir, "clawswap-claude-keys-#{version}.unsigned.xpi"), files)
        signed = Path.join(dir, "clawswap-claude-keys-#{version}.xpi")

        with {:ok, uuid} <- upload(client, upload, log),
             {:ok, version_id} <- submit(client, id(source), uuid, log),
             {:ok, url} <- wait_signed(client, id(source), version_id, log),
             :ok <- download(client, url, signed) do
          File.rm(upload)
          File.write!(state_file, Jason.encode!(%{hash: hash, file: signed, version: version}))
          {:ok, signed, :signed}
        end
    end
  end

  defp kept(state_file, hash) do
    with {:ok, json} <- File.read(state_file),
         {:ok, %{"hash" => ^hash, "file" => file}} <- Jason.decode(json),
         true <- File.regular?(file) do
      {:ok, file}
    else
      _ -> :none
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

      poll(client, "addons/upload/#{uuid}/", "Mozilla's check", fn
        %{"processed" => true, "valid" => true} -> {:done, uuid}
        %{"processed" => true} = upload -> {:error, "Mozilla turned it down:\n" <> problems(upload)}
        _ -> :wait
      end)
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

  defp wait_signed(client, id, version_id, log) do
    log.("Waiting for Mozilla to sign it (usually a minute or two)")

    poll(client, "addons/addon/#{id}/versions/#{version_id}/", "Signing", fn
      %{"file" => %{"status" => "public", "url" => url}} when is_binary(url) -> {:done, url}
      %{"file" => %{"status" => "disabled"}} -> {:error, "Mozilla disabled this version instead of signing it"}
      _ -> :wait
    end)
  end

  defp poll(client, path, what, check, waited \\ 0) do
    with {:ok, body} <- call(client, :get, path, nil, what) do
      case check.(body) do
        {:done, value} ->
          {:ok, value}

        {:error, _} = error ->
          error

        :wait when waited >= client.timeout ->
          {:error, "#{what} didn't finish in #{div(client.timeout, 1000)}s; try again later"}

        :wait ->
          Process.sleep(client.interval)
          poll(client, path, what, check, waited + client.interval)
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

  @doc """
  Opens `xpi` in Firefox, which asks whether to add it (in the window you have open, if Firefox is running).
  `:ok`, or `{:error, message}` when there's no Firefox to open it in.
  """
  def open(xpi) do
    cond do
      :os.type() == {:unix, :darwin} ->
        System.cmd("open", ["-a", "Firefox", xpi], stderr_to_stdout: true) |> opened()

      exe = System.find_executable("firefox") ->
        # Firefox doesn't return until it quits if it wasn't running, so start it in the background.
        System.cmd("sh", ["-c", ~s(nohup "$0" "$1" >/dev/null 2>&1 &), exe, xpi]) |> opened()

      true ->
        {:error, "no firefox on PATH"}
    end
  end

  defp opened({_, 0}), do: :ok
  defp opened({output, _}), do: {:error, String.trim(output)}
end

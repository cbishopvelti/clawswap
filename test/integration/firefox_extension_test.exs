defmodule Clawswap.FirefoxExtensionTest do
  # The Claude Code keys end to end in a real Firefox: the daemon's API and Clawswap.ClaudeWeb, the extension
  # (firefox/clawswap, installed as a temporary add-on over WebDriver BiDi), and a page that stands in for
  # Claude Code. CLAWSWAP_FIREFOX names the binary when `firefox` on the PATH isn't the one.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Clawswap.ClaudeWeb
  alias Clawswap.Test.{Bidi, ClaudeStandIn}

  @extension Path.expand("../../firefox/clawswap", __DIR__)
  @id "claude-keys@clawswap.dev"

  setup do
    dir = Path.join(System.tmp_dir!(), "clawswap-firefox-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "code"))
    for {name, html} <- ClaudeStandIn.pages(), do: File.write!(Path.join([dir, "code", name]), html)
    File.write!(Path.join(dir, "app.html"), "<!doctype html><title>The app</title><body style='background:#c33'><h1>The app</h1>")

    # The pages, over http: newer Firefox won't let an extension into a file: tab.
    pages = free_port()
    start_supervised!({Bandit, plug: {Plug.Static, at: "/", from: dir}, ip: {127, 0, 0, 1}, port: pages, startup_log: false}, id: :pages)
    site = "http://127.0.0.1:#{pages}"

    # The daemon's API, with the extension's go-between.
    start_supervised!(ClaudeWeb)
    daemon = free_port()
    start_daemon(daemon)

    # A copy of the extension, with a config.json that points it at this daemon and the stand-in page.
    extension = Path.join(dir, "extension")
    File.cp_r!(@extension, extension)
    File.write!(Path.join(extension, "config.json"), JSON.encode!(%{daemon: "http://127.0.0.1:#{daemon}", claude: "#{site}/code/"}))
    # The daemon tells the extension the hash of this copy's files, as it would of the checkout's.
    Application.put_env(:clawswap, :firefox_source, extension)
    on_exit(fn -> Application.delete_env(:clawswap, :firefox_source) end)

    profile = Path.join(dir, "profile")
    marionette = free_port()
    File.mkdir_p!(profile)

    File.write!(Path.join(profile, "user.js"), """
    user_pref("browser.shell.checkDefaultBrowser", false);
    user_pref("datareporting.policy.dataSubmissionEnabled", false);
    user_pref("browser.aboutwelcome.enabled", false);
    user_pref("marionette.port", #{marionette});
    """)

    port = free_port()
    firefox = System.get_env("CLAWSWAP_FIREFOX") || System.find_executable("firefox") || flunk("No Firefox: put it on the PATH or set CLAWSWAP_FIREFOX")
    args = ["--headless", "--remote-debugging-port", "#{port}", "--profile", profile, "--no-remote", "--marionette", "about:blank"]
    firefox_port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", ~s(exec "$0" "$@" >/dev/null 2>&1), firefox | args]])
    {:os_pid, os_pid} = Port.info(firefox_port, :os_pid)

    on_exit(fn ->
      System.cmd("kill", ["#{os_pid}"])
      File.rm_rf(dir)
    end)

    # A new profile's first start is slow on a CI runner.
    eventually(fn -> match?({:ok, s} when is_port(s), :gen_tcp.connect(~c"127.0.0.1", port, [])) end, 600)
    # A temporary add-on, as about:debugging loads one: through Marionette, as BiDi's webExtension.install
    # only came in Firefox 138.
    eventually(fn -> match?({:ok, s} when is_port(s), :gen_tcp.connect(~c"127.0.0.1", marionette, [])) end, 600)
    assert {:ok, %{"value" => @id}} = Clawswap.Test.Marionette.install_temporary(marionette, extension)
    bidi = Bidi.connect(port)

    # The app first, then Claude Code: Claude's is the tab used last.
    _app = tab(bidi, "#{site}/app.html")
    claude = tab(bidi, "#{site}/code/session_abc123.html")
    ready = fn -> match?(%{claude: %{"url" => _}, app: %{"title" => "The app"}}, ClaudeWeb.status(ClaudeWeb, views: [])) end

    unless Enum.any?(1..300, fn _ -> ready.() || (Process.sleep(100) && false) end) do
      {:ok, tree} = Bidi.call(bidi, "browsingContext.getTree", %{})
      {version, _} = System.cmd(firefox, ["--version"], stderr_to_stdout: true)

      flunk(
        "#{String.trim(version)}: the extension never reported both tabs. Status: #{inspect(ClaudeWeb.status(ClaudeWeb, views: []))}; tabs: #{inspect(tree)}"
      )
    end

    %{bidi: bidi, claude: claude, extension: extension, daemon: daemon}
  end

  test "the keys press Claude's mic, clear and send buttons, and type a words key's words", %{bidi: bidi, claude: claude} do
    page = fn js ->
      {:ok, value} = Bidi.evaluate(bidi, claude, js)
      value
    end

    assert {:ok, %{"listening" => true}} = ClaudeWeb.voice()
    eventually(fn -> ClaudeWeb.status(ClaudeWeb, views: []).listening end)
    assert {:ok, %{"listening" => false}} = ClaudeWeb.voice()
    eventually(fn -> page.("document.getElementById('prompt').innerText.trim()") == "hello there" end)

    assert {:ok, %{"cleared" => true}} = ClaudeWeb.clear()
    assert page.("document.getElementById('prompt').innerText.trim()") == ""

    page.("document.getElementById('prompt').textContent = 'look at this'")
    assert {:ok, %{"typed" => "screenshot"}} = ClaudeWeb.type("screenshot")
    # Firefox types the space before it as a no-break space in a plain contenteditable.
    assert page.("document.getElementById('prompt').innerText.trim().replace(/\\u00a0/g, ' ')") == "look at this screenshot"

    assert {:ok, %{"sent" => true}} = ClaudeWeb.submit()
    assert page.("window.sent.map((t) => t.replace(/\\u00a0/g, ' '))") == ["look at this screenshot"]

    assert {:ok, %{"typed" => "merge"}} = ClaudeWeb.type("merge")
    assert page.("document.getElementById('prompt').innerText.replace(/\\u00a0/g, ' ').trim()") == "merge"

    # A words key set to send straight away: typed after what's there, and sent.
    assert {:ok, %{"typed" => "it", "sent" => true}} = ClaudeWeb.type_and_send("it")
    assert page.("window.sent.map((t) => t.replace(/\\u00a0/g, ' '))") == ["look at this screenshot", "merge it"]
    assert page.("document.getElementById('prompt').innerText.trim()") == ""

    # Words of several lines keep their line breaks, typed as line breaks into a plain contenteditable…
    assert {:ok, %{"typed" => "first line\nsecond"}} = ClaudeWeb.type("first line\nsecond")
    assert page.("document.getElementById('prompt').innerText.trim()") == "first line\nsecond"
    assert {:ok, %{"cleared" => true}} = ClaudeWeb.clear()

    # …and with Shift+Enter between the lines, as you would, in a prompt that takes the key itself
    # (Claude's, ProseMirror): sent as one message.
    page.("""
    window.newLines = 0;
    document.getElementById('prompt').addEventListener('keydown', (e) => {
      if (e.key !== 'Enter' || !e.shiftKey) return;
      e.preventDefault();
      window.newLines++;
      document.execCommand('insertParagraph');
    });
    """)

    assert {:ok, %{"sent" => true}} = ClaudeWeb.type_and_send("one\r\ntwo\nthree")
    assert page.("window.newLines") == 2
    assert page.("window.sent.at(-1)") == "one\ntwo\nthree"
    assert page.("window.merged") == nil
    refute page.("window.stoppedResponse")

    assert {:ok, %{"focused" => true}} = ClaudeWeb.focus()
    assert page.("document.activeElement.id") == "prompt"

    # The Orchestrator key reaches the page too: this one isn't a project's.
    assert {:error, "This Claude Code tab isn't in a project" <> _} = ClaudeWeb.orchestrator()

    assert {:ok, %{"thread" => "Last thread"}} = ClaudeWeb.next_thread()

    eventually(
      fn ->
        url = get_in(ClaudeWeb.status(ClaudeWeb, views: []), [:claude, "url"]) || ""
        String.ends_with?(url, "/session_last99.html")
      end,
      100
    )

    assert {:ok, %{"thread" => "This thread"}} = ClaudeWeb.previous_thread()
  end

  test "a copy loaded from the checkout reloads itself when the daemon restarts with changed files", c do
    assert {:ok, %{"typed" => "screenshot"}} = ClaudeWeb.type("screenshot")

    # An update to the checkout, then the daemon's restart (as clawswap self-update does).
    background = Path.join(c.extension, "background.js")
    File.write!(background, String.replace(File.read!(background), "[words, command.send === true]", ~s(["reloaded"])))
    stop_supervised!(:daemon)
    start_daemon(c.daemon)

    eventually(fn -> match?({:ok, %{"typed" => "reloaded"}}, ClaudeWeb.type("screenshot")) end, 100)
  end

  # As the real daemon does, it drops the extension's open stream when it stops: Bandit would wait 15 s for it.
  defp start_daemon(port) do
    options = [plug: ClawswapWeb.Api, ip: {127, 0, 0, 1}, port: port, startup_log: false, thousand_island_options: [shutdown_timeout: 500]]
    start_supervised!({Bandit, options}, id: :daemon)
  end

  # Opens a tab at `url`, waits for it to load, and returns its browsing context.
  defp tab(bidi, url) do
    {:ok, %{"context" => context}} = Bidi.call(bidi, "browsingContext.create", %{type: "tab"})
    {:ok, _} = Bidi.call(bidi, "browsingContext.navigate", %{context: context, url: url, wait: "complete"})
    {:ok, _} = Bidi.call(bidi, "browsingContext.activate", %{context: context})
    context
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("Never happened")

      true ->
        Process.sleep(100)
        eventually(check, tries - 1)
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end

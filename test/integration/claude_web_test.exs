defmodule Clawswap.ClaudeWebPageTest do
  # The Firefox extension's page code (firefox/clawswap/page.js) in a real browser, against a page that
  # stands in for Claude Code: a prompt, a mic button that writes what it "heard" a moment after it's
  # stopped, Send, Stop response and Merge buttons, and a file input. Chromium, as Firefox can't be
  # installed in CI's box; page.js uses only the web platform, apart from the extension's messages.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Clawswap.Test.Cdp

  @page_js Path.expand("../../firefox/clawswap/page.js", __DIR__)

  @claude """
  <!doctype html><html><body>
  <div id="prompt" contenteditable="true" style="min-height:40px"></div>
  <button id="mic" aria-label="Start dictation">🎤</button>
  <button id="stop-response" aria-label="Stop response" onclick="window.stoppedResponse = true">■</button>
  <button id="send" aria-label="Send message">↑</button>
  <button id="merge">Merge pull request</button>
  <input type="file" id="files" multiple style="display:none">
  <script>
    window.sent = [];
    window.files = [];
    const prompt = document.getElementById("prompt");
    const mic = document.getElementById("mic");
    document.getElementById("send").onclick = () => { window.sent.push(prompt.innerText.trim()); prompt.textContent = ""; };
    document.getElementById("merge").onclick = () => { window.merged = true; };
    document.getElementById("files").addEventListener("change", (e) => {
      window.files = [...e.target.files].map((f) => [f.name, f.type, f.size]);
    });
    // Claude's dictation, roughly: the button turns into a stop button, and once stopped the words come in
    // a moment later, in two goes.
    mic.onclick = () => {
      if (mic.getAttribute("aria-label") === "Start dictation") {
        mic.setAttribute("aria-label", "Stop dictation");
      } else {
        mic.setAttribute("aria-label", "Start dictation");
        setTimeout(() => { prompt.append((prompt.textContent ? " " : "") + "hello"); }, 300);
        setTimeout(() => { prompt.append(" there"); }, 600);
      }
    };
  </script>
  </body></html>
  """

  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

  setup do
    dir = Path.join(System.tmp_dir!(), "clawswap-claude-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "claude.html"), @claude)
    File.write!(Path.join(dir, "nomic.html"), "<!doctype html><div contenteditable='true'>x</div>")

    port = free_port()
    chrome = System.get_env("CLAWSWAP_CHROME") || chrome()

    args = [
      "--headless=new",
      "--no-sandbox",
      "--remote-debugging-port=#{port}",
      "--user-data-dir=#{Path.join(dir, "profile")}",
      "--no-first-run",
      "about:blank"
    ]

    # Chrome talks a lot on stderr.
    chrome_port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", ~s(exec "$0" "$@" 2>/dev/null), chrome | args]])
    {:os_pid, os_pid} = Port.info(chrome_port, :os_pid)
    address = "127.0.0.1:#{port}"

    assert Enum.any?(1..40, fn _ ->
             Process.sleep(250)
             Clawswap.Walkthrough.Browser.debugger?(address)
           end)

    on_exit(fn ->
      System.cmd("kill", ["#{os_pid}"])
      File.rm_rf(dir)
    end)

    %{address: address, dir: dir}
  end

  test "voice presses Claude's mic button, and again to stop it; what it heard comes into the prompt", c do
    tab = open(c, "claude.html")
    assert call(tab, "voice") == %{"listening" => true}
    assert js(tab, "document.getElementById('mic').getAttribute('aria-label')") == "Stop dictation"
    assert call(tab, "listening") == true
    assert call(tab, "voice") == %{"listening" => false}
    eventually(fn -> js(tab, "document.getElementById('prompt').innerText.trim()") == "hello there" end)
    refute js(tab, "window.stoppedResponse")
  end

  test "send presses Claude's Send button", c do
    tab = open(c, "claude.html")
    js(tab, "document.getElementById('prompt').textContent = 'some words'")
    assert call(tab, "send") == %{"sent" => true}
    assert js(tab, "window.sent") == ["some words"]
    refute js(tab, "window.stoppedResponse")
  end

  test "clear empties the prompt", c do
    tab = open(c, "claude.html")
    js(tab, "document.getElementById('prompt').textContent = 'some words'")
    assert call(tab, "clear") == %{"cleared" => true}
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == ""
  end

  test "attach gives the page's file input a screenshot", c do
    tab = open(c, "claude.html")
    assert call(tab, "attach", ["data:image/png;base64,#{@png}", "screenshot.png"]) == %{"attached" => "file"}
    assert [["screenshot.png", "image/png", size]] = js(tab, "window.files")
    assert size > 0
  end

  test "click_merge presses the page's Merge button", c do
    tab = open(c, "claude.html")
    assert call(tab, "click_merge") == %{"clicked" => "Merge pull request"}
    assert js(tab, "window.merged") == true
  end

  test "says when the page has no mic or Merge button", c do
    tab = open(c, "nomic.html")
    assert {:error, "Error: No mic button in the Claude Code tab" <> _} = try_call(tab, "voice")
    assert {:error, "Error: No PR found" <> _} = try_call(tab, "click_merge")
    assert {:error, "Error: No Send button" <> _} = try_call(tab, "send")
  end

  # Runs page.js's function `op` in the tab, as the extension's message does.
  defp try_call(tab, op, args \\ []) do
    Cdp.with_tab(tab, fn socket ->
      {:ok, _} = Cdp.evaluate(socket, File.read!(@page_js))
      Cdp.evaluate(socket, "window.clawswapPage[#{JSON.encode!(op)}](...#{JSON.encode!(args)})", await: true)
    end)
  end

  defp call(tab, op, args \\ []) do
    {:ok, value} = try_call(tab, op, args)
    value
  end

  defp js(tab, expression) do
    {:ok, value} = Cdp.with_tab(tab, &Cdp.evaluate(&1, expression))
    value
  end

  defp open(c, file) do
    url = "file://#{c.dir}/#{file}"
    {:ok, {{_, 200, _}, _, _}} = :httpc.request(:put, {~c"http://#{c.address}/json/new?#{url}", [], ~c"text/plain", ""}, [], [])
    eventually(fn -> Enum.find(Cdp.targets(c.address), &(&1["url"] == url)) end)
    tab = Enum.find(Cdp.targets(c.address), &(&1["url"] == url))
    eventually(fn -> js(tab, "document.readyState") == "complete" end)
    tab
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

  defp chrome do
    Application.ensure_all_started(:wallaby)
    {:ok, chrome} = Wallaby.Chrome.find_chrome_executable()
    chrome
  end
end

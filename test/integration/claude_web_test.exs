defmodule Clawswap.ClaudeWebTest do
  # The Claude Code keys against a real Chrome: a page that stands in for Claude Code (a prompt box, a file
  # input, a Merge button, a speech recognizer that hears a fixed phrase) and one for the app.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Clawswap.ClaudeWeb

  @claude """
  <!doctype html><html><body>
  <div id="prompt" contenteditable="true" style="min-height:40px"></div>
  <input type="file" id="files" multiple>
  <button id="merge" onclick="window.merged = true">Merge pull request</button>
  <script>
    window.sent = [];
    window.files = [];
    document.getElementById("prompt").addEventListener("keydown", (e) => {
      if (e.key === "Enter") { e.preventDefault(); window.sent.push(e.target.textContent); e.target.textContent = ""; }
    });
    document.getElementById("files").addEventListener("change", (e) => {
      window.files = [...e.target.files].map((f) => [f.name, f.type, f.size]);
    });
    // Hears "hello there" a moment after it starts, and "and goodbye" as it stops.
    window.SpeechRecognition = window.webkitSpeechRecognition = class {
      start() {
        setTimeout(() => this.onstart && this.onstart(), 10);
        this.timer = setTimeout(() => this.hear("hello there"), 100);
      }
      stop() {
        setTimeout(() => { this.hear("and goodbye"); this.onend && this.onend(); }, 50);
      }
      hear(text) {
        const result = [{ transcript: text }];
        result.isFinal = true;
        this.onresult && this.onresult({ resultIndex: 0, results: [result] });
      }
    };
  </script>
  </body></html>
  """

  @app "<!doctype html><title>The app</title><body style='background:#c33'><h1>The app</h1></body>"

  setup do
    dir = Path.join(System.tmp_dir!(), "clawswap-claude-web-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "code"))
    File.write!(Path.join(dir, "code/session_abc123.html"), @claude)
    File.write!(Path.join(dir, "app.html"), @app)

    port = free_port()
    chrome = System.get_env("CLAWSWAP_CHROME") || chrome()

    args = [
      "--headless=new",
      "--no-sandbox",
      "--remote-debugging-port=#{port}",
      "--user-data-dir=#{Path.join(dir, "profile")}",
      "--no-first-run",
      "--allow-file-access-from-files",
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

    System.put_env("CLAWSWAP_CHROME_DEBUGGER", address)
    System.put_env("CLAWSWAP_CLAUDE_URL", "file://#{dir}/code")

    on_exit(fn ->
      System.delete_env("CLAWSWAP_CHROME_DEBUGGER")
      System.delete_env("CLAWSWAP_CLAUDE_URL")
      System.cmd("kill", ["#{os_pid}"])
      File.rm_rf(dir)
    end)

    # The app first, then Claude Code: Claude's is the tab used last.
    open(address, "file://#{dir}/app.html")
    open(address, "file://#{dir}/code/session_abc123.html")
    %{dir: dir}
  end

  test "talks into the prompt and sends it" do
    assert {:ok, %{listening: true}} = ClaudeWeb.voice()
    eventually(fn -> page("document.getElementById('prompt').textContent") == "hello there" end)
    assert %{listening: true, claude: %{}} = ClaudeWeb.status()
    assert {:ok, %{sent: true}} = ClaudeWeb.submit()
    assert page("window.sent") == ["hello there and goodbye"]
    assert %{listening: false} = ClaudeWeb.status()
  end

  test "voice pressed again stops listening, keeping what it heard" do
    {:ok, _} = ClaudeWeb.voice()
    eventually(fn -> page("document.getElementById('prompt').textContent") == "hello there" end)
    assert {:ok, %{listening: false}} = ClaudeWeb.voice()
    eventually(fn -> page("document.getElementById('prompt').textContent") == "hello there and goodbye" end)
  end

  test "attaches a screenshot of the app's tab" do
    assert {:ok, %{path: path, title: "The app"}} = ClaudeWeb.screenshot()
    assert <<0x89, "PNG", _::binary>> = File.read!(path)
    assert [[name, "image/png", size]] = page("window.files")
    assert name == Path.basename(path) and size > 1000
  end

  test "merge clicks the page's Merge button when no project lists the session's PR" do
    assert {:ok, %{clicked: "Merge pull request"}} = ClaudeWeb.merge(views: [])
    assert page("window.merged") == true
  end

  test "merge merges the PR whose link names the tab's session" do
    project = %{id: "demo", root: "/nowhere"}
    view = %{branches: [%{branch: "claude/x", pr: %{number: 7, title: "X", claude: "https://claude.ai/code/session_abc123"}}]}
    me = self()

    request = fn :put, url, _headers, body ->
      send(me, {:put, url, JSON.decode!(body)})
      {:ok, 200, [], ~s({"merged": true})}
    end

    assert {:ok, %{merged: 7, method: "squash"}} = ClaudeWeb.merge(views: [{project, view}], request: request, token: "t", repo: "me/demo")
    assert_received {:put, "https://api.github.com/repos/me/demo/pulls/7/merge", %{"merge_method" => "squash"}}
    refute page("window.merged")
  end

  defp page(expression) do
    {:ok, targets} = ClaudeWeb.targets()
    tab = ClaudeWeb.claude_tab(targets)
    {:ok, value} = ClaudeWeb.with_tab(tab, &ClaudeWeb.evaluate(&1, expression))
    value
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

  # Opens a tab and waits for its page to load.
  defp open(address, url) do
    {:ok, {{_, 200, _}, _, _}} = :httpc.request(:put, {~c"http://#{address}/json/new?#{url}", [], ~c"text/plain", ""}, [], [])

    eventually(fn ->
      with {:ok, targets} <- ClaudeWeb.targets(),
           tab when tab != nil <- Enum.find(targets, &(&1["url"] == url)),
           {:ok, "complete"} <- ClaudeWeb.with_tab(tab, &ClaudeWeb.evaluate(&1, "document.readyState")) do
        true
      else
        _ -> false
      end
    end)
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

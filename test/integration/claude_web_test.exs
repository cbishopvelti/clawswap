defmodule Clawswap.ClaudeWebPageTest do
  # The Firefox extension's page code (firefox/clawswap/page.js) on its own, against a page that stands in
  # for Claude Code (Clawswap.Test.ClaudeStandIn), in Chromium: each function and its errors, one at a time.
  # firefox_extension_test.exs runs the whole extension in Firefox.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Clawswap.Test.Cdp

  @page_js Path.expand("../../firefox/clawswap/page.js", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "clawswap-claude-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.mkdir_p!(Path.join(dir, "code"))
    for {name, html} <- Clawswap.Test.ClaudeStandIn.pages(), do: File.write!(Path.join([dir, "code", name]), html)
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
    tab = open(c, "code/session_abc123.html")
    assert call(tab, "voice") == %{"listening" => true}
    assert js(tab, "document.getElementById('mic').getAttribute('aria-label')") == "Stop dictation"
    assert call(tab, "listening") == true
    assert call(tab, "voice") == %{"listening" => false}
    eventually(fn -> js(tab, "document.getElementById('prompt').innerText.trim()") == "hello there" end)
    refute js(tab, "window.stoppedResponse")
  end

  test "the keys act on the prompt box last focused, and press its own mic and Send", c do
    tab = open(c, "code/session_abc123.html")
    js(tab, "document.getElementById('chat-prompt').focus()")
    assert call(tab, "voice") == %{"listening" => true}
    assert js(tab, "document.getElementById('chat-mic').getAttribute('aria-label')") == "Stop dictation"
    assert js(tab, "document.getElementById('mic').getAttribute('aria-label')") == "Start dictation"

    # Still that box after the focus has gone elsewhere (as when the window loses it).
    js(tab, "document.activeElement.blur()")
    assert call(tab, "voice") == %{"listening" => false}
    assert call(tab, "send") == %{"sent" => true}
    assert js(tab, "window.chatSent") == true
    assert js(tab, "window.sent") == []

    js(tab, "document.getElementById('prompt').focus()")
    assert call(tab, "voice") == %{"listening" => true}
    assert js(tab, "document.getElementById('mic').getAttribute('aria-label')") == "Stop dictation"
  end

  test "send presses Claude's Send button", c do
    tab = open(c, "code/session_abc123.html")
    js(tab, "document.getElementById('prompt').textContent = 'some words'")
    assert call(tab, "send") == %{"sent" => true}
    assert js(tab, "window.sent") == ["some words"]
    refute js(tab, "window.stoppedResponse")
  end

  test "clear empties the prompt", c do
    tab = open(c, "code/session_abc123.html")
    js(tab, "document.getElementById('prompt').textContent = 'some words'")
    assert call(tab, "clear") == %{"cleared" => true}
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == ""
  end

  test "clear with the mic on waits for its words, but not long when it heard nothing", c do
    tab = open(c, "code/session_abc123.html")
    js(tab, "document.getElementById('prompt').focus()")
    assert call(tab, "voice") == %{"listening" => true}
    assert call(tab, "clear") == %{"cleared" => true}
    refute js(tab, "document.getElementById('mic').getAttribute('aria-label')") == "Stop dictation"
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == ""

    # The project chat's mic here writes nothing once stopped.
    js(tab, "document.getElementById('chat-prompt').focus()")
    assert call(tab, "voice") == %{"listening" => true}
    {time, answer} = :timer.tc(fn -> call(tab, "clear") end)
    assert answer == %{"cleared" => true}
    assert js(tab, "document.getElementById('chat-mic').getAttribute('aria-label')") == "Start dictation"
    assert time < 6_000_000
  end

  test "type puts words at the end of the prompt, after a space if it has text", c do
    tab = open(c, "code/session_abc123.html")
    assert call(tab, "type", ["screenshot"]) == %{"typed" => "screenshot"}
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == "screenshot"
    js(tab, "document.getElementById('prompt').textContent = 'look at this'")
    call(tab, "type", ["screenshot"])
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == "look at this screenshot"
  end

  test "type with send presses Send once the words are in and the button is ready", c do
    tab = open(c, "code/session_abc123.html")
    js(tab, "document.getElementById('prompt').textContent = 'please'")
    # Claude's Send button is off for a moment after the prompt changes.
    js(tab, "const b = document.getElementById('send'); b.disabled = true; setTimeout(() => (b.disabled = false), 300)")
    assert call(tab, "type", ["merge", true]) == %{"typed" => "merge", "sent" => true}
    assert js(tab, "window.sent") == ["please merge"]
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == ""

    # Without the flag it only types.
    assert call(tab, "type", ["merge", false]) == %{"typed" => "merge"}
    assert js(tab, "window.sent") == ["please merge"]

    # With no Send button, it says so (the words stay typed).
    js(tab, "document.getElementById('send').remove(); document.getElementById('chat-send').remove()")
    assert {:error, "Error: Typed the words, but there's no Send button" <> _} = try_call(tab, "type", ["now", true])
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == "merge now"
  end

  test "focus puts the cursor in the prompt", c do
    tab = open(c, "code/session_abc123.html")
    assert call(tab, "focus") == %{"focused" => true}
    assert js(tab, "document.activeElement.id") == "prompt"
  end

  test "thread opens the next or previous thread in Claude's list, and says when there's none", c do
    tab = open(c, "code/session_abc123.html")
    assert call(tab, "thread", [1]) == %{"thread" => "Last thread"}
    eventually(fn -> Enum.any?(Cdp.targets(c.address), &String.ends_with?(&1["url"], "/session_last99.html")) end)
    last = Enum.find(Cdp.targets(c.address), &String.ends_with?(&1["url"], "/session_last99.html"))
    eventually(fn -> js(last, "document.readyState") == "complete" end)
    assert {:error, "Error: This is the last thread" <> _} = try_call(last, "thread", [1])
    assert call(last, "thread", [-1]) == %{"thread" => "This thread"}
  end

  test "in a project, thread walks the Threads panel's list in the order it shows", c do
    File.mkdir_p!(Path.join(c.dir, "code/project"))

    # As claude.ai's project page is built: a side menu of links; the orchestrator's chat with a line for
    # each thread it started (oldest first); and the side panel, which shows either the open thread (with a
    # "Back to Threads" button) or the Threads list: rows under Working and Resolved, in an order of its own.
    line = fn id, name ->
      ~s(<div data-testid="project-thread-line" data-thread-root="#{id}"><span role="button" tabindex="0" onclick="location.search='?thread=#{id}'">#{name}</span></div>)
    end

    row = fn id, name ->
      ~s(<div data-testid="overview-thread-row" data-home-card="#{id}"><a href="?thread=#{id}" aria-hidden="true"></a><a data-home-title="true" href="?thread=#{id}">#{name}</a><a href="?thread=#{id}" data-home-status-line>status</a></div>)
    end

    page = """
    <!doctype html>
    <nav aria-label="Sidebar"><a href="chan_other.html">Another project</a><a href="../session_first1.html">A session</a></nav>
    <div data-chat-of="chan_p1" role="feed">
      #{line.("cmsg_1", "Thread one")}
      #{line.("cmsg_2", "Thread two")}
      #{line.("cmsg_3", "Thread three")}
    </div>
    <div role="region" data-pane-root>
      <div role="tabpanel" aria-label="Threads">
        <div id="open-thread" hidden><button aria-label="Back to Threads" onclick="showList()">‹</button>the open thread</div>
        <div id="list" role="group" data-overview-tab="threads" hidden>
          <h4><button>Working 1</button></h4>#{row.("cmsg_3", "Thread three")}
          <h4><button>Resolved 2</button></h4>#{row.("cmsg_1", "Thread one")}#{row.("cmsg_2", "Thread two")}
        </div>
      </div>
    </div>
    <script>
      function showList() { document.getElementById("open-thread").hidden = true; document.getElementById("list").hidden = false; }
      if (new URLSearchParams(location.search).get("thread")) document.getElementById("open-thread").hidden = false;
      else showList();
    </script>
    """

    File.write!(Path.join(c.dir, "code/project/chan_p1.html"), page)
    at = fn tab, search -> eventually(fn -> js(tab, "location.search") == search and js(tab, "document.readyState") == "complete" end) end

    # Thread three is first in the panel (Working), then one and two (Resolved).
    tab = open(c, "code/project/chan_p1.html?thread=cmsg_3")
    assert call(tab, "thread", [1]) == %{"thread" => "Thread one"}
    at.(tab, "?thread=cmsg_1")
    assert call(tab, "thread", [1]) == %{"thread" => "Thread two"}
    at.(tab, "?thread=cmsg_2")

    # At the end it says so, and leaves the thread open rather than the list.
    assert {:error, "Error: This is the last thread" <> _} = try_call(tab, "thread", [1])
    at.(tab, "?thread=cmsg_2")

    assert call(tab, "thread", [-1]) == %{"thread" => "Thread one"}
    at.(tab, "?thread=cmsg_1")
    assert call(tab, "thread", [-1]) == %{"thread" => "Thread three"}
    at.(tab, "?thread=cmsg_3")

    # The list showing, no thread open: Next opens its first row.
    js(tab, "location.search = ''")
    at.(tab, "")
    assert call(tab, "thread", [1]) == %{"thread" => "Thread three"}
  end

  test "in a project without the panel's list, thread walks the orchestrator's thread lines", c do
    File.mkdir_p!(Path.join(c.dir, "code/project"))

    line = fn id, name ->
      ~s(<div data-testid="project-thread-line" data-thread-root="#{id}"><span role="button" tabindex="0" onclick="location.search='?thread=#{id}'">#{name}</span></div>)
    end

    page = """
    <!doctype html>
    <nav aria-label="Sidebar"><a href="../session_first1.html">A session</a></nav>
    <div data-chat-of="chan_p2" role="feed">#{line.("cmsg_1", "Thread one")}#{line.("cmsg_2", "Thread two")}</div>
    """

    File.write!(Path.join(c.dir, "code/project/chan_p2.html"), page)
    tab = open(c, "code/project/chan_p2.html?thread=cmsg_1")
    assert call(tab, "thread", [1]) == %{"thread" => "Thread two"}
    eventually(fn -> js(tab, "location.search") == "?thread=cmsg_2" end)
  end

  test "orchestrator puts the cursor in the project chat's box, and the keys then act there", c do
    File.mkdir_p!(Path.join(c.dir, "code/project"))
    File.cp!(Path.join(c.dir, "code/session_abc123.html"), Path.join(c.dir, "code/project/chan_test1.html"))
    tab = open(c, "code/project/chan_test1.html?thread=cmsg_9")
    js(tab, "document.getElementById('chat-prompt').textContent = 'so far'")
    js(tab, "document.getElementById('prompt').focus()")

    assert call(tab, "orchestrator") == %{"orchestrator" => true}
    assert js(tab, "document.activeElement.id") == "chat-prompt"
    # The cursor is at the end of what's there, and the address hasn't changed: nothing opened or closed.
    assert js(tab, "window.getSelection().getRangeAt(0).collapsed && window.getSelection().anchorOffset") == 1
    assert js(tab, "location.search") == "?thread=cmsg_9"
    assert call(tab, "type", ["more"]) == %{"typed" => "more"}
    assert js(tab, "document.getElementById('chat-prompt').innerText.replace(/\\u00a0/g, ' ').trim()") == "so far more"
    assert call(tab, "voice") == %{"listening" => true}
    assert js(tab, "document.getElementById('chat-mic').getAttribute('aria-label')") == "Stop dictation"

    # Pressed again, it goes back to the open thread's box, and then to the orchestrator's again. It goes by
    # the box the keys act on, so it's the same after the window has lost the focus.
    js(tab, "document.activeElement.blur()")
    assert call(tab, "orchestrator") == %{"orchestrator" => false}
    assert js(tab, "document.activeElement.id") == "prompt"
    assert call(tab, "type", ["here"]) == %{"typed" => "here"}
    assert js(tab, "document.getElementById('prompt').innerText.trim()") == "here"
    assert call(tab, "orchestrator") == %{"orchestrator" => true}
    assert js(tab, "document.activeElement.id") == "chat-prompt"

    # With one prompt box only, it stays there.
    js(tab, "document.getElementById('thread-composer').remove()")
    assert call(tab, "orchestrator") == %{"orchestrator" => true}
    assert call(tab, "orchestrator") == %{"orchestrator" => true}
    assert js(tab, "document.activeElement.id") == "chat-prompt"

    # Not in a project.
    assert {:error, "Error: This Claude Code tab isn't in a project" <> _} = try_call(open(c, "code/session_abc123.html"), "orchestrator")
  end

  test "threads_panel shows the project's list of threads, and pressed again goes back to the thread", c do
    # Claude's side panel, roughly: Threads and Context tabs and a button that hides it (hidden, the page's
    # header has one that shows it, and Ctrl+. toggles it). Its Threads tab shows the open thread, with a
    # "Back to Threads" button, or the list of the project's threads; opening a row opens that thread.
    page = """
    <!doctype html>
    <button id="show" aria-label="Show side panel" style="display:none">▯</button>
    <div id="pane" role="region" aria-label="A thread" data-pane-root>
      <div role="tablist" aria-label="Side panel tabs">
        <div role="tab" id="tab-threads" aria-selected="true">&#xe18c; Threads</div>
        <div role="tab" id="tab-context" aria-selected="false">Context</div>
      </div>
      <button id="hide" aria-label="Hide side panel" aria-keyshortcuts="Control+.">×</button>
      <div id="threads-view">
        <div id="open-thread"><button aria-label="Back to Threads" onclick="showList()">‹</button>the open thread</div>
        <div id="list" role="group" data-overview-tab="threads" style="display:none">
          <h4>Working 1</h4>
          <div data-testid="overview-thread-row" data-home-card="cmsg_1"><a data-home-title="true" href="#" onclick="openThread('cmsg_1'); return false">Thread one</a></div>
          <div data-testid="overview-thread-row" data-home-card="cmsg_2"><a data-home-title="true" href="#" onclick="openThread('cmsg_2'); return false">Thread two</a></div>
        </div>
      </div>
      <div id="context-view" style="display:none">context</div>
    </div>
    <script>
    const $ = (id) => document.getElementById(id);
    const set = (open) => { $("pane").style.display = open ? "" : "none"; $("show").style.display = open ? "none" : ""; };
    function showList() { $("open-thread").style.display = "none"; $("list").style.display = ""; history.replaceState(null, "", "?"); }
    function openThread(id) { $("open-thread").style.display = ""; $("list").style.display = "none"; history.replaceState(null, "", "?thread=" + id); }
    $("hide").onclick = () => set(false);
    $("show").onclick = () => set(true);
    for (const tab of document.querySelectorAll("[role=tab]"))
      tab.onclick = () => {
        document.querySelectorAll("[role=tab]").forEach((t) => t.setAttribute("aria-selected", String(t === tab)));
        $("threads-view").style.display = tab.id === "tab-threads" ? "" : "none";
        $("context-view").style.display = tab.id === "tab-threads" ? "none" : "";
      };
    document.addEventListener("keydown", (e) => e.ctrlKey && e.key === "." && set($("pane").style.display === "none"));
    </script>
    """

    File.write!(Path.join(c.dir, "panel.html"), page)
    tab = open(c, "panel.html?thread=cmsg_2")
    js(tab, "history.replaceState(null, '', '?thread=cmsg_2'); true")
    shown = "document.getElementById('pane').getClientRects().length > 0"
    list = "document.getElementById('list').getClientRects().length > 0"

    # A thread open: it goes back to the list; again, it opens that thread again.
    assert call(tab, "threads_panel") == %{"threads" => true}
    assert js(tab, list)
    assert call(tab, "threads_panel") == %{"threads" => false, "thread" => "Thread two"}
    assert js(tab, "location.search") == "?thread=cmsg_2"
    refute js(tab, list)

    # The list showing with no thread to go back to: it hides the panel; again, it shows it with the list.
    assert call(tab, "threads_panel") == %{"threads" => true}
    js(tab, "sessionStorage.clear(); true")
    assert call(tab, "threads_panel") == %{"threads" => false}
    refute js(tab, shown)
    assert call(tab, "threads_panel") == %{"threads" => true}
    assert js(tab, shown) and js(tab, list)

    # With another tab up, it picks the Threads tab; hidden with no button to show it, Ctrl+. brings it back.
    js(tab, "document.getElementById('tab-context').click(); document.getElementById('hide').click(); document.getElementById('show').remove(); true")
    assert call(tab, "threads_panel") == %{"threads" => true}
    assert js(tab, shown) and js(tab, list)
    assert js(tab, "document.getElementById('tab-threads').getAttribute('aria-selected')") == "true"

    # A page with no side panel says so.
    assert {:error, "Error: Couldn't open the side panel" <> _} = try_call(open(c, "nomic.html"), "threads_panel")
  end

  test "says when the page has no mic", c do
    tab = open(c, "nomic.html")
    assert {:error, "Error: No mic button in the Claude Code tab" <> _} = try_call(tab, "voice")
    assert {:error, "Error: No Send button" <> _} = try_call(tab, "send")
    assert {:error, "Error: No thread list" <> _} = try_call(tab, "thread", [1])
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
    # The page itself, not the blank one the tab starts on (which is "complete" too, and where a test's
    # first look found no prompt or button now and then).
    eventually(fn -> js(tab, "document.readyState === 'complete' && location.href") == url end)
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

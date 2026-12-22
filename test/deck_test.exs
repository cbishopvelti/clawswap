defmodule Clawswap.DeckTest do
  use ExUnit.Case, async: true

  alias Clawswap.{Deck, WebSocket}

  @state %{
    "current" => %{"branch" => "claude-main", "sha" => "1"},
    "dirty" => false,
    "branches" => [
      %{"branch" => "claude-main", "short" => "claude-main", "sha" => "1"},
      %{"branch" => "claude/undo-sliders-abc123", "short" => "undo-sliders-abc123", "sha" => "2", "pr" => %{"number" => 41, "title" => "Undo for sliders"}},
      %{"branch" => "claude/streamdeck-branch-switcher", "short" => "streamdeck-branch-switcher", "sha" => "3"}
    ]
  }

  defp key(settings, row, column, kind \\ :branch), do: %{settings: settings, coordinates: %{"row" => row, "column" => column}, kind: kind}

  defp start(fetch, url \\ "http://dev") do
    me = self()
    later = fn ms, message -> send(me, {:later, ms, message}) end
    start_supervised!({Deck, send: &send(me, {:sent, &1}), fetch: fetch, url: url, schedule: fn _ -> nil end, later: later})
  end

  # A press and a release before the long press timer.
  defp tap_key(deck, context) do
    Deck.handle(deck, %{"event" => "keyDown", "context" => context, "payload" => %{}})
    Deck.handle(deck, %{"event" => "keyUp", "context" => context, "payload" => %{}})
  end

  defp appear(deck, context, settings, row, column, action \\ "dev.clawswap.branch") do
    Deck.handle(deck, %{
      "event" => "willAppear",
      "action" => action,
      "context" => context,
      "payload" => %{"settings" => settings, "coordinates" => %{"row" => row, "column" => column}}
    })
  end

  # The last image sent for a key, decoded.
  defp image(context, last \\ nil) do
    receive do
      {:sent, %{event: "setImage", context: ^context, payload: %{image: image}}} -> image(context, URI.decode(image))
    after
      0 -> last
    end
  end

  test "keys on next branch take the list in deck order; named keys show their branch" do
    instances = %{
      "b" => key(%{}, 0, 1),
      "a" => key(%{}, 0, 0),
      "pinned" => key(%{"branch" => "claude/streamdeck-branch-switcher"}, 0, 2),
      "c" => key(%{}, 1, 0)
    }

    shown = Deck.assign(instances, @state["branches"])
    assert shown["a"]["branch"] == "claude-main"
    assert shown["b"]["branch"] == "claude/undo-sliders-abc123"
    assert shown["c"]["branch"] == "claude/streamdeck-branch-switcher"
    assert shown["pinned"]["branch"] == "claude/streamdeck-branch-switcher"
  end

  test "a key says what its branch is doing" do
    [main, undo, switcher] = @state["branches"]
    assert Deck.key_look(@state, main).status == "Current"
    # A key is named by its branch, with a PR or without, as the page's rows are.
    assert Deck.key_look(@state, undo) == %{title: "undo-sliders-abc123", number: 41, mark: "●", mark_colour: "#3fb950", background: "#1d2e25"}
    assert Deck.key_look(@state, switcher).title == "streamdeck-branch-switcher"
    assert Deck.key_look(@state, %{"branch" => "feature/x", "sha" => "9"}).title == "feature/x"
    switching = Map.put(@state, "switch", %{"target" => "claude/undo-sliders-abc123", "phase" => "running", "step" => "npm install"})
    assert Deck.key_look(switching, undo).status == "npm install"
    assert Deck.key_look(Map.put(@state, "current", %{"branch" => "claude-main", "sha" => "0"}), main).status == "New commits"
  end

  test "a key marks its merge status, as the page does" do
    state = Map.put(@state, "base", "claude-main")
    [main, undo, switcher] = state["branches"]
    assert Deck.key_look(state, main).mark == "⎇"
    assert Deck.key_look(state, undo).mark == "●"
    assert Deck.key_look(state, put_in(undo, ["pr", "draft"], true)).mark == "◌"
    assert Deck.key_look(state, switcher).mark == "○"
    assert %{mark: "✓", mark_colour: "#a371f7"} = Deck.key_look(state, Map.put(switcher, "merged", true))
    assert state |> Deck.key_look(undo) |> Deck.branch_image() |> URI.decode() =~ ~s(fill="#3fb950">●</text>)
    # The checkout's branch is outlined.
    assert Deck.key_look(state, main).current
    refute Deck.key_look(state, undo)[:current]
    assert state |> Deck.key_look(main) |> Deck.branch_image() |> URI.decode() =~ ~s(stroke="#3fb950")
  end

  test "wraps titles into a few short lines" do
    assert Deck.wrap("Undo for sliders and macros too", 11, 3) == ["Undo for", "sliders and", "macros too"]
    assert Deck.wrap("streamdeck-branch-switcher", 11, 3) == ["streamdeck-", "branch-", "switcher"]
    assert "a b c d e f g h i j k l m n o p q r s t u v w x y z" |> Deck.wrap(5, 2) |> Enum.at(1) |> String.ends_with?("…")
    # A words key's words of several lines break where they do, blank lines left out.
    assert Deck.wrap("merge\n\nthen tidy up\r\nthanks", 11, 4) == ["merge", "then tidy", "up", "thanks"]
  end

  test "a long branch name shows whole, in smaller type" do
    texts = fn look ->
      svg = look |> Deck.branch_image() |> URI.decode()
      {Regex.scan(~r{font-size="(\d+)" font-weight="600"[^>]*>([^<]*)<}, svg, capture: :all_but_first), svg}
    end

    {lines, _} = texts.(%{title: "feat/address-labels", number: 66})
    assert lines == [["18", "feat/"], ["18", "address-"], ["18", "labels"]]
    {lines, svg} = texts.(%{title: "fix/streamdeck-branch-names", number: 90})
    assert lines == [["15", "fix/"], ["15", "streamdeck-"], ["15", "branch-names"]]
    refute svg =~ "…"
    {lines, _} = texts.(%{title: "fix/geocoder-key-per-account", number: 118})
    assert Enum.map(lines, &List.last/1) == ["fix/geocoder-", "key-per-", "account"]
  end

  test "draws keys from the watcher and posts presses to it" do
    me = self()

    deck =
      start(fn method, url, body ->
        send(me, {:request, method, url, body})
        {:ok, 200, @state}
      end)

    appear(deck, "a", %{}, 0, 0)
    Deck.poll(deck)
    assert image("a") =~ "claude-main"
    Deck.handle(deck, %{"event" => "keyDown", "context" => "a", "payload" => %{}})
    # It switches when the key is let go, not before.
    refute_received {:request, :post, _, _}
    Deck.handle(deck, %{"event" => "keyUp", "context" => "a", "payload" => %{}})
    assert_receive {:request, :post, "http://dev/switch", %{branch: "claude-main"}}
  end

  test "holding a key opens its branch's Claude Code thread instead of switching" do
    me = self()

    deck =
      start(fn
        :post, "http://dev/claude", body ->
          send(me, {:request, :post, "claude", body})
          {:ok, 200, %{"url" => "https://claude.ai/code/x"}}

        method, url, body ->
          send(me, {:request, method, url, body})
          {:ok, 200, @state}
      end)

    appear(deck, "a", %{}, 0, 0)
    appear(deck, "b", %{}, 0, 1)
    appear(deck, "p", %{}, 0, 2, "dev.clawswap.pull")
    Deck.poll(deck)

    hold = fn context ->
      Deck.handle(deck, %{"event" => "keyDown", "context" => context, "payload" => %{}})
      assert_received {:later, 500, {:held, ^context, _} = held}
      send(deck, held)
      Deck.handle(deck, %{"event" => "keyUp", "context" => context, "payload" => %{}})
    end

    hold.("b")
    assert_receive {:request, :post, "claude", %{branch: "claude/undo-sliders-abc123"}}
    assert_receive {:sent, %{event: "showOk", context: "b"}}
    refute_received {:request, :post, "http://dev/switch", _}
    # On a pull key, the checkout's branch.
    hold.("p")
    assert_receive {:request, :post, "claude", %{branch: nil}}
    # A timer from an earlier press that was let go does nothing.
    Deck.handle(deck, %{"event" => "keyDown", "context" => "a", "payload" => %{}})
    assert_received {:later, 500, stale}
    Deck.handle(deck, %{"event" => "keyUp", "context" => "a", "payload" => %{}})
    send(deck, stale)
    Deck.poll(deck)
    refute_received {:request, :post, "claude", _}
  end

  test "keys on different watchers get their own lists" do
    other = %{
      "current" => %{"branch" => "main", "sha" => "7"},
      "branches" => [%{"branch" => "main", "short" => "main", "sha" => "7"}, %{"branch" => "fix", "short" => "fix", "sha" => "8"}]
    }

    me = self()

    deck =
      start(fn method, url, body ->
        send(me, {:request, method, url, body})
        {:ok, 200, if(String.starts_with?(url, "http://shop"), do: other, else: @state)}
      end)

    appear(deck, "a", %{}, 0, 0)
    appear(deck, "s1", %{"url" => "http://shop/"}, 0, 1)
    appear(deck, "s2", %{"url" => "http://shop"}, 0, 2)
    Deck.poll(deck)
    assert image("a") =~ "claude-main"
    assert image("s1") =~ ">main<"
    assert image("s2") =~ ">fix<"
    tap_key(deck, "s2")
    assert_receive {:request, :post, "http://shop/switch", %{branch: "fix"}}
  end

  test "keys pinned to a project use its paths; the others, and the project key, follow the selected one" do
    shop = Map.merge(@state, %{"project" => "shop"})
    me = self()

    deck =
      start(fn method, url, body ->
        send(me, {:request, method, url, body})
        {:ok, 200, shop}
      end)

    appear(deck, "follow", %{}, 0, 0)
    appear(deck, "pinned", %{"project" => "blog"}, 0, 1)
    appear(deck, "next", %{"project" => "ignored"}, 0, 2, "dev.clawswap.project")
    Deck.poll(deck)
    assert_received {:request, :get, "http://dev/state", nil}
    assert_received {:request, :get, "http://dev/p/blog/state", nil}
    next = image("next")
    assert next =~ "shop" and next =~ "Next project"

    tap_key(deck, "pinned")
    assert_receive {:request, :post, "http://dev/p/blog/switch", %{branch: "claude-main"}}
    tap_key(deck, "next")
    assert_receive {:request, :post, "http://dev/select", %{next: true}}
  end

  test "a key's settings page gets the daemon's projects for its Project menu" do
    projects = %{"projects" => [%{"id" => "shop", "name" => "shop", "root" => "/x", "port" => 1}], "selected" => "shop"}
    deck = start(fn :get, "http://dev/projects", nil -> {:ok, 200, projects} end)

    appear(deck, "pinned", %{"project" => "blog"}, 0, 0)
    Deck.handle(deck, %{"event" => "propertyInspectorDidAppear", "action" => "dev.clawswap.branch", "context" => "pinned"})
    assert_received {:sent, %{event: "sendToPropertyInspector", context: "pinned", payload: %{projects: [%{"id" => "shop", "name" => "shop"}]}}}
  end

  test "says when the watcher isn't running" do
    deck = start(fn _, _, _ -> {:error, :econnrefused} end)
    appear(deck, "a", %{}, 0, 0)
    Deck.poll(deck)
    assert image("a") =~ "Not running"
  end

  test "a pull key shows the checkout's branch and what GitHub has for it, and posts /pull" do
    up = Map.put(@state, "upstream", %{"sha" => "1", "behind" => 0})
    assert Deck.pull_look(up) == %{title: "Pull claude-main", status: "Up to date"}
    assert Deck.pull_look(%{up | "current" => %{"branch" => "claude/undo-sliders-abc123"}}).title == "Pull undo-sliders-abc123"
    assert Deck.pull_look(Map.put(@state, "upstream", %{"sha" => "9", "behind" => 3})).status == "3 new commits"
    assert Deck.pull_look(Map.put(@state, "upstream", nil)).status == "Not on GitHub"

    pulling =
      Map.merge(@state, %{
        "upstream" => %{"sha" => "9", "behind" => 1},
        "switch" => %{"target" => "claude-main", "pull" => true, "phase" => "running", "step" => "mix deps.get"}
      })

    assert Deck.pull_look(pulling).status == "mix deps.get"

    me = self()
    done = Map.put(up, "switch", %{"target" => "claude-main", "pull" => true, "phase" => "done", "notes" => ["Already up to date"]})

    deck =
      start(fn method, url, body ->
        send(me, {:request, method, url, body})
        {:ok, 200, done}
      end)

    # A pull key doesn't take a branch from the list, so the branch key next to it still shows the first one.
    appear(deck, "p", %{}, 0, 0, "dev.clawswap.pull")
    appear(deck, "b", %{}, 0, 1)
    Deck.poll(deck)
    assert image("b") =~ "claude-main"
    tap_key(deck, "p")
    assert_receive {:request, :post, "http://dev/pull", %{}}
    assert_receive {:sent, %{event: "showOk", context: "p"}}
  end

  test "a slow switch doesn't hold the deck: OpenDeck's events and the polls carry on while it waits" do
    me = self()
    running = Map.put(@state, "switch", %{"target" => "claude/undo-sliders-abc123", "phase" => "running", "step" => "Fetching"})

    deck =
      start(fn
        :get, _, _ ->
          {:ok, 200, running}

        :post, url, _ ->
          # The watcher answers a switch only after its fetch, which can take a minute.
          send(me, {:waiting, self(), url})

          receive do
            :answer -> {:ok, 200, running}
          end
      end)

    appear(deck, "a", %{}, 0, 0)
    appear(deck, "b", %{}, 0, 1)
    Deck.poll(deck)
    tap_key(deck, "b")
    assert_receive {:waiting, poster, "http://dev/switch"}
    # Still answering while the switch is out, so the keys show it running.
    Deck.handle(deck, %{"event" => "keyDown", "context" => "a", "payload" => %{}})
    Deck.poll(deck)
    assert image("b") =~ "Fetching"
    send(poster, :answer)
    refute_receive {:sent, %{event: "showAlert", context: "b"}}
  end

  test "a walkthrough key plays the checkout's walkthrough and shows how it went" do
    walks = [%{"name" => "login", "new" => true}, %{"name" => "old", "new" => false}]
    state = Map.put(@state, "walkthroughs", walks)
    assert Deck.walk_look(@state).title == "No walkthrough"
    assert %{title: "login", mark: "▶", status: "New"} = Deck.walk_look(state)
    running = Map.put(state, "walk", %{"name" => "login", "phase" => "running", "step" => "Signing in"})
    assert Deck.walk_look(running).status == "Signing in"
    assert Deck.walk_look(Map.put(state, "walk", %{"name" => "login", "phase" => "failed"})).status == "Failed"
    assert Deck.walk_look(Map.put(state, "walk", %{"name" => "login", "phase" => "passed"})).status == "Ran to the end"

    me = self()

    deck =
      start(fn method, url, body ->
        send(me, {:request, method, url, body})
        {:ok, 200, state}
      end)

    # A walkthrough key takes no branch from the list either.
    appear(deck, "w", %{}, 0, 0, "dev.clawswap.walk")
    appear(deck, "b", %{}, 0, 1)
    Deck.poll(deck)
    assert image("w") =~ "login"
    assert image("b") =~ "claude-main"
    tap_key(deck, "w")
    assert_receive {:request, :post, "http://dev/walk", %{name: "login"}}
  end

  test "the Claude Code keys show Firefox's Claude tab and post to the daemon, ignoring a project pin" do
    me = self()
    claude = %{"claude" => %{"title" => "Fix it"}, "app" => %{"title" => "My app"}, "listening" => true, "pr" => %{"number" => 12}}

    deck =
      start(fn
        :get, "http://dev/claude/web", _ ->
          {:ok, 200, claude}

        :get, _, _ ->
          {:ok, 200, @state}

        :post, url, body ->
          send(me, {:request, url, body})
          {:ok, 200, %{}}
      end)

    appear(deck, "v", %{"project" => "other"}, 0, 0, "dev.clawswap.voice")
    appear(deck, "s", %{}, 0, 1, "dev.clawswap.send")
    appear(deck, "m", %{"words" => " merge "}, 0, 2, "dev.clawswap.words")
    appear(deck, "x", %{}, 0, 3, "dev.clawswap.words")
    appear(deck, "g", %{"words" => "go on", "send" => true}, 1, 1, "dev.clawswap.words")
    appear(deck, "c", %{}, 0, 4, "dev.clawswap.clear")
    appear(deck, "f", %{}, 2, 0, "dev.clawswap.focus")
    appear(deck, "n", %{}, 2, 1, "dev.clawswap.next-thread")
    appear(deck, "p", %{}, 2, 2, "dev.clawswap.previous-thread")
    appear(deck, "h", %{}, 2, 3, "dev.clawswap.project-chat")
    appear(deck, "t", %{}, 2, 4, "dev.clawswap.threads")
    appear(deck, "b", %{}, 1, 0)
    Deck.poll(deck)

    assert image("v") =~ "Listening"
    assert image("s") =~ "Send"
    # A words key shows its words; one with none set says so.
    words = image("m")
    assert words =~ ">merge<"
    assert words =~ "Types it"
    assert image("x") =~ "Set the words"
    assert image("g") =~ "Types and sends"
    # They take no branch: the branch key still shows the first one.
    assert image("b") =~ "claude-main"

    # They act as the key goes down.
    Deck.handle(deck, %{"event" => "keyDown", "context" => "v", "payload" => %{}})
    assert_receive {:request, "http://dev/claude/voice", %{}}
    Deck.handle(deck, %{"event" => "keyUp", "context" => "v", "payload" => %{}})
    tap_key(deck, "s")
    assert_receive {:request, "http://dev/claude/send", %{}}
    assert_receive {:sent, %{event: "showOk", context: "s"}}
    tap_key(deck, "m")
    assert_receive {:request, "http://dev/claude/type", %{words: "merge"}}
    assert_receive {:sent, %{event: "showOk", context: "m"}}
    # One set to send straight away says so in what it posts.
    tap_key(deck, "g")
    assert_receive {:request, "http://dev/claude/type", %{words: "go on", send: true}}
    # With no words set there's nothing to type: an alert.
    tap_key(deck, "x")
    assert_receive {:sent, %{event: "showAlert", context: "x"}}
    refute_received {:request, "http://dev/claude/type", _}
    tap_key(deck, "c")
    assert_receive {:request, "http://dev/claude/clear", %{}}
    assert image("f") =~ "Fix it"
    tap_key(deck, "f")
    assert_receive {:request, "http://dev/claude/focus", %{}}
    tap_key(deck, "n")
    assert_receive {:request, "http://dev/claude/next", %{}}
    tap_key(deck, "p")
    assert_receive {:request, "http://dev/claude/previous", %{}}
    tap_key(deck, "h")
    assert_receive {:request, "http://dev/claude/orchestrator", %{}}
    assert image("t") =~ "Threads"
    tap_key(deck, "t")
    assert_receive {:request, "http://dev/claude/threads", %{}}

    # No Claude Code key waits for a hold.
    refute_received {:later, 500, {:held, "m", _}}
  end

  test "the Claude Code keys say when there's no Firefox extension or Claude tab" do
    assert Deck.claude_look(:voice, %{"error" => "No Firefox extension connected"}).status == "No Firefox"
    assert Deck.claude_look(:send, %{"claude" => nil}).status == "No Claude tab"
    assert Deck.claude_look(:voice, %{"claude" => %{}, "listening" => false}).status == "Tap to talk"
    assert %{title: "screenshot", status: "Types it"} = Deck.claude_look(:words, %{"claude" => %{}}, %{"words" => "screenshot"})
    assert %{title: "Words", status: "Set the words"} = Deck.claude_look(:words, %{"claude" => %{}})
    assert Deck.claude_look(:words, nil, %{"words" => "merge"}).status == "Connecting"
  end

  test "frames WebSocket messages both ways" do
    frame = WebSocket.frame(String.duplicate("x", 300))
    # Client frames are masked; decode unmasks them.
    assert {[{:text, text}], ""} = WebSocket.decode(frame)
    assert text == String.duplicate("x", 300)
    # A server's unmasked frame, split across reads.
    server = <<1::1, 0::3, 1::4, 0::1, 5::7>> <> "hello"
    assert {[], partial} = WebSocket.decode(binary_part(server, 0, 4))
    assert {[{:text, "hello"}], ""} = WebSocket.decode(partial <> binary_part(server, 4, 3))
    # Fragments are joined.
    parts = <<0::1, 0::3, 1::4, 0::1, 3::7>> <> "hel" <> <<1::1, 0::3, 0::4, 0::1, 2::7>> <> "lo"
    assert {[{:text, "hello"}], ""} = WebSocket.decode(parts)
  end

  test "upgrades a connection" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, request} = :gen_tcp.recv(socket, 0)
      [_, key] = Regex.run(~r/Sec-WebSocket-Key: (\S+)/, request)
      accept = Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

      :gen_tcp.send(
        socket,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n" <>
          <<1::1, 0::3, 1::4, 0::1, 2::7>> <> "hi"
      )

      {:ok, frame} = :gen_tcp.recv(socket, 0)
      send(Process.whereis(:deck_test_ws) || self(), {:server_got, WebSocket.decode(frame)})
      Process.sleep(500)
    end)

    Process.register(self(), :deck_test_ws)
    {:ok, socket, rest} = WebSocket.connect("127.0.0.1", port)
    assert {[{:text, "hi"}], ""} = WebSocket.decode(rest)
    :gen_tcp.send(socket, WebSocket.frame(~s({"event":"x"})))
    assert_receive {:server_got, {[{:text, ~s({"event":"x"})}], ""}}, 2000
  end

  test "fetch: a slow press doesn't hold up the state GETs (the keys don't all go Not running)" do
    :inets.start()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    # A daemon whose presses take 2 s and whose GETs answer at once, on keep-alive connections.
    serve = fn serve, socket ->
      case :gen_tcp.recv(socket, 0) do
        {:ok, request} ->
          if String.starts_with?(request, "POST"), do: Process.sleep(2000)
          :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}")
          serve.(serve, socket)

        _ ->
          :ok
      end
    end

    accept = fn accept ->
      {:ok, socket} = :gen_tcp.accept(listen)
      pid = spawn(fn -> receive do: (:go -> serve.(serve, socket)) end)
      :gen_tcp.controlling_process(socket, pid)
      send(pid, :go)
      accept.(accept)
    end

    spawn_link(fn -> accept.(accept) end)
    url = "http://127.0.0.1:#{port}"
    assert {:ok, 200, %{}} = Deck.fetch(:get, url <> "/state", nil)
    press = Task.async(fn -> Deck.fetch(:post, url <> "/claude/clear", %{}) end)
    Process.sleep(200)
    {micros, result} = :timer.tc(fn -> Deck.fetch(:get, url <> "/state", nil) end)
    assert {:ok, 200, %{}} = result
    assert micros < 1_000_000
    assert {:ok, 200, %{}} = Task.await(press)
  end
end

defmodule ClawswapWeb.StreamDeck do
  @moduledoc """
  Drives a Stream Deck from the page itself, over WebHID, instead of through OpenDeck: "Connect Stream
  Deck" asks the browser for the deck, and from then on its keys show a project's branches (the base
  branch first, then the newest PRs) with the checkout's walkthrough and Pull on the last two keys. Tapping one switches; holding one for half a
  second opens the Claude Code thread that made its branch (the checkout's, on Pull). Chrome remembers
  the deck, so the page opens it again by itself next time, and when it's plugged back in.

  The keys follow the selected project, with a key before the walkthrough's that selects the next one
  (when there's more than one), or are pinned to one project: the menu beside the deck picks, for the
  deck wherever it's driven from (`Clawswap.DeckOwner`). So the deck shows the same on every page. A
  project's page coming into view selects it (`Clawswap.Projects.focus/1`), so keys that follow the
  selection show the project whose tab you're on, while the tab that has the deck keeps driving it.

  One browser tab has the deck at a time (`Clawswap.DeckOwner`): the one Connect (or "Use here") was last
  pressed in, which says so again every 20 seconds while it has it. The others let it go and offer "Use
  here" to take it back, so one key press never switches twice.

  When the page loses the daemon (it stopped, and `clawswap up` starts it again), the page reconnects by
  itself, and the deck then catches up with what changed meanwhile at once, rather than at the next change.

  It's all browser APIs (navigator.hid, OffscreenCanvas) called through Hologram's JS interop, so this
  runs on the client. The key images are the OpenDeck plugin's SVGs (`ClawswapWeb.View.keys/2`), turned
  into the JPEG the deck wants on a canvas.

  The models it knows are the ones that take 72 or 96 pixel JPEG keys: the Stream Deck (v2), MK.2 and XL.
  Their key reports and image reports are as python-elgato-streamdeck documents them.
  """

  use Hologram.Component
  use Hologram.JS

  alias Clawswap.{DeckOwner, Project, Projects, Watcher}
  alias ClawswapWeb.View

  # The project whose page this deck is on (nil on the projects page): a key for it shows its spinner there
  # at once, as a click does (`ClawswapWeb.BranchesPage`).
  prop(:page_project, :string, default: nil)

  state(:deck, :map)
  state(:keys, :string)
  state(:tab, :any)
  state(:model, :any)
  state(:count, :integer)
  state(:size, :integer)
  state(:sent, :map)
  state(:pressed, :list)
  state(:holds, :map)
  state(:marks, :map)
  state(:presses, :integer)
  state(:beat, :integer)
  state(:message, :any)

  @vendor 0x0FD9
  # Product id => {name, number of keys, key size in pixels}.
  @models %{
    0x006D => {"Stream Deck", 15, 72},
    0x0080 => {"Stream Deck MK.2", 15, 72},
    0x00A5 => {"Stream Deck MK.2", 15, 72},
    0x006C => {"Stream Deck XL", 32, 96},
    0x008F => {"Stream Deck XL", 32, 96}
  }
  # An image goes to the deck in output reports 2 of this many bytes (after the report id), each a
  # 7 byte header and then a page of the JPEG.
  @report_bytes 1023
  # Holding a key this long opens its branch's Claude Code thread instead of switching.
  @hold_ms 500
  @header_bytes 7
  # A pressed key shows it at once, drawn here, until the server's image for it changes (the switch it
  # started shows), or for this long when it doesn't (a switch refused, a Claude thread opened).
  @mark_ms 3_000
  # What a pressed key shows meanwhile: its bar and status line, as the server draws them (Clawswap.Deck).
  @switching "#e3b341"
  @current "#3fb950"
  # The tab that has the deck says so this often (Clawswap.DeckOwner forgets a claim after a minute).
  @beat_ms 20_000

  def init(_props, component, server) do
    deck = View.deck()

    component =
      component
      |> put_state(
        deck: deck,
        keys: deck.images,
        tab: nil,
        model: nil,
        count: 0,
        size: 0,
        sent: %{},
        pressed: [],
        holds: %{},
        # Keys showing a press (mark/3): key => {press, the server's image under it}.
        marks: %{},
        presses: 0,
        beat: 0,
        message: nil
      )
      |> put_action(:reconnect)

    {component, put_subscription(server, :clawswap_deck)}
  end

  def template do
    ~HOLO"""
    <span class="deck">
      {%if @model}
        <span class="deck-on" title="Its keys show these branches; the last one pulls">{@model}</span>
      {%else}
        {%if @deck.tab != nil and @deck.tab != @tab}
          <span class="deck-elsewhere" title="Another clawswap tab drives the Stream Deck">Stream Deck in another tab</span>
          <button class="pull" $click="connect">Use here</button>
        {%else}
          <button class="pull" $click="connect">Connect Stream Deck</button>
        {/if}
      {/if}
      {%if @deck.projects != []}
        <select class="deck-keys" title="Which project the deck's keys serve" value={@deck.keys} $change="set_keys">
          <option value="follow">Keys: follow the selected project</option>
          {%for p <- @deck.projects}<option value={p.id}>Keys: pinned to {p.name}</option>{/for}
        </select>
      {/if}
      {%if @message}<span class="deck-message">{@message}</span>{/if}
    </span>
    """
  end

  # On load, and when a deck is plugged in: open one Chrome already let this page use, unless another
  # tab has it. Not in an iframe without allow="hid", where getDevices rejects (an uncaught error).
  def action(:reconnect, _params, component) do
    component = put_state(component, :tab, tab_id())
    watch_link()

    if supported?() and allowed?() and component.state.model == nil and not elsewhere?(component) do
      listen_for_plugging()

      case granted() do
        nil -> component
        device -> component |> open(device) |> claim()
      end
    else
      component
    end
  end

  # The button: Chrome lists the decks it can see and the user picks one.
  def action(:connect, _params, component) do
    component = put_state(component, :tab, component.state.tab || tab_id())

    cond do
      not supported?() ->
        put_state(component, :message, "This needs WebHID: Chrome or Edge, on http://127.0.0.1 or https.")

      not allowed?() ->
        put_state(component, :message, "Open the clawswap page on its own: an iframe needs allow=\"hid\" for this.")

      true ->
        listen_for_plugging()

        # A deck Chrome already let this page use ("Use here"), else the browser's chooser.
        case granted_or_chosen() do
          nil -> component
          device -> component |> open(device) |> claim()
        end
    end
  end

  def action(:set_keys, params, component), do: put_command(component, :set_keys, keys: params.event.value)

  # What the deck shows changed: its project's branches, what its keys serve, or which tab has it.
  def action(:draw, params, component) do
    component = put_state(component, deck: params.deck, keys: params.deck.images)

    cond do
      component.state.model == nil -> component
      # Another tab took the deck: let it go.
      elsewhere?(component) -> release(component)
      true -> draw(component)
    end
  end

  # The page's link to the daemon came (back) up: what changed while it was down never reached this page,
  # so it asks for what the deck shows now (:synced), and says again that it has the deck.
  def action(:online, _params, component) do
    put_command(component, :sync, tab: if(component.state.model != nil, do: component.state.tab))
  end

  # What the deck shows now, after the link came back: drawn as any change is, and a deck no tab has
  # (the daemon started again, so it forgot) is opened here, as on load.
  def action(:synced, params, component) do
    component = action(:draw, params, component)

    if component.state.model == nil and not elsewhere?(component),
      do: action(:reconnect, %{}, component),
      else: component
  end

  # While this tab has the deck, it says so now and then, so a closed tab's claim runs out.
  def action(:beat, params, component) do
    if component.state.model != nil and params.beat == component.state.beat do
      component
      |> put_action(name: :beat, params: %{beat: params.beat}, delay: @beat_ms)
      |> put_command(:claim, tab: component.state.tab)
    else
      component
    end
  end

  # An input report: the keys down now (`down`, their numbers). A key does its thing when it's let go, unless
  # it was held long enough to open its branch's Claude Code thread instead (:held, below).
  def action(:keys, params, component) do
    before = component.state.pressed
    component = put_state(component, :pressed, params.down)

    # A report says one change at a time (and a component chains one action or command), so one each.
    # The keys down are a short list (comparing every key's byte instead took tens of milliseconds here).
    case {List.first(params.down -- before), List.first(before -- params.down)} do
      {nil, nil} ->
        component

      {down, nil} ->
        press = component.state.presses + 1

        component
        |> put_state(presses: press, holds: Map.put(component.state.holds, down, {press, params.at}))
        |> mark(down, :pressed)
        |> put_action(name: :held, params: %{key: down, press: press}, delay: @hold_ms)

      {_, up} ->
        {hold, holds} = Map.pop(component.state.holds, up)
        component = put_state(component, :holds, holds)

        case hold do
          # :held may run late, behind a redraw that's still sending images, so the reports' times decide
          # too (taken as they came in, as this action may be late as well).
          {_press, at} -> if params.at - at >= @hold_ms, do: open_claude(component, up), else: press(component, up)
          _ -> component
        end
    end
  end

  # A key still down since this press: open its branch's Claude Code thread.
  def action(:held, params, component) do
    case component.state.holds[params.key] do
      {press, _at} when press == params.press ->
        component
        |> put_state(:holds, Map.put(component.state.holds, params.key, :held))
        |> open_claude(params.key)

      _ ->
        component
    end
  end

  # A press's mark has had its time: the key shows what the server says again, if it hasn't already.
  def action(:unmark, params, component) do
    case component.state.marks[params.key] do
      {press, _image} when press == params.press ->
        component
        |> put_state(marks: Map.delete(component.state.marks, params.key), sent: Map.delete(component.state.sent, params.key))
        |> draw()

      _ ->
        component
    end
  end

  # A deck was unplugged; if it was ours, forget it.
  def action(:gone, _params, component) do
    if component.state.model != nil and not opened?(deck()),
      do: put_state(component, model: nil, sent: %{}, pressed: [], marks: %{}),
      else: component
  end

  def action(:show_message, params, component), do: put_state(component, :message, params.message)

  def command(:switch, params, server), do: answer(server, Watcher.switch_to(watcher(params), params.branch))
  def command(:pull, params, server), do: answer(server, Watcher.pull(watcher(params)))
  def command(:walk, params, server), do: answer(server, Watcher.walk(watcher(params), params.name))
  def command(:claude, params, server), do: answer(server, Watcher.open_claude(watcher(params), params.branch))

  def command(:next_project, _params, server) do
    Projects.select_next()
    server
  end

  def command(:set_keys, params, server) do
    DeckOwner.set_keys(params.keys)
    server
  end

  # This tab has the deck now: the others hear of it and let it go.
  def command(:claim, params, server) do
    DeckOwner.claim(params.tab)
    server
  end

  # The page is back in touch: what the deck shows now. A tab that had the deck keeps it if no other tab
  # took it meanwhile (a daemon that started again knows of none).
  def command(:sync, params, server) do
    if params.tab != nil and DeckOwner.status().tab == nil, do: DeckOwner.claim(params.tab)
    put_action(server, :synced, deck: View.deck())
  end

  defp watcher(params), do: Project.via(params.project, :watcher)

  defp answer(server, {:ok, _state}), do: put_action(server, :show_message, message: nil)
  defp answer(server, {:error, _status, message}), do: put_action(server, :show_message, message: message)

  @doc """
  What each of a deck's `count` keys shows, in key order: the branches that fit, blanks, then the key that
  selects the next project (when the keys follow the selected one, and there's more than one), the
  walkthrough key and Pull. All blank when there's no project to show (`keys` nil).
  """
  def key_images(nil, count), do: List.duplicate(nil, count)

  def key_images(keys, count) do
    tail = Enum.reject([Map.get(keys, :project), keys.walk.image, keys.pull], &is_nil/1)
    room = count - length(tail)
    branches = keys.branches |> Enum.take(room) |> Enum.map(& &1.image)
    branches ++ List.duplicate(nil, room - length(branches)) ++ tail
  end

  @doc "What pressing `key` does: `{:switch, branch}`, `{:walk, name}`, `:pull`, `:next_project`, or nothing for a blank key."
  def key_command(nil, _count, _key), do: nil

  def key_command(keys, count, key) do
    project? = Map.get(keys, :project) != nil

    cond do
      key == count - 1 -> :pull
      key == count - 2 -> keys.walk.name && {:walk, keys.walk.name}
      project? and key == count - 3 -> :next_project
      entry = Enum.at(keys.branches, key) -> {:switch, entry.branch}
      true -> nil
    end
  end

  defp branch_keys(keys), do: if(Map.get(keys || %{}, :project), do: 3, else: 2)

  defp elsewhere?(component), do: component.state.deck.tab != nil and component.state.deck.tab != component.state.tab

  # This tab's id, kept for the tab's life (so a reload keeps the deck), in sessionStorage.
  defp tab_id do
    case JS.call(:sessionStorage, :getItem, ["clawswapDeckTab"]) do
      id when is_binary(id) ->
        id

      _ ->
        id = JS.call(:crypto, :randomUUID, [])
        JS.call(:sessionStorage, :setItem, ["clawswapDeckTab", id])
        id
    end
  end

  # Says this tab has the deck, and keeps saying so while it does.
  defp claim(component) do
    beat = component.state.beat + 1

    component
    |> put_state(beat: beat, deck: %{component.state.deck | tab: component.state.tab})
    |> put_action(name: :beat, params: %{beat: beat}, delay: @beat_ms)
    |> put_command(:claim, tab: component.state.tab)
  end

  defp open_claude(component, key) do
    project = component.state.deck.target
    keys = component.state.keys
    branch_room = component.state.count - branch_keys(keys)

    case key_command(keys, component.state.count, key) do
      {:switch, branch} -> component |> mark(key, {@current, "Opening thread"}) |> put_command(:claude, branch: branch, project: project)
      :next_project -> component
      nil when key < branch_room -> component
      # Pull and the walkthrough: the checkout's branch.
      _ -> if project, do: component |> mark(key, {@current, "Opening thread"}) |> put_command(:claude, branch: nil, project: project), else: component
    end
  end

  defp press(component, key) do
    project = component.state.deck.target

    case key_command(component.state.keys, component.state.count, key) do
      :next_project ->
        put_command(component, :next_project)

      :pull ->
        component |> mark(key, {@switching, "Pulling"}) |> show_switching(project, nil) |> put_command(:pull, project: project)

      {:walk, name} ->
        component |> mark(key, {@switching, "Opening Chrome"}) |> put_command(:walk, name: name, project: project)

      {:switch, branch} ->
        component |> mark(key, {@switching, "Switching"}) |> show_switching(project, branch) |> put_command(:switch, branch: branch, project: project)

      nil ->
        component
    end
  end

  # On the page of the project the key switches, the page shows it running before the server hears of it.
  defp show_switching(component, project, branch) do
    if project != nil and project == component.props.page_project,
      do: put_action(component, name: :switching, target: "page", params: %{branch: branch}),
      else: component
  end

  # Shows a press on `key` at once, drawn over the image the server gave it: `:pressed` (an outline, on key
  # down) or `{colour, status}` (the bar and status line it'll show once the server has it). Kept until the
  # server's image for the key changes (draw/1), or @mark_ms. Not for blank keys.
  defp mark(component, key, overlay) do
    image = component.state.keys |> key_images(component.state.count) |> Enum.at(key)
    device = deck()

    if image != nil and component.state.model != nil and opened?(device) do
      press = component.state.presses + 1
      send_image(device, key, image, component.state.size, overlay)
      JS.call(:window, :setTimeout, [fn -> dispatch("unmark", %{key: key, press: press}) end, @mark_ms])

      put_state(component,
        presses: press,
        marks: Map.put(component.state.marks, key, {press, image}),
        sent: Map.delete(component.state.sent, key)
      )
    else
      component
    end
  end

  defp release(component) do
    device = deck()
    if opened?(device), do: device |> JS.call(:close, []) |> Task.await()
    JS.set(:window, :clawswapDeck, nil)
    put_state(component, model: nil, sent: %{}, pressed: [], holds: %{}, marks: %{})
  end

  # A deck Chrome already let this page use, plugged in now; nil if none.
  defp granted, do: hid() |> JS.call(:getDevices, []) |> Task.await() |> Enum.find(&known?/1)

  defp granted_or_chosen do
    case granted() do
      nil -> choose()
      device -> device
    end
  end

  # The browser's chooser: it lists the decks it can see and the user picks one (cancelling gives none).
  defp choose do
    filters = Enum.map(Map.keys(@models), &%{vendorId: @vendor, productId: &1})

    case hid() |> JS.call(:requestDevice, [%{filters: filters}]) |> Task.await() do
      [device | _] -> device
      [] -> nil
    end
  end

  # A rejected promise can't be rescued on the client, so these are checked first instead.
  defp supported?, do: JS.typeof(hid()) == "object"

  # An iframe without allow="hid" (Chrome's document.featurePolicy says).
  defp allowed? do
    policy = JS.get(:document, :featurePolicy)
    JS.typeof(policy) != "object" or JS.call(policy, :allowsFeature, ["hid"]) == true
  end

  defp opened?(device), do: JS.get(device, :opened) == true
  defp hid, do: JS.get(:navigator, :hid)
  defp deck, do: JS.get(:window, :clawswapDeck)
  defp known?(device), do: Map.has_key?(@models, JS.get(device, :productId))

  defp listen_for_plugging do
    if JS.get(:window, :clawswapPlugging) != true do
      JS.set(:window, :clawswapPlugging, true)
      JS.call(hid(), :addEventListener, ["connect", fn _event -> dispatch("reconnect", %{}) end])
      JS.call(hid(), :addEventListener, ["disconnect", fn _event -> dispatch("gone", %{}) end])
    end
  end

  # Broadcasts sent while the page's link to the daemon (Hologram's server-sent events) is down never reach
  # it, as when `clawswap up` starts the daemon again under an open page. Hologram reconnects by itself but
  # says nothing, so the page catches each time the link comes (back) up, the first time too, and the deck
  # then catches up (:online).
  #
  # It's caught where Hologram records it (`Hologram["sseConnected?"]`) rather than looked at now and then:
  # the new daemon is often listening before the old one has let go of the page, so Hologram's first retry
  # (after a quarter of a second) gets through and the link is down for less than the time between two
  # looks. A look then saw it up both times, and the deck waited for its next beat.
  defp watch_link do
    if JS.get(:window, :clawswapLinkWatch) != true do
      JS.set(:window, :clawswapLinkWatch, true)

      ~JS"""
      const hologram = globalThis.Hologram;
      const online = () => hologram.dispatchAction("online", "stream_deck", {});
      let up = hologram["sseConnected?"] === true;

      Object.defineProperty(hologram, "sseConnected?", {
        configurable: true,
        enumerable: true,
        get: () => up,
        set: (value) => {
          const was = up;
          up = value;
          if (value === true && !was) online();
        },
      });

      if (up) online();
      """
    end
  end

  defp dispatch(action, params), do: JS.call(:Hologram, :dispatchAction, [action, "stream_deck", params])

  defp open(component, device) do
    {name, count, size} = @models[JS.get(device, :productId)]
    if not opened?(device), do: device |> JS.call(:open, []) |> Task.await()
    JS.set(:window, :clawswapDeck, device)

    if JS.get(device, :clawswapListening) != true do
      JS.set(device, :clawswapListening, true)

      # Report 1: three bytes, then one byte for each key.
      JS.call(device, :addEventListener, [
        "inputreport",
        fn event ->
          if JS.get(event, :reportId) == 1 do
            data = JS.get(event, :data)
            dispatch("keys", %{down: Enum.filter(0..(count - 1), &(JS.call(data, :getUint8, [3 + &1]) == 1)), at: JS.call(:Date, :now, [])})
          end
        end
      ])
    end

    component
    |> put_state(model: name, count: count, size: size, sent: %{}, pressed: [], holds: %{}, marks: %{}, message: nil)
    |> draw()
  end

  # Sends the keys whose image changed since they were last sent.
  # A key showing a press is left as it is while the server's image for it is the one it was drawn over.
  defp draw(component) do
    %{count: count, size: size, sent: sent} = component.state
    images = component.state.keys |> key_images(count) |> Enum.with_index()
    marks = Map.filter(component.state.marks, fn {key, {_press, image}} -> Enum.at(images, key) == {image, key} end)
    unmarked = Enum.reject(images, fn {_image, key} -> Map.has_key?(marks, key) end)

    case send_images(deck(), unmarked, size, sent) do
      :lost -> put_state(component, model: nil, sent: %{}, pressed: [], marks: %{})
      sent -> put_state(component, sent: sent, marks: marks)
    end
  end

  # A recursion rather than Enum.reduce/3: on the client, a function that awaits (send_image/4 does)
  # has to be a named one for its callers to wait for it.
  defp send_images(_device, [], _size, sent), do: sent

  defp send_images(device, [{image, key} | rest], size, sent) do
    cond do
      # Unplugged: it says so before the disconnect event comes.
      not opened?(device) ->
        :lost

      Map.has_key?(sent, key) and sent[key] == image ->
        send_images(device, rest, size, sent)

      true ->
        send_image(device, key, image, size, nil)
        send_images(device, rest, size, Map.put(sent, key, image))
    end
  end

  # Draws in the key images' own 144 pixel square, scaled to the key.
  defp send_image(device, key, image, size, overlay) do
    canvas = JS.new(:OffscreenCanvas, [size, size])
    context = JS.call(canvas, :getContext, ["2d"])
    JS.set(context, :fillStyle, "#000000")
    JS.call(context, :fillRect, [0, 0, size, size])

    if image do
      img = JS.new(:Image, [])
      JS.set(img, :src, image)
      img |> JS.call(:decode, []) |> Task.await()
      # These decks show their images upside down.
      JS.call(context, :setTransform, [-size / 144, 0, 0, -size / 144, size, size])
      JS.call(context, :drawImage, [img, 0, 0, 144, 144])
      draw_overlay(context, overlay)
    end

    blob = canvas |> JS.call(:convertToBlob, [%{type: "image/jpeg", quality: 0.9}]) |> Task.await()
    jpeg = JS.new(:Uint8Array, [blob |> JS.call(:arrayBuffer, []) |> Task.await()])
    send_pages(device, key, jpeg, JS.get(jpeg, :length), 0)
  end

  defp draw_overlay(_context, nil), do: nil

  defp draw_overlay(context, :pressed) do
    JS.set(context, :strokeStyle, "#ffffff")
    JS.set(context, :lineWidth, 8)
    JS.call(context, :strokeRect, [4, 4, 136, 136])
  end

  defp draw_overlay(context, {colour, status}) do
    JS.set(context, :fillStyle, colour)
    JS.call(context, :fillRect, [0, 0, 144, 10])
    JS.set(context, :fillStyle, "#16191f")
    JS.call(context, :fillRect, [0, 114, 144, 30])
    JS.set(context, :fillStyle, colour)
    JS.set(context, :font, "14px sans-serif")
    JS.call(context, :fillText, [status, 10, 132])
  end

  # Header: 7, the key, 1 on the last page, the page's length and its number (both little-endian).
  defp send_pages(device, key, jpeg, length, page) do
    offset = page * (@report_bytes - @header_bytes)
    n = min(@report_bytes - @header_bytes, length - offset)
    last = if offset + n >= length, do: 1, else: 0
    report = JS.new(:Uint8Array, [@report_bytes])
    JS.call(report, :set, [[7, key, last, rem(n, 256), div(n, 256), rem(page, 256), div(page, 256)]])
    JS.call(report, :set, [JS.call(jpeg, :subarray, [offset, offset + n]), @header_bytes])
    device |> JS.call(:sendReport, [2, report]) |> Task.await()
    if last == 0, do: send_pages(device, key, jpeg, length, page + 1)
  end
end

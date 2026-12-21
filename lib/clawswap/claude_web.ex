defmodule Clawswap.ClaudeWeb do
  @moduledoc """
  Claude Code on the web, driven from Stream Deck keys: talk into the prompt, send it, merge the PR the
  session made, and attach a screenshot of the app. It works on the dev Chrome (`clawswap browser`: its own
  profile, with a debugging port), over the Chrome DevTools Protocol, so sign in to claude.ai in that Chrome
  once and keep Claude Code in a tab of it.

    * `voice/1` starts the browser's speech recognition in the Claude Code tab, and writes what you say into
      the prompt as you finish each phrase; pressed again, it stops.
    * `submit/1` stops listening (keeping the last phrase), then presses Enter in the prompt.
    * `merge/1` merges the pull request of the session in the Claude Code tab: the one a project's watcher
      lists with that session's link (or a branch whose commits name the session), through GitHub's API. When
      none matches, it clicks the page's own Merge button, if it shows one.
    * `screenshot/1` takes a screenshot of the tab you were on last that isn't Claude's (the app you're
      working on) and attaches it to the prompt.

  Which tab is which comes from Chrome's list, most recently used first. CLAWSWAP_CLAUDE_URL names
  another address for Claude Code (for tests: a page that stands in for it).
  """

  alias Clawswap.{Git, GitHub, Project, Projects, Watcher, WebSocket}
  alias Clawswap.Walkthrough.Browser

  @claude_url "https://claude.ai/code"
  @call_ms 10_000

  @doc "Where Claude Code is: CLAWSWAP_CLAUDE_URL, else claude.ai/code."
  def claude_url do
    case System.get_env("CLAWSWAP_CLAUDE_URL") do
      url when url not in [nil, ""] -> url
      _ -> @claude_url
    end
  end

  @doc "Whether a tab (from Chrome's /json/list) shows Claude Code."
  def claude?(%{"url" => url}, prefix \\ claude_url()), do: is_binary(url) and String.starts_with?(url, prefix)

  @doc "The page tabs in Chrome's list, in its order (most recently used first)."
  def pages(targets), do: Enum.filter(targets, &(&1["type"] == "page" and is_binary(&1["webSocketDebuggerUrl"])))

  @doc "The Claude Code tab used last, or nil."
  def claude_tab(targets, prefix \\ claude_url()), do: targets |> pages() |> Enum.find(&claude?(&1, prefix))

  @doc "The tab used last that isn't Claude Code's or the browser's own (chrome://, devtools://, a blank tab)."
  def app_tab(targets, prefix \\ claude_url()) do
    targets
    |> pages()
    |> Enum.find(fn t -> not claude?(t, prefix) and String.starts_with?(t["url"] || "", ["http://", "https://", "file://"]) end)
  end

  @doc """
  The ids that name a Claude Code session or project thread in a link: its `session_…` and `cmsg_…`
  parts. A tab and a PR's link name the same session when they share one.
  """
  def ids(nil), do: MapSet.new()
  def ids(url), do: Regex.scan(~r/\b(?:session|cmsg)_[A-Za-z0-9]+/, url) |> List.flatten() |> MapSet.new()

  @doc "Whether two links name the same session or thread."
  def same_session?(a, b), do: not MapSet.disjoint?(ids(a), ids(b))

  @doc """
  The PR whose Claude link names the same session as `url`, among `projects` (`[{project, view}]`):
  `%{project, number, title, branch}`, or nil.
  """
  def pr_for(url, projects) do
    Enum.find_value(projects, fn {project, view} ->
      Enum.find_value(view.branches || [], fn b ->
        pr = b[:pr]
        if pr && same_session?(url, pr[:claude]), do: %{project: project, number: pr.number, title: pr.title, branch: b.branch}
      end)
    end)
  end

  # Chrome's debugging port.

  defp address, do: Browser.dev_chrome() || {:error, "No dev Chrome: open one with clawswap browser, and Claude Code in a tab of it"}

  @doc "Chrome's tabs: `{:ok, targets}` or `{:error, message}`."
  def targets do
    with address when is_binary(address) <- address() do
      :inets.start()

      case :httpc.request(:get, {~c"http://#{address}/json/list", []}, [timeout: 3000, connect_timeout: 1000], body_format: :binary) do
        {:ok, {{_, 200, _}, _, body}} -> {:ok, JSON.decode!(body)}
        other -> {:error, "Chrome's debugging port didn't answer: #{inspect(other)}"}
      end
    end
  end

  defp find(fun, missing) do
    with {:ok, targets} <- targets() do
      case fun.(targets) do
        nil -> {:error, missing}
        tab -> {:ok, tab}
      end
    end
  end

  defp claude, do: find(&claude_tab/1, "No Claude Code tab in the dev Chrome")

  # What the keys show: the Claude Code tab and the app's, whether it's listening, and the PR a merge
  # would merge.
  @doc "For the keys: `%{claude, app, listening, pr}` (each nil when there's none), or `{:error, message}`."
  def status do
    with {:ok, targets} <- targets() do
      claude = claude_tab(targets)
      app = app_tab(targets)
      pr = claude && pr_for(claude["url"], views())

      %{
        claude: claude && %{title: claude["title"], url: claude["url"]},
        app: app && %{title: app["title"], url: app["url"]},
        listening: claude != nil and listening?(claude),
        pr: pr && Map.take(pr, [:number, :title, :branch]) |> Map.put(:project, pr.project.id)
      }
    end
  end

  defp listening?(tab) do
    case with_tab(tab, &evaluate(&1, "!!window.__clawswapVoice")) do
      {:ok, true} -> true
      _ -> false
    end
  end

  defp views do
    projects =
      try do
        Projects.list()
      catch
        # The daemon isn't running here (a test, a script): no projects to look in.
        :exit, _ -> []
      end

    for %{id: id} <- projects, project = Projects.get(id), project != nil do
      view =
        try do
          Watcher.state(Project.via(id, :watcher))
        catch
          :exit, _ -> %{branches: []}
        end

      {project, view}
    end
  end

  # The keys.

  @doc "Starts listening in the Claude Code tab, or stops. `{:ok, %{listening: bool}}` or `{:error, message}`."
  def voice(_opts \\ []) do
    with {:ok, tab} <- claude() do
      with_tab(tab, fn cdp ->
        # Speech recognition needs the microphone; Chrome asks once otherwise (and remembers, in its profile).
        call(cdp, "Browser.grantPermissions", %{origin: origin(tab["url"]), permissions: ["audioCapture"]})

        case evaluate(cdp, voice_js(), await: true) do
          {:ok, "started"} -> {:ok, %{listening: true}}
          {:ok, "error:not-allowed"} -> {:error, "Chrome won't let claude.ai use the microphone: allow it in the site's settings"}
          {:ok, "error:network"} -> {:error, "Speech recognition needs Google's servers: this Chrome can't reach them (Chromium has no key for them)"}
          {:ok, "error:" <> error} -> {:error, "Speech recognition stopped: #{error}"}
          {:ok, "stopped"} -> {:ok, %{listening: false}}
          {:ok, "unsupported"} -> {:error, "This Chrome has no speech recognition"}
          {:ok, "no prompt"} -> {:error, "No prompt box in the Claude Code tab"}
          {:ok, other} -> {:error, "Unexpected answer: #{inspect(other)}"}
          error -> error
        end
      end)
    end
  end

  @doc "Stops listening (keeping the last phrase) and sends the prompt. `{:ok, %{sent: true}}` or `{:error, message}`."
  def submit(_opts \\ []) do
    with {:ok, tab} <- claude() do
      with_tab(tab, fn cdp ->
        call(cdp, "Page.bringToFront", %{})

        with {:ok, "ready"} <- evaluate(cdp, send_js(), await: true) || {:error, "No prompt box in the Claude Code tab"} do
          for {type, extra} <- [{"rawKeyDown", %{}}, {"char", %{text: "\r"}}, {"keyUp", %{}}] do
            call(
              cdp,
              "Input.dispatchKeyEvent",
              Map.merge(%{type: type, key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, nativeVirtualKeyCode: 13}, extra)
            )
          end

          {:ok, %{sent: true}}
        else
          {:ok, "no prompt"} -> {:error, "No prompt box in the Claude Code tab"}
          other -> other
        end
      end)
    end
  end

  @doc """
  Merges the PR of the Claude Code tab's session (see the moduledoc). `{:ok, %{merged: number}}`,
  `{:ok, %{clicked: text}}` when it pressed the page's button, or `{:error, message}`.
  """
  def merge(opts \\ []) do
    with {:ok, tab} <- claude() do
      views = Keyword.get_lazy(opts, :views, &views/0)

      case pr_for(tab["url"], views) || pr_from_commits(tab["url"], views) do
        %{} = pr -> merge_pr(pr, opts)
        nil -> click_merge(tab)
      end
    end
  end

  # A branch whose newest commits' Claude-Session trailer names the tab's session (a PR whose description
  # has no link).
  defp pr_from_commits(url, views) do
    Enum.find_value(views, fn {project, view} ->
      Enum.find_value(view.branches || [], fn b ->
        pr = b[:pr]

        if pr && same_session?(url, Git.claude_session(project.root, b.branch, project.base)),
          do: %{project: project, number: pr.number, title: pr.title, branch: b.branch}
      end)
    end)
  end

  @doc """
  Merges `pr` (`%{project, number}`) on GitHub: squash, else a merge commit, else rebase, whichever the
  repo allows. Then the project's watcher looks again. `request` does the request (for tests).
  """
  def merge_pr(pr, opts \\ []) do
    request = Keyword.get(opts, :request, &GitHub.request/4)

    with token when is_binary(token) <- Keyword.get_lazy(opts, :token, &GitHub.token/0) || {:error, "No GitHub token: set GITHUB_TOKEN or gh auth login"},
         repo when is_binary(repo) <-
           Keyword.get_lazy(opts, :repo, fn -> Git.github_repo(pr.project.root) end) || {:error, "#{pr.project.root} has no GitHub origin"},
         {:ok, _} = ok <- merge_with(request, repo, token, pr.number, ["squash", "merge", "rebase"]) do
      unless opts[:request], do: Task.start(fn -> Watcher.refresh(Project.via(pr.project.id, :watcher)) end)
      ok
    end
  end

  defp merge_with(_request, _repo, _token, number, []), do: {:error, "GitHub wouldn't merge ##{number} any way"}

  defp merge_with(request, repo, token, number, [method | rest]) do
    headers = [
      {"accept", "application/vnd.github+json"},
      {"authorization", "Bearer #{token}"},
      {"x-github-api-version", "2022-11-28"},
      {"user-agent", "clawswap"}
    ]

    url = "https://api.github.com/repos/#{repo}/pulls/#{number}/merge"

    case request.(:put, url, headers, JSON.encode!(%{merge_method: method})) do
      {:ok, 200, _, _} ->
        {:ok, %{merged: number, method: method}}

      {:ok, 405, _, body} ->
        message = with({:ok, %{"message" => m}} <- JSON.decode(body), do: m, else: (_ -> ""))
        # 405 is also "not mergeable" (checks, conflicts): only a method the repo turned off tries the next.
        if message =~ ~r/not allowed/i, do: merge_with(request, repo, token, number, rest), else: {:error, "##{number}: #{message}"}

      {:ok, status, _, body} ->
        message = with({:ok, %{"message" => m}} <- JSON.decode(body), do: ": #{m}", else: (_ -> ""))
        {:error, "GitHub answered #{status}#{message}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp click_merge(tab) do
    with_tab(tab, fn cdp ->
      case evaluate(cdp, click_merge_js()) do
        {:ok, text} when is_binary(text) -> {:ok, %{clicked: text}}
        {:ok, nil} -> {:error, "No PR found for this Claude Code session, and the page shows no Merge button"}
        error -> error
      end
    end)
  end

  @doc """
  Takes a screenshot of the app's tab (the last one used that isn't Claude's) and attaches it to the
  Claude Code prompt. `{:ok, %{path, title}}` or `{:error, message}`.
  """
  def screenshot(_opts \\ []) do
    with {:ok, targets} <- targets(),
         claude when claude != nil <- claude_tab(targets) || {:error, "No Claude Code tab in the dev Chrome"},
         app when app != nil <- app_tab(targets) || {:error, "No other tab to take a screenshot of"},
         {:ok, png} <- capture(app, claude) do
      path = Path.join(System.tmp_dir!(), "clawswap-screenshot-#{System.system_time(:millisecond)}.png")
      File.write!(path, png)

      with {:ok, _} <- attach(claude, path, png), do: {:ok, %{path: path, title: app["title"]}}
    end
  end

  # A tab behind another isn't drawn, so its screenshot can hang: then show it, take it, and go back to
  # Claude's.
  defp capture(app, claude) do
    with_tab(app, fn cdp ->
      case call(cdp, "Page.captureScreenshot", %{format: "png"}, 3000) do
        {:ok, %{"data" => data}} ->
          {:ok, Base.decode64!(data)}

        _ ->
          call(cdp, "Page.bringToFront", %{})

          with {:ok, %{"data" => data}} <- call(cdp, "Page.captureScreenshot", %{format: "png"}) do
            with_tab(claude, &call(&1, "Page.bringToFront", %{}))
            {:ok, Base.decode64!(data)}
          end
      end
    end)
  end

  # Through the page's file input when it has one (as if you picked the file), else as a paste into the prompt.
  defp attach(tab, path, png) do
    with_tab(tab, fn cdp ->
      call(cdp, "Page.bringToFront", %{})

      case call(cdp, "Runtime.evaluate", %{expression: ~s|document.querySelector('input[type="file"]')|}) do
        {:ok, %{"result" => %{"objectId" => id}}} ->
          with {:ok, _} <- call(cdp, "DOM.setFileInputFiles", %{files: [path], objectId: id}), do: {:ok, :file_input}

        _ ->
          case evaluate(cdp, paste_js(Base.encode64(png), Path.basename(path))) do
            {:ok, "pasted"} -> {:ok, :pasted}
            {:ok, _} -> {:error, "No prompt box in the Claude Code tab"}
            error -> error
          end
      end
    end)
  end

  defp origin(url) do
    uri = URI.parse(url)
    port = if uri.port in [80, 443, nil], do: "", else: ":#{uri.port}"
    "#{uri.scheme}://#{uri.host}#{port}"
  end

  # The page's side. The prompt box is the composer: a textarea or a contenteditable (ProseMirror).
  @prompt_js """
  const prompt = () => {
    const all = [...document.querySelectorAll('textarea, [contenteditable="true"]')].filter((el) => el.offsetParent !== null);
    return all.find((el) => el === document.activeElement) || all[all.length - 1] || null;
  };
  const write = (box, text) => {
    box.focus();
    if (box.tagName === "TEXTAREA") {
      const sep = box.value && !/\\s$/.test(box.value) ? " " : "";
      box.setRangeText(sep + text, box.value.length, box.value.length, "end");
      box.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: text }));
    } else {
      const sep = box.textContent && !/\\s$/.test(box.textContent) ? " " : "";
      const range = document.createRange();
      range.selectNodeContents(box);
      range.collapse(false);
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      document.execCommand("insertText", false, sep + text);
    }
  };
  """

  @doc false
  def voice_js do
    """
    (async () => {
      #{@prompt_js}
      const w = window;
      if (w.__clawswapVoice) { w.__clawswapVoice.stop(); return "stopped"; }
      const Recognition = w.SpeechRecognition || w.webkitSpeechRecognition;
      if (!Recognition) return "unsupported";
      const box = prompt();
      if (!box) return "no prompt";
      const r = new Recognition();
      r.continuous = true;
      r.interimResults = false;
      r.lang = navigator.language || "en-US";
      const badge = document.createElement("div");
      badge.textContent = "● Listening (clawswap)";
      badge.style.cssText = "position:fixed;top:8px;right:8px;z-index:2147483647;background:#e0503f;color:#fff;font:600 13px system-ui,sans-serif;padding:4px 10px;border-radius:12px;pointer-events:none";
      r.onresult = (e) => {
        for (let i = e.resultIndex; i < e.results.length; i++) {
          if (e.results[i].isFinal) write(prompt() || box, e.results[i][0].transcript.trim());
        }
      };
      r.onend = () => { if (w.__clawswapVoice === r) w.__clawswapVoice = null; badge.remove(); (w.__clawswapVoiceEnded || []).forEach((f) => f()); w.__clawswapVoiceEnded = []; };
      // Answers once it's listening, or with the error that stopped it (no microphone, not allowed).
      const started = new Promise((resolve) => {
        r.onstart = () => resolve("started");
        r.onerror = (e) => { w.__clawswapVoiceError = e.error; resolve("error:" + e.error); };
        setTimeout(() => resolve("started"), 3000);
      });
      w.__clawswapVoice = r;
      document.body.appendChild(badge);
      r.start();
      return started;
    })()
    """
  end

  @doc false
  def send_js do
    """
    (async () => {
      #{@prompt_js}
      const w = window;
      if (w.__clawswapVoice) {
        await new Promise((resolve) => {
          (w.__clawswapVoiceEnded = w.__clawswapVoiceEnded || []).push(resolve);
          w.__clawswapVoice.stop();
          setTimeout(resolve, 2000);
        });
      }
      const box = prompt();
      if (!box) return "no prompt";
      box.focus();
      return "ready";
    })()
    """
  end

  @doc false
  def click_merge_js do
    """
    (() => {
      const buttons = [...document.querySelectorAll('button, [role="button"]')].filter((b) => b.offsetParent !== null && !b.disabled);
      const label = (b) => (b.getAttribute("aria-label") || b.textContent || "").trim();
      const button = buttons.find((b) => /^merge\\b/i.test(label(b)));
      if (!button) return null;
      button.click();
      return label(button);
    })()
    """
  end

  @doc false
  def paste_js(base64, name) do
    """
    (() => {
      #{@prompt_js}
      const box = prompt();
      if (!box) return "no prompt";
      const bytes = Uint8Array.from(atob(#{JSON.encode!(base64)}), (c) => c.charCodeAt(0));
      const file = new File([bytes], #{JSON.encode!(name)}, { type: "image/png" });
      const data = new DataTransfer();
      data.items.add(file);
      box.focus();
      box.dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
      return "pasted";
    })()
    """
  end

  # A small client for one tab's DevTools WebSocket: one call at a time, answers matched by id, events
  # skipped.

  @doc "Runs `fun` with a connection to `tab`'s DevTools, and closes it."
  def with_tab(tab, fun) do
    %URI{host: host, port: port, path: path} = URI.parse(tab["webSocketDebuggerUrl"])

    case WebSocket.connect(host, port, path) do
      {:ok, socket, rest} ->
        Process.put({__MODULE__, socket}, {rest, 0})

        try do
          fun.(socket)
        after
          Process.delete({__MODULE__, socket})
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:error, "Couldn't reach the tab's DevTools: #{inspect(reason)}"}
    end
  end

  @doc "Sends one DevTools command and waits for its answer: `{:ok, result}` or `{:error, message}`."
  def call(socket, method, params, timeout \\ @call_ms) do
    {buffer, last} = Process.get({__MODULE__, socket})
    id = last + 1
    Process.put({__MODULE__, socket}, {buffer, id})

    with :ok <- :gen_tcp.send(socket, WebSocket.frame(JSON.encode!(%{id: id, method: method, params: params}))) do
      await(socket, id, System.monotonic_time(:millisecond) + timeout)
    end
  end

  defp await(socket, id, deadline) do
    {buffer, last} = Process.get({__MODULE__, socket})
    {frames, rest} = WebSocket.decode(buffer)
    Process.put({__MODULE__, socket}, {rest, last})

    answer =
      Enum.find_value(frames, fn
        {:text, text} ->
          case JSON.decode(text) do
            {:ok, %{"id" => ^id, "error" => %{"message" => message}}} -> {:error, message}
            {:ok, %{"id" => ^id} = reply} -> {:ok, reply["result"] || %{}}
            _ -> nil
          end

        _ ->
          nil
      end)

    left = deadline - System.monotonic_time(:millisecond)

    cond do
      answer ->
        answer

      left <= 0 ->
        {:error, :timeout}

      true ->
        case :gen_tcp.recv(socket, 0, left) do
          {:ok, data} ->
            {rest, last} = Process.get({__MODULE__, socket})
            Process.put({__MODULE__, socket}, {rest <> data, last})
            await(socket, id, deadline)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc "Evaluates a JS expression in the tab: `{:ok, value}` or `{:error, message}`."
  def evaluate(socket, expression, opts \\ []) do
    params = %{expression: expression, returnByValue: true, awaitPromise: Keyword.get(opts, :await, false), userGesture: true}

    case call(socket, "Runtime.evaluate", params) do
      {:ok, %{"exceptionDetails" => details}} -> {:error, get_in(details, ["exception", "description"]) || details["text"]}
      {:ok, %{"result" => result}} -> {:ok, result["value"]}
      error -> error
    end
  end
end

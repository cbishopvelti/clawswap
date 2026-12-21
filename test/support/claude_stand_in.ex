defmodule Clawswap.Test.ClaudeStandIn do
  @moduledoc """
  A page that stands in for Claude Code in the Firefox extension's tests: a project chat's prompt (with its
  own mic and Send, first on the page, as on a project's page), the thread's prompt, a mic button that
  writes what it "heard" a moment after it's stopped, Send, Stop response and Merge buttons, and a file
  input. What the buttons did shows in window.sent, window.files, window.merged and window.stoppedResponse.
  """

  @doc "The stand-in pages, by file name: the session the tests open (`session_abc123.html`) and its neighbours in the thread list."
  def pages, do: %{"session_first1.html" => html(), "session_abc123.html" => html(), "session_last99.html" => html()}

  def html do
    """
    <!doctype html><html><body>
    <nav id="threads">
      <a href="session_first1.html">First thread</a>
      <a href="session_abc123.html">This thread</a>
      <a href="session_last99.html">Last thread</a>
      <a href="https://example.com/elsewhere">Not a thread</a>
    </nav>
    <div id="chat-composer">
      <div id="chat-prompt" contenteditable="true" style="min-height:40px"></div>
      <button id="chat-mic" aria-label="Start dictation" onclick="this.setAttribute('aria-label', this.getAttribute('aria-label') === 'Start dictation' ? 'Stop dictation' : 'Start dictation')">🎤</button>
      <button id="chat-send" aria-label="Send message" onclick="window.chatSent = true">↑</button>
    </div>
    <div id="thread-composer">
      <div id="prompt" contenteditable="true" style="min-height:40px"></div>
      <button id="mic" aria-label="Start dictation">🎤</button>
      <button id="stop-response" aria-label="Stop response" onclick="window.stoppedResponse = true">■</button>
      <button id="send" aria-label="Send message">↑</button>
    </div>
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
  end
end

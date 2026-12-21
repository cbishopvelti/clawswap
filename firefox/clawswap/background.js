// clawswap's Firefox extension: the go-between for the Stream Deck's Claude Code keys. It follows the
// clawswap daemon's command stream, does each command in the Claude Code tab (page.js), and reports what
// it sees once a second. What the keys mean, and merging, live in the daemon (Clawswap.ClaudeWeb).

const DEFAULT_CLAUDE = "https://claude.ai/code";
const DEFAULT_DAEMON = "http://127.0.0.1:27390";

let daemon = DEFAULT_DAEMON;
// Where Claude Code is: claude.ai, unless a config.json names another (the tests' stand-in page).
let claudeUrl = DEFAULT_CLAUDE;
let source = null;

const post = (path, body) =>
  fetch(daemon + path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });

// The Claude Code tab used last, and the last-used tab that isn't claude.ai's: the app.
async function tabs() {
  const all = (await browser.tabs.query({})).sort((a, b) => (b.lastAccessed || 0) - (a.lastAccessed || 0));
  return {
    claude: all.find((t) => t.url && t.url.startsWith(claudeUrl)),
    app: all.find((t) => t.url && /^(https?|file):/.test(t.url) && !t.url.startsWith("https://claude.ai/") && !t.url.startsWith(claudeUrl)),
  };
}

// Runs one of page.js's functions in a tab.
async function page(tab, op, args = []) {
  await browser.tabs.executeScript(tab.id, { file: "/page.js" });
  return browser.tabs.sendMessage(tab.id, { clawswap: op, args });
}

// Brings a tab to the front of its window, and the window to the front.
async function show(tab) {
  await browser.tabs.update(tab.id, { active: true });
  await browser.windows.update(tab.windowId, { focused: true });
}

async function run(op, command) {
  const { claude } = await tabs();
  if (!claude) throw new Error("No Claude Code tab in Firefox");

  switch (op) {
    case "voice":
    case "send":
    case "clear":
      return page(claude, op);
    case "focus":
      await show(claude);
      return page(claude, "focus");
    case "orchestrator":
      await show(claude);
      return page(claude, "orchestrator");
    case "threads":
      await show(claude);
      return page(claude, "threads_panel");
    case "next_thread":
    case "previous_thread":
      await show(claude);
      return page(claude, "thread", [op === "next_thread" ? 1 : -1]);
    case "type": {
      const words = typeof command.words === "string" ? command.words.trim() : "";
      if (!words) throw new Error("No words to type");
      return page(claude, "type", [words, command.send === true]);
    }
    default:
      throw new Error("Unknown command " + op);
  }
}

async function report() {
  const { claude, app } = await tabs();
  let listening = false;
  if (claude) {
    try {
      listening = await page(claude, "listening");
    } catch (e) {
      // A tab that's still loading, or discarded: not listening.
    }
  }
  const tab = (t) => t && { title: t.title, url: t.url };
  await post("/claude/extension/report", { claude: tab(claude), app: tab(app), listening: listening === true });
}

// The daemon's hash of the extension's files in clawswap's checkout, as the first one this copy heard.
let loadedFiles = null;

// A copy loaded straight from clawswap's checkout (clawswap firefox --dev; its version is the manifest's,
// where a signed copy's has the minute it was signed after it) reloads itself, from the checkout, when the
// daemon's files aren't the ones it loaded: after clawswap self-update, say.
function hello(files) {
  if (loadedFiles === null) loadedFiles = files;
  const signed = browser.runtime.getManifest().version.split(".").length > 3;
  if (files !== loadedFiles && !signed) browser.runtime.reload();
}

function connect() {
  source = new EventSource(daemon + "/claude/extension/events");
  source.onmessage = async (event) => {
    const command = JSON.parse(event.data);
    const { id, op, files } = command;
    if (op === "hello") return hello(files);
    let answer;
    try {
      answer = { id, ok: true, result: (await run(op, command)) || {} };
    } catch (e) {
      answer = { id, ok: false, error: e.message || String(e) };
    }
    await post("/claude/extension/done", answer).catch(() => {});
    report().catch(() => {});
  };
  // The daemon restarts (clawswap up, reload): try again in a moment.
  source.onerror = () => {
    source.close();
    setTimeout(connect, 3000);
  };
}

async function start() {
  // The options page's settings, over a config.json packed beside this file (the tests pack one), over
  // the defaults.
  const packed = await fetch(browser.runtime.getURL("config.json"))
    .then((r) => r.json())
    .catch(() => ({}));
  const stored = await browser.storage.local.get(["daemon", "claude"]);
  daemon = (stored.daemon || packed.daemon || DEFAULT_DAEMON).replace(/\/+$/, "");
  claudeUrl = stored.claude || packed.claude || DEFAULT_CLAUDE;
  connect();
  setInterval(() => report().catch(() => {}), 1000);
}

browser.storage.onChanged.addListener((changes) => {
  if (changes.claude) claudeUrl = changes.claude.newValue || DEFAULT_CLAUDE;
  if (changes.daemon) {
    daemon = (changes.daemon.newValue || DEFAULT_DAEMON).replace(/\/+$/, "");
    if (source) source.close();
    connect();
  }
});

start();

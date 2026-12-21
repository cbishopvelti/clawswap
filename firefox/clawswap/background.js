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

async function run(op) {
  const { claude, app } = await tabs();
  if (!claude) throw new Error("No Claude Code tab in Firefox");

  switch (op) {
    case "voice":
    case "send":
    case "clear":
    case "click_merge":
      return page(claude, op);
    case "focus":
      await show(claude);
      return page(claude, "focus");
    case "project_chat":
      await show(claude);
      return page(claude, "project_chat");
    case "next_thread":
    case "previous_thread":
      await show(claude);
      return page(claude, "thread", [op === "next_thread" ? 1 : -1]);
    case "screenshot": {
      if (!app) throw new Error("No other tab to take a screenshot of");
      const image = await browser.tabs.captureTab(app.id, { format: "png" });
      return { ...(await page(claude, "attach", [image, "screenshot.png"])), title: app.title };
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

function connect() {
  source = new EventSource(daemon + "/claude/extension/events");
  source.onmessage = async (event) => {
    const { id, op } = JSON.parse(event.data);
    let answer;
    try {
      answer = { id, ok: true, result: (await run(op)) || {} };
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

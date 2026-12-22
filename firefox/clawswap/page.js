// What clawswap's Claude Code keys do in the Claude Code tab. background.js injects this and calls one
// function at a time by message; each answers an object, or throws an Error saying why it couldn't.
// Claude's buttons are found by their labels (aria-label, title or text), not by class names, which change.

(() => {
  if (window.clawswapPage) return;

  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const visible = (el) => el.getClientRects().length > 0;
  const label = (el) => (el.getAttribute("aria-label") || el.getAttribute("title") || el.textContent || "").trim();
  const allButtons = () => [...document.querySelectorAll('button, [role="button"]')].filter(visible);
  const enabled = (b) => !b.disabled && b.getAttribute("aria-disabled") !== "true";
  const buttons = () => allButtons().filter(enabled);

  // The prompt box: the focused textarea or contenteditable, else the one last focused, else the last on
  // the page. A project's page has two (the project chat's and the open thread's), so this is the one the
  // keys act on, and its own buttons are the ones they press.
  const BOX = 'textarea, [contenteditable="true"]';
  let lastBox = null;
  document.addEventListener("focusin", (e) => e.target.matches && e.target.matches(BOX) && (lastBox = e.target), true);
  const prompt = () => {
    const all = [...document.querySelectorAll(BOX)].filter(visible);
    const active = all.find((el) => el === document.activeElement || el.contains(document.activeElement));
    // Remembered here too: this script only comes in at the first key press, after that focus.
    if (active) lastBox = active;
    return active || (lastBox && lastBox.isConnected && visible(lastBox) ? lastBox : null) || all[all.length - 1] || null;
  };

  // The button for `test` nearest the prompt box: in the smallest of its containers that has one (its own
  // composer's), and only if it can be pressed now. It never looks in a container that holds another
  // prompt box, nor past a button that's off: the other composer's Send, say, would send what's in that
  // one. With no prompt box at all, the first on the page.
  const near = (test) => {
    const box = prompt();
    const all = allButtons().filter(test);
    if (!box) return all.find(enabled);
    const others = [...document.querySelectorAll(BOX)].filter((el) => visible(el) && !el.contains(box) && !box.contains(el));
    for (let el = box.parentElement; el && !others.some((other) => el.contains(other)); el = el.parentElement) {
      const found = all.find((b) => el.contains(b));
      if (found) return enabled(found) ? found : undefined;
    }
    return undefined;
  };

  // Claude's mic button, and the button that stops it while it listens. "Stop" alone is Claude's stop
  // response button, so a stop button has to name the mic too (or be the mic button, pressed).
  const MIC = /\b(dictat\w*|voice|microphone|mic|record\w*|speak|speech|transcri\w*)\b/i;
  const STOP = /\b(stop|finish|end|done)\b/i;
  const isMic = (b) => MIC.test(label(b)) && !STOP.test(label(b)) && b.getAttribute("aria-pressed") !== "true";
  const isStop = (b) => MIC.test(label(b)) && (STOP.test(label(b)) || b.getAttribute("aria-pressed") === "true");
  const micButton = () => near(isMic);
  const stopButton = () => near(isStop);
  const listening = () => !!stopButton();

  const text = (box) => (box ? (box.tagName === "TEXTAREA" ? box.value : box.innerText).trim() : "");

  // Waits until `done()`, checking every 100 ms, for up to `ms`. Answers whether it happened.
  const until = async (done, ms) => {
    for (let waited = 0; waited < ms; waited += 100) {
      if (done()) return true;
      await sleep(100);
    }
    return done();
  };

  // Stops the mic and waits for what it heard to be written into the prompt: the mic is off, and the text
  // has changed and stayed the same for a moment. With the mic off and no words after a few seconds, it
  // heard nothing, and the wait ends there. Answers whether anything came.
  const stopListening = async (box) => {
    const before = text(box);
    stopButton().click();
    let last = before;
    let since = Date.now();
    let off = null;
    const settled = await until(() => {
      const now = text(prompt() || box);
      if (now !== last) {
        last = now;
        since = Date.now();
      }
      if (listening()) off = null;
      else if (off === null) off = Date.now();
      if (off === null) return false;
      return now !== before ? Date.now() - since >= 800 : Date.now() - off >= 3000;
    }, 20000);
    return settled || text(prompt() || box) !== before;
  };

  const voice = async () => {
    if (listening()) {
      stopButton().click();
      await until(() => !listening(), 2000);
      return { listening: listening() };
    }
    const mic = micButton();
    if (!mic) throw new Error("No mic button in the Claude Code tab");
    mic.click();
    await until(listening, 2000);
    return { listening: listening() };
  };

  // Presses Claude's Send button, as you would: nothing more.
  const sendButton = () => near((b) => /^send\b/i.test(label(b)));
  const send = async () => {
    const button = sendButton();
    if (!button) throw new Error("No Send button in the Claude Code tab (is the prompt empty?)");
    button.click();
    return { sent: true };
  };

  const clear = async () => {
    let box = prompt();
    if (!box) throw new Error("No prompt box in the Claude Code tab");
    if (listening()) await stopListening(box);
    box = prompt() || box;
    box.focus();
    if (box.tagName === "TEXTAREA") {
      const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set;
      setter.call(box, "");
      box.dispatchEvent(new Event("input", { bubbles: true }));
    } else {
      document.execCommand("selectAll");
      document.execCommand("delete");
    }
    return { cleared: true };
  };

  const insertText = (box, words) => {
    if (document.execCommand("insertText", false, words)) return;
    box.append(words);
    box.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: words }));
  };

  // Words of several lines, into a contenteditable prompt with their line breaks kept: each line typed,
  // with Shift+Enter between them, as you would. Claude's prompt (ProseMirror) takes the key itself and
  // starts a new line; a box that doesn't gets a line break typed instead.
  const typeLines = (box, words) => {
    words.split("\n").forEach((line, i) => {
      if (i > 0) {
        const key = { key: "Enter", code: "Enter", keyCode: 13, which: 13, shiftKey: true, bubbles: true, cancelable: true };
        const taken = !box.dispatchEvent(new KeyboardEvent("keydown", key));
        box.dispatchEvent(new KeyboardEvent("keyup", key));
        if (!taken && !document.execCommand("insertLineBreak") && !document.execCommand("insertParagraph")) {
          box.append(document.createElement("br"));
        }
      }
      if (line) insertText(box, line);
    });
  };

  // Types `words` at the end of the prompt (after a space, if the prompt has text), as if you had: the
  // words key types its words ("merge", "screenshot", …), and Claude takes it from there. With `andSend`
  // (a words key set to send straight away) it then presses Send, once Claude's page has taken the words
  // in and has its Send button ready. Words of several lines keep their line breaks, and send as one message.
  const type = async (words, andSend) => {
    words = words.replace(/\r\n?/g, "\n");
    await focus();
    const box = prompt();
    const before = text(box);
    const insert = before && !/\s$/.test(box.tagName === "TEXTAREA" ? box.value : box.innerText) ? " " + words : words;
    if (box.tagName === "TEXTAREA") {
      const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set;
      setter.call(box, box.value + insert);
      box.dispatchEvent(new Event("input", { bubbles: true }));
    } else if (insert.includes("\n")) {
      typeLines(box, insert);
    } else {
      insertText(box, insert);
    }
    if (!andSend) return { typed: words };
    if (!(await until(() => !!sendButton(), 2000))) throw new Error("Typed the words, but there's no Send button in the Claude Code tab");
    sendButton().click();
    return { typed: words, sent: true };
  };

  // Puts the cursor at the end of a prompt box.
  const focusBox = (box) => {
    box.focus();
    if (box.tagName === "TEXTAREA") {
      box.setSelectionRange(box.value.length, box.value.length);
    } else {
      const range = document.createRange();
      range.selectNodeContents(box);
      range.collapse(false);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
    }
  };

  // Puts the cursor at the end of the prompt.
  const focus = async () => {
    const box = prompt();
    if (!box) throw new Error("No prompt box in the Claude Code tab");
    focusBox(box);
    return { focused: true };
  };

  // Claude's list of threads, in the order they show, as { el: what to click, ids, marked }. In a project,
  // the Threads panel's list: rows (data-testid="overview-thread-row", data-home-card="cmsg_…") under
  // headings such as Working and Resolved, top to bottom, each with its title link
  // (a[data-home-title]). That list is only on the page while the panel shows it, not while it shows a
  // thread (see thread()). Without it, the orchestrator's chat's line for each thread it started
  // (data-testid="project-thread-line", data-thread-root="cmsg_…"), whose name is a button. Outside a
  // project, the side menu's sessions (links).
  const ids = (url) => new Set(url.match(/\b(?:session|cmsg)_[A-Za-z0-9]+/g) || []);
  const projectHome = () => (location.href.match(/^(.*\/code\/project\/[^/?#]+)/) || [])[1];
  const panelRows = () => {
    const seen = new Set();
    return [...document.querySelectorAll('[data-testid="overview-thread-row"][data-home-card]')]
      .filter((row) => visible(row) && !seen.has(row.dataset.homeCard) && seen.add(row.dataset.homeCard))
      .map((row) => ({ el: row.querySelector("a[data-home-title]") || row.querySelector("a[href]") || row, ids: new Set([row.dataset.homeCard]), marked: false }));
  };
  const threads = () => {
    const rows = panelRows();
    if (rows.length > 0) return rows;

    const seen = new Set();
    const lines = [...document.querySelectorAll('[data-testid="project-thread-line"][data-thread-root]')]
      .filter((line) => visible(line) && !seen.has(line.dataset.threadRoot) && seen.add(line.dataset.threadRoot))
      .map((line) => {
        const el = line.querySelector('[role="button"], button, a[href]') || line;
        return { el, ids: new Set([line.dataset.threadRoot]), marked: el.getAttribute("aria-current") === "true" };
      });
    if (lines.length > 0) return lines;

    return [...document.querySelectorAll("a[href]")]
      .filter((a) => visible(a) && /\/code\/(session_\w+|project\/[^#]*[?&]thread=)/.test(a.href) && !seen.has(a.href) && seen.add(a.href))
      .map((a) => ({ el: a, ids: ids(a.href), marked: a.getAttribute("aria-current") === "page" }));
  };
  // The open thread: the one whose id is in `url` (the address), else the one marked current. -1 when none is.
  const current = (list, url = location.href) => {
    const here = ids(url);
    const byId = list.findIndex((t) => [...t.ids].some((id) => here.has(id)));
    return byId >= 0 ? byId : list.findIndex((t) => t.marked);
  };

  // Opens the thread `step` places down Claude's list (-1: the one above). With none open, the first.
  // While the side panel shows a thread, the panel's list isn't on the page, so this goes back to it
  // ("Back to Threads"), as you would, to walk it in the order it shows; at the end of the list it opens
  // the thread again rather than leave you on the list.
  const thread = async (step) => {
    const here = location.href;
    const back = document.querySelector('[aria-label="Back to Threads"]');
    if (panelRows().length === 0 && back && visible(back)) {
      back.click();
      await until(() => panelRows().length > 0, 2000);
    }
    const list = threads();
    if (list.length === 0) throw new Error("No thread list in the Claude Code tab");
    const at = current(list, here);
    const target = at < 0 ? list[0] : list[at + step];
    if (!target) {
      if (back && at >= 0) list[at].el.click();
      throw new Error(step > 0 ? "This is the last thread" : "This is the first thread");
    }
    target.el.click();
    // Its name: a thread line's button also holds its status ("Resolved", "Step 3 of 5: …") on a line of its own.
    return { thread: (target.el.getAttribute("aria-label") || target.el.innerText || label(target.el)).trim().split("\n")[0].trim() };
  };

  // Puts the cursor in the orchestrator's prompt box (the project chat's, where the project's threads
  // start), so the keys that follow act there: on a project's page it's the first prompt box, before the
  // open thread's. Pressed again, with the cursor there already, it goes back to the open thread's box
  // (the last one), when there is one. Nothing is opened or closed.
  const orchestrator = async () => {
    if (!projectHome()) throw new Error("This Claude Code tab isn't in a project");
    const all = [...document.querySelectorAll(BOX)].filter(visible);
    if (all.length === 0) throw new Error("No prompt box in the Claude Code tab");
    const back = all.length > 1 && prompt() === all[0];
    const box = back ? all[all.length - 1] : all[0];
    focusBox(box);
    lastBox = box;
    return { orchestrator: !back };
  };

  // Claude's side panel, beside the orchestrator's chat: it has a Threads tab (the project's threads, or
  // the open one) and others, a button that hides it, and, once hidden, one that shows it again (Ctrl+.
  // does both).
  const SIDE = /\bside (panel|pane)\b/i;
  const sideButton = (verb) => buttons().find((b) => SIDE.test(label(b)) && verb.test(label(b)));
  // Its label starts with an icon glyph ("\ue18c Threads"), so the word is matched on its own.
  const threadsTab = () =>
    [...document.querySelectorAll('[role="tab"]')].find((t) => visible(t) && (/tabthreads$/.test(t.id) || /^[^A-Za-z]*threads\b/i.test(label(t))));

  // Shows the project's list of threads in Claude's side panel: shows the panel if it's hidden, picks its
  // Threads tab, and, when that tab has a thread open, goes back to the list ("Back to Threads"),
  // remembering the thread. Pressed again with the list showing, it opens that thread again; with none
  // to go back to, it hides the panel. { threads: true } when the list ends up showing.
  const FROM = "clawswapThreadsFrom";
  const listShowing = () => {
    const list = document.querySelector('[data-overview-tab="threads"]');
    return panelRows().length > 0 || !!(list && visible(list));
  };
  const backToThreads = () => [...document.querySelectorAll('[aria-label="Back to Threads"]')].find(visible);
  const threads_panel = async () => {
    if (threadsTab() && threadsTab().getAttribute("aria-selected") === "true" && listShowing()) {
      const from = sessionStorage.getItem(FROM);
      sessionStorage.removeItem(FROM);
      const row = from && panelRows().find((r) => r.ids.has(from));
      if (row) {
        row.el.click();
        return { threads: false, thread: label(row.el).split("\n")[0].trim() };
      }
      const hide = sideButton(/\b(hide|close|collapse)\b/i);
      if (hide) {
        hide.click();
        await until(() => !threadsTab(), 2000);
      }
      return { threads: false };
    }

    if (!threadsTab()) {
      const show = sideButton(/\b(show|open)\b/i);
      if (show) show.click();
      else document.body.dispatchEvent(new KeyboardEvent("keydown", { key: ".", code: "Period", ctrlKey: true, bubbles: true, cancelable: true }));
      if (!(await until(() => !!threadsTab(), 2000))) throw new Error("Couldn't open the side panel in the Claude Code tab");
    }
    const tab = threadsTab();
    if (tab.getAttribute("aria-selected") !== "true") {
      tab.click();
      await until(() => threadsTab() && threadsTab().getAttribute("aria-selected") === "true", 2000);
    }
    await until(() => listShowing() || !!backToThreads(), 1500);
    const back = backToThreads();
    if (back && !listShowing()) {
      const open = (location.href.match(/[?&]thread=(cmsg_[A-Za-z0-9]+)/) || [])[1];
      if (open) sessionStorage.setItem(FROM, open);
      back.click();
      await until(listShowing, 2000);
    }
    return { threads: listShowing() };
  };

  window.clawswapPage = { voice, send, clear, type, focus, thread, orchestrator, threads_panel, listening: async () => listening() };

  if (typeof browser !== "undefined" && browser.runtime && browser.runtime.onMessage) {
    browser.runtime.onMessage.addListener((message) => {
      if (!message || !(message.clawswap in window.clawswapPage)) return undefined;
      return window.clawswapPage[message.clawswap](...(message.args || []));
    });
  }
})();

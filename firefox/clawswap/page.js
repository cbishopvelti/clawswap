// What clawswap's Claude Code keys do in the Claude Code tab. background.js injects this and calls one
// function at a time by message; each answers an object, or throws an Error saying why it couldn't.
// Claude's buttons are found by their labels (aria-label, title or text), not by class names, which change.

(() => {
  if (window.clawswapPage) return;

  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const visible = (el) => el.getClientRects().length > 0;
  const label = (el) => (el.getAttribute("aria-label") || el.getAttribute("title") || el.textContent || "").trim();
  const buttons = () =>
    [...document.querySelectorAll('button, [role="button"]')].filter(
      (b) => visible(b) && !b.disabled && b.getAttribute("aria-disabled") !== "true"
    );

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
  // composer's), else the first on the page.
  const near = (test) => {
    const box = prompt();
    const all = buttons().filter(test);
    for (let el = box && box.parentElement; el; el = el.parentElement) {
      const found = all.find((b) => el.contains(b));
      if (found) return found;
    }
    return all[0];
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
  const send = async () => {
    const button = near((b) => /^send\b/i.test(label(b)));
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

  // Types `words` at the end of the prompt (after a space, if the prompt has text), as if you had: the
  // Screenshot key types "screenshot", and Claude takes it from there.
  const type = async (words) => {
    await focus();
    const box = prompt();
    const before = text(box);
    const insert = before && !/\s$/.test(box.tagName === "TEXTAREA" ? box.value : box.innerText) ? " " + words : words;
    if (box.tagName === "TEXTAREA") {
      const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set;
      setter.call(box, box.value + insert);
      box.dispatchEvent(new Event("input", { bubbles: true }));
    } else if (!document.execCommand("insertText", false, insert)) {
      box.append(insert);
      box.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: insert }));
    }
    return { typed: words };
  };

  const click_merge = async () => {
    const button = buttons().find((b) => /^merge\b/i.test(label(b)));
    if (!button) throw new Error("No PR found for this session, and the page shows no Merge button");
    button.click();
    return { clicked: label(button) };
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

  // Claude's list of threads, in the order they show, and which of them is open (the one whose ids are in
  // the address, or marked current). In a project, the project's own threads: its links with a thread in
  // them, from the list that has most of them (not the side menu, which can list a few of them among other
  // sessions). Elsewhere, the side menu's sessions.
  const ids = (url) => new Set(url.match(/\b(?:session|cmsg)_[A-Za-z0-9]+/g) || []);
  const projectHome = () => (location.href.match(/^(.*\/code\/project\/[^/?#]+)/) || [])[1];
  const links = (test) => {
    const seen = new Set();
    return [...document.querySelectorAll("a[href]")].filter((a) => {
      if (!visible(a) || seen.has(a.href) || !test(a.href)) return false;
      seen.add(a.href);
      return true;
    });
  };
  const LIST = 'ul, ol, [role="list"], [role="listbox"], nav, aside, section';
  const threads = () => {
    const home = projectHome();
    if (home) {
      const own = [...document.querySelectorAll("a[href]")].filter(
        (a) => visible(a) && a.href.replace(/[?#].*$/, "") === home && /[?&]thread=/.test(a.href)
      );
      if (own.length > 0) {
        const counts = new Map();
        for (const a of own) counts.set(a.closest(LIST), (counts.get(a.closest(LIST)) || 0) + 1);
        const [list] = [...counts.entries()].sort((x, y) => y[1] - x[1])[0];
        const seen = new Set();
        return own.filter((a) => a.closest(LIST) === list && !seen.has(a.href) && seen.add(a.href));
      }
    }
    return links((href) => /\/code\/(session_\w+|project\/[^#]*[?&]thread=)/.test(href));
  };
  const current = (list) => {
    const here = ids(location.href);
    const byId = list.findIndex((a) => [...ids(a.href)].some((id) => here.has(id)));
    return byId >= 0 ? byId : list.findIndex((a) => a.getAttribute("aria-current") === "page");
  };

  // Opens the thread `step` places down Claude's list (-1: the one above). With none open, the first.
  const thread = async (step) => {
    const list = threads();
    if (list.length === 0) throw new Error("No thread list in the Claude Code tab");
    const at = current(list);
    const target = at < 0 ? list[0] : list[at + step];
    if (!target) throw new Error(step > 0 ? "This is the last thread" : "This is the first thread");
    target.click();
    return { thread: label(target) };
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

  window.clawswapPage = { voice, send, clear, type, click_merge, focus, thread, orchestrator, listening: async () => listening() };

  if (typeof browser !== "undefined" && browser.runtime && browser.runtime.onMessage) {
    browser.runtime.onMessage.addListener((message) => {
      if (!message || !(message.clawswap in window.clawswapPage)) return undefined;
      return window.clawswapPage[message.clawswap](...(message.args || []));
    });
  }
})();

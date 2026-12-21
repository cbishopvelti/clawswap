// The extension's one setting: the clawswap daemon's address (background.js follows a change at once).
const input = document.getElementById("daemon");
browser.storage.local.get("daemon").then((stored) => (input.value = stored.daemon || ""));
input.addEventListener("change", () => browser.storage.local.set({ daemon: input.value.trim() }));

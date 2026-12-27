// Vimium C has no view of its marks and no extension can read another's
// storage, so a native host reads them from the profile on disk. Vimium C calls
// this with its sendToExtension command, and for a jump it goes on to wait for
// the letter.
const VIMIUM = ["vimium-c@gdh1995.cn", "hfjbmagddngcpeloejdejnfgbamkjaeg"];
const HOST = "vim_marks";
const api = globalThis.browser ?? chrome;

// Tells the host whose marks to read. Firefox gives an extension another uuid in
// each profile. Chrome uses one id everywhere, so there a uuid is made up once
// and kept in storage, where the host finds it.
async function profileId() {
  const { protocol, host } = new URL(api.runtime.getURL(""));
  if (protocol === "moz-extension:") return host;
  const { uuid = crypto.randomUUID() } = await api.storage.local.get("uuid");
  await api.storage.local.set({ uuid });
  return uuid;
}

async function ask(request) {
  return api.runtime.sendNativeMessage(HOST, { uuid: await profileId(), ...request });
}

async function readMarks() {
  return (await ask({})).marks;
}

async function open(mode) {
  const [tab] = await api.tabs.query({ active: true, lastFocusedWindow: true });
  // The panel goes in before the marks are read, so it can notice a jump that
  // was faster than the read and stay closed.
  const target = { tabId: tab.id };
  await api.scripting.executeScript({ target, func: (wanted) => { window.vimMarksMode = wanted; }, args: [mode] });
  await api.scripting.executeScript({ target, files: ["panel.js"] });
  const shown = mode === "pins" ? await readPins() : await marksFor(tab);
  // After a jump that beat the read, the panel has closed and nobody listens.
  await api.tabs.sendMessage(tab.id, { marks: shown }).catch(() => {});
}

// Firefox lets no extension open a local file.
async function readPins() {
  const { pins } = await ask({ pins: true });
  return api.runtime.getURL("").startsWith("moz-") ? pins.filter(({ url }) => !url.startsWith("file:")) : pins;
}

async function marksFor(tab) {
  const marks = await readMarks();
  const page = tab.url.split("#")[0];
  // History on disk lags behind, so a page opened a moment ago is named by its tab.
  const titles = new Map((await api.tabs.query({})).map(({ url, title }) => [url, title]));
  const { spots = [] } = await api.storage.local.get("spots");
  const descriptions = new Map(spots.map(({ key, text, description }) => [key, description || text]));
  return marks
    .filter((mark) => !mark.local || mark.url === page)
    .map((mark) => {
      const { url, x, y } = mark;
      const key = `${url.split("#")[0]}|${x},${y}`;
      const artifact = /^https?:\/\/(?:[^./]+\.)?frame\.claudeusercontent\.com\/_f\//i.test(url);
      return {
        ...mark,
        title: mark.title || titles.get(url) || (artifact ? "Claude artifact" : ""),
        description: descriptions.get(key) || "",
      };
    });
}

async function openPin(url) {
  const page = url.split("#")[0];
  const there = (await api.tabs.query({})).find((tab) => tab.url?.split("#")[0] === page);
  if (!there) return api.tabs.create({ url });
  await api.tabs.update(there.id, { active: true });
  return api.windows.update(there.windowId, { focused: true });
}

// From the panel: the pin to open or the mark to forget. From any page: where a
// mark was just set.
api.runtime.onMessage.addListener(({ pins, forget, made }) => {
  const work = pins ? openPin(pins.url) : ask(forget ? { forget } : { made });
  work.catch((error) => console.error("vim marks:", error));
});

api.runtime.onMessageExternal.addListener((message, sender, respond) => {
  if (!VIMIUM.includes(sender.id)) return;
  const { data } = message;
  expecting = data === "list";
  open(data).catch((error) => console.error("vim marks:", error));
  // Answered at once: Vimium C starts waiting for the letter on this reply.
  respond(true);
});

// Vimium C 2.13.3 scrolls a page it has to reopen before that page exists, so it
// stays at the top. It does write the new tab into the mark, which says which
// mark was meant even when several share a page.
let expecting = false;
let opened = null;

api.tabs.onCreated.addListener((tab) => {
  if (!expecting) return;
  expecting = false;
  opened = tab.id;
});

api.tabs.onUpdated.addListener(async (id, change, tab) => {
  if (id !== opened || change.status !== "complete" || tab.url === "about:blank") return;
  opened = null;
  const mark = await markOpenedIn(id, tab.url.split("#")[0]);
  if (mark && (mark.x || mark.y)) await api.tabs.sendMessage(id, { land: [mark.x, mark.y] });
});

// Vimium C writes the tab at about the time the page finishes loading, so read
// again until it is there. A page without a mark was opened by something else.
async function markOpenedIn(id, page) {
  for (let tries = 0; tries < 8; tries++) {
    const marks = (await readMarks()).filter((mark) => !mark.local && mark.url.split("#")[0] === page);
    const mark = marks.find((each) => each.tab === id);
    if (mark || !marks.length) return mark;
    await new Promise((done) => setTimeout(done, 150));
  }
  return undefined;
}

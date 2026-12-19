// Vimium C has no view of its marks and no extension can read another's
// storage, so a native host reads them from the profile on disk. Vimium C calls
// this with its sendToExtension command and goes on to wait for the letter.
const VIMIUM = "vimium-c@gdh1995.cn";
const HOST = "vim_marks";

// Each profile gives an extension its own uuid, which tells the host whose marks
// to read.
async function readMarks() {
  const uuid = new URL(browser.runtime.getURL("")).host;
  return (await browser.runtime.sendNativeMessage(HOST, { uuid })).marks;
}

async function list() {
  const [tab] = await browser.tabs.query({ active: true, lastFocusedWindow: true });
  // The panel goes in before the marks are read, so it can notice a jump that
  // was faster than the read and stay closed.
  await browser.tabs.executeScript(tab.id, { file: "panel.js" });
  const marks = await readMarks();
  const page = tab.url.split("#")[0];
  // History on disk lags behind, so a page opened a moment ago is named by its tab.
  const titles = new Map((await browser.tabs.query({})).map(({ url, title }) => [url, title]));
  const shown = marks
    .filter((mark) => !mark.local || mark.url === page)
    .map((mark) => ({ ...mark, title: mark.title || titles.get(mark.url) || "" }));
  // After a jump that beat the read, the panel has closed and nobody listens.
  await browser.tabs.sendMessage(tab.id, { marks: shown }).catch(() => {});
}

browser.runtime.onMessageExternal.addListener((message, sender) => {
  if (sender.id !== VIMIUM) return undefined;
  expecting = true;
  list().catch((error) => console.error("vim marks:", error));
  // Answered at once: Vimium C starts waiting for the letter on this reply.
  return Promise.resolve(true);
});

// Vimium C 2.13.3 scrolls a page it has to reopen before that page exists, so it
// stays at the top. It does write the new tab into the mark, which says which
// mark was meant even when several share a page.
let expecting = false;
let opened = null;

browser.tabs.onCreated.addListener((tab) => {
  if (!expecting) return;
  expecting = false;
  opened = tab.id;
});

browser.tabs.onUpdated.addListener(async (id, change, tab) => {
  if (id !== opened || change.status !== "complete" || tab.url === "about:blank") return;
  opened = null;
  const mark = await markOpenedIn(id, tab.url.split("#")[0]);
  if (mark && (mark.x || mark.y)) await browser.tabs.sendMessage(id, { land: [mark.x, mark.y] });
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

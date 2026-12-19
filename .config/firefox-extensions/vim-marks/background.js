// Vimium C has no view of its marks and no extension can read another's
// storage, so a native host reads them from the profile on disk. Vimium C calls
// this with its sendToExtension command and goes on to wait for the letter.
const VIMIUM = "vimium-c@gdh1995.cn";
const HOST = "vim_marks";

async function list() {
  const [tab] = await browser.tabs.query({ active: true, lastFocusedWindow: true });
  // The panel goes in before the marks are read, so it can notice a jump that
  // was faster than the read and stay closed.
  await browser.tabs.executeScript(tab.id, { file: "panel.js" });
  // Each profile gives an extension its own uuid, which tells the host whose
  // marks to read.
  const uuid = new URL(browser.runtime.getURL("")).host;
  const { marks } = await browser.runtime.sendNativeMessage(HOST, { uuid });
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
  list().catch((error) => console.error("vim marks:", error));
  // Answered at once: Vimium C starts waiting for the letter on this reply.
  return Promise.resolve(true);
});

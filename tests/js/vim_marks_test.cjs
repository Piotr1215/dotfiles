const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const test = require("node:test");
const { runInNewContext } = require("node:vm");

const folder = join(__dirname, "../../.config/vim-marks");
const load = (file, globals) => runInNewContext(readFileSync(join(folder, file), "utf8"), globals);
const url = "https://example.frame.claudeusercontent.com/_f/demo";
const event = { addListener() {} };

test("the picker uses saved text for each position and labels untitled Claude artifacts", async () => {
  const marks = [10, 20, 30].map((y) => ({ url, x: 0, y, title: "", local: false }));
  marks.push({ url: `${url}#elsewhere`, x: 0, y: 40, title: "A real title", local: false });
  const storage = {
    uuid: "profile",
    spots: [
      { key: `${url}|0,10`, text: "Selection saved by an older version" },
      { key: `${url}|0,20`, text: "", description: "Visible line" },
      { key: `${url}|0,40`, text: "", description: "Another line" },
    ],
  };
  const globals = {
    URL,
    crypto: { randomUUID: () => "new-uuid" },
    browser: {
      runtime: {
        onMessage: event,
        onMessageExternal: event,
        getURL: () => "chrome-extension://fixture/",
        sendNativeMessage: async () => ({ marks }),
      },
      storage: { local: { get: async (key) => ({ [key]: storage[key] }), set: async () => {} } },
      tabs: { query: async () => [], onCreated: event, onUpdated: event },
    },
  };
  load("background.js", globals);
  const shown = await globals.marksFor({ url: "https://example.com/" });
  assert.deepEqual(Array.from(shown, ({ title, description }) => [title, description]), [
    ["Claude artifact", "Selection saved by an older version"],
    ["Claude artifact", "Visible line"],
    ["Claude artifact", ""],
    ["A real title", "Another line"],
  ]);
});

function iframeMarks() {
  const listeners = new Map();
  const storage = { spots: [] };
  const scroller = { scrollLeft: 0, scrollTop: 140 };
  const globals = {
    window: { top: {}, addEventListener: (name, handler) => listeners.set(name, handler) },
    document: { scrollingElement: scroller },
    location: { href: `${url}#fragment` },
    setTimeout: (callback) => callback(),
    getSelection: () => "",
    browser: {
      extension: { inIncognitoContext: false },
      runtime: { sendMessage() {} },
      storage: { local: { get: async () => storage, set: async (data) => Object.assign(storage, data) } },
    },
  };
  load("landing.js", globals);
  globals.firstText = () => "Text on screen";
  const markEvent = (textContent) => listeners.get("vimiumMark")({ relatedTarget: { textContent, dataset: {} } });
  return { globals, listeners, markEvent, scroller, storage };
}

test("setting an iframe mark saves an excerpt at that position", async () => {
  const { globals, listeners, markEvent, scroller, storage } = iframeMarks();
  globals.getSelection = () => "Selected\nwords";
  const createMark = () => markEvent("");
  await createMark();
  globals.getSelection = () => "";
  scroller.scrollTop = 300;
  await createMark();
  assert.deepEqual(Array.from(storage.spots, ({ key, text, description }) => [key, text, description]), [
    [`${url}|0,140`, "Selected\nwords", "Selected words"],
    [`${url}|0,300`, "", "Text on screen"],
  ]);
  assert.equal(listeners.has("keydown"), false);
});

test("jumping to an older iframe mark fills the excerpt once the page reaches it", async () => {
  const { globals, markEvent, scroller, storage } = iframeMarks();
  await markEvent("0,300");
  assert.equal(storage.spots.length, 0);

  scroller.scrollTop = 300;
  await markEvent("0,300");
  assert.equal(storage.spots[0].key, `${url}|0,300`);
  assert.equal(storage.spots[0].description, "Text on screen");

  globals.firstText = () => "Changed text";
  await markEvent("0,300");
  assert.equal(storage.spots[0].description, "Text on screen");
});

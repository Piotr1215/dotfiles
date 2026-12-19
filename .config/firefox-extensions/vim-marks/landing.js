// Vimium C keeps a scroll position for a mark and nothing else, so after a jump
// the place itself has to be found again by eye. This remembers the text that
// was selected when a mark was set and lights it up on arrival, or else the first
// text on the screen.
const FLASH_MS = 2000;
const ARRIVE_MS = 4000;
const REMEMBERED = 200;

const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const spotKey = (x, y) => `${location.href.split("#")[0]}|${x},${y}`;

// Vimium C sends this event to the page with an empty element when it asks for
// the current position, and with "x,y" in it just before it scrolls there.
window.addEventListener("vimiumMark", async (event) => {
  const place = event.relatedTarget?.textContent;
  if (!place) return remember();
  const [x, y] = place.split(",").map(Number);
  await sleep(150);
  return flash(x, y);
}, true);

// A page that Vimium C had to reopen is left at the top, so the background
// script sends the position here once the page has loaded.
browser.runtime.onMessage.addListener(({ land }) => {
  if (land) arrive(...land);
});

async function remember() {
  const text = getSelection().toString().trim();
  if (text.length < 2 || browser.extension.inIncognitoContext) return;
  const key = spotKey(scrollX | 0, scrollY | 0);
  const { spots = [] } = await browser.storage.local.get("spots");
  const kept = spots.filter((spot) => spot.key !== key).slice(1 - REMEMBERED);
  await browser.storage.local.set({ spots: [...kept, { key, text: text.slice(0, 2000) }] });
}

// Pages grow and move while they load, so hold the position until it has stayed
// put for a moment. Any touch from the reader ends it.
async function arrive(x, y) {
  const touched = new AbortController();
  for (const name of ["wheel", "mousedown", "keydown", "touchstart"]) {
    addEventListener(name, () => touched.abort(), { capture: true, signal: touched.signal });
  }
  const end = Date.now() + ARRIVE_MS;
  for (let steady = 0; steady < 4 && Date.now() < end && !touched.signal.aborted; ) {
    steady = Math.abs(scrollY - y) < 2 ? steady + 1 : 0;
    if (!steady) scrollTo({ left: x, top: y, behavior: "instant" });
    await sleep(100);
  }
  if (touched.signal.aborted) return;
  touched.abort();
  await flash(x, y);
}

async function flash(x, y) {
  const { spots = [] } = await browser.storage.local.get("spots");
  const spot = spots.find(({ key }) => key === spotKey(x, y));
  const marked = spot && findText(spot.text);
  const range = marked || firstText();
  if (range) light(range, Boolean(marked));
}

function textNodes() {
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, (node) =>
    /\S/.test(node.data) && !node.parentElement.closest("script,style,noscript")
      ? NodeFilter.FILTER_ACCEPT
      : NodeFilter.FILTER_REJECT);
  const nodes = [];
  while (walker.nextNode()) nodes.push(walker.currentNode);
  return nodes;
}

// The selected text again, compared without spaces because a selection adds line
// breaks the page does not hold. Of several matches the nearest to the screen.
function findText(text) {
  const wanted = text.replace(/\s+/g, "");
  const nodes = textNodes();
  const starts = [];
  let page = "";
  for (const node of nodes) {
    starts.push(page.length);
    page += node.data.replace(/\s+/g, "");
  }
  const point = (index) => {
    let at = starts.findLastIndex((start) => start <= index);
    let left = index - starts[at];
    const { data } = nodes[at];
    let offset = 0;
    while (/\s/.test(data[offset]) || left--) offset++;
    return [nodes[at], offset];
  };
  let best = null;
  let nearest = Infinity;
  for (let from = page.indexOf(wanted), tries = 0; from >= 0 && tries < 50; from = page.indexOf(wanted, from + 1), tries++) {
    const range = document.createRange();
    const [last, offset] = point(from + wanted.length - 1);
    range.setStart(...point(from));
    range.setEnd(last, offset + 1);
    const distance = Math.abs(range.getBoundingClientRect().top - innerHeight / 2);
    if (distance < nearest) [best, nearest] = [range, distance];
  }
  return best;
}

// The topmost text that scrolls with the page and that nothing covers, so a
// fixed header does not count.
function firstText() {
  let best = null;
  let top = innerHeight;
  for (const node of textNodes()) {
    const range = document.createRange();
    range.selectNodeContents(node);
    const line = [...range.getClientRects()].find((rect) => rect.top >= 0 && rect.width > 20);
    if (!line || line.top >= top) continue;
    const hit = document.elementFromPoint(line.left + line.width / 2, line.top + line.height / 2);
    if (!hit || !node.parentElement.contains(hit) || isPinned(node.parentElement)) continue;
    top = line.top;
    best = range;
  }
  return best;
}

function isPinned(element) {
  for (let at = element; at; at = at.parentElement) {
    if (["fixed", "sticky"].includes(getComputedStyle(at).position)) return true;
  }
  return false;
}

// Selected text stays lit until a click, as a link to highlighted text does. A
// line that only stands for the place goes out by itself.
function light(range, stays) {
  clearTimeout(light.timer);
  CSS.highlights.set("vim-mark", new Highlight(range));
  if (!stays) light.timer = setTimeout(() => CSS.highlights.delete("vim-mark"), FLASH_MS);
}

window.addEventListener("mousedown", () => CSS.highlights.delete("vim-mark"), true);

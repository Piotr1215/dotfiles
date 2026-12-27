// Vimium C keeps a scroll position for a mark and nothing else, so after a jump
// the place itself has to be found again by eye. Remember the selected text or
// a visible excerpt. A jump to an older mark can supply its missing excerpt.
const api = globalThis.browser ?? chrome;
const topFrame = window === window.top;
const FLASH_MS = 2000;
const ARRIVE_MS = 8000;
const REMEMBERED = 200;

// The panel takes its letters here, ahead of the page: this runs before any of
// the page's own scripts, so their shortcuts never see them.
if (topFrame) window.addEventListener("keydown", (event) => window.vimMarksKey?.(event), true);

const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const spotKey = (x, y) => `${location.href.split("#")[0]}|${x},${y}`;

// Vimium C sends this event to the page with an empty element when it asks for
// the current position, and with "x,y" in it just before it scrolls there.
// It takes a position written there in place of its own.
window.addEventListener("vimiumMark", async (event) => {
  if (!event.relatedTarget) return;
  const place = event.relatedTarget.textContent;
  const box = topFrame ? scroller() : document.scrollingElement;
  if (!box) return;
  if (!place) {
    const [x, y] = [box.scrollLeft | 0, box.scrollTop | 0];
    if (box !== document.scrollingElement) event.relatedTarget.textContent = `${x},${y}`;
    // Only a mark for every page comes without this flag. Setting one again
    // brings it back to the list after it was deleted there.
    if (!("local" in event.relatedTarget.dataset)) api.runtime.sendMessage({ made: { url: location.href, x, y } });
    return remember(x, y);
  }
  const [x, y] = place.split(",").map(Number);
  if (box !== document.scrollingElement) box.scrollTo({ left: x, top: y, behavior: "instant" });
  // Smooth scrolling is still on its way here, so wait until the page stands.
  for (let before = -1, tries = 0; tries < 20 && before !== box.scrollTop; tries++) {
    before = box.scrollTop;
    await sleep(100);
  }
  return flash(x, y);
}, true);

// What a mark's position is measured in. Apps such as Linear keep the page still
// and scroll a box inside it: there it is the box in the middle of the screen.
function scroller() {
  const page = document.scrollingElement ?? document.documentElement;
  const scrolls = (at, modes) =>
    at.scrollHeight > at.clientHeight + 1 && modes.includes(getComputedStyle(at).overflowY);
  const still = [document.documentElement, document.body].some((at) => at && getComputedStyle(at).overflowY === "hidden");
  if (!still && page.scrollHeight > page.clientHeight + 1) return page;
  let at = document.elementFromPoint(innerWidth / 2, innerHeight / 2);
  while (at && !scrolls(at, ["auto", "scroll", "overlay"])) at = at.parentElement;
  return at ?? page;
}

// A page that Vimium C had to reopen is left at the top, so the background
// script sends the position here once the page has loaded.
if (topFrame) {
  api.runtime.onMessage.addListener(({ land }) => {
    if (land) arrive(...land);
  });
}

async function remember(x, y) {
  if (api.extension.inIncognitoContext) return;
  const text = getSelection().toString().trim();
  const key = spotKey(x, y);
  const { spots = [] } = await api.storage.local.get("spots");
  return saveSpot(spots, key, text, text || firstText()?.toString() || "");
}

async function saveSpot(spots, key, text, excerpt) {
  const description = excerpt.replace(/\s+/g, " ").trim().slice(0, 100);
  if (!description) return;
  const kept = spots.filter((spot) => spot.key !== key).slice(1 - REMEMBERED);
  await api.storage.local.set({ spots: [...kept, { key, text: text.slice(0, 2000), description }] });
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
    const box = scroller();
    steady = Math.abs(box.scrollTop - y) < 2 ? steady + 1 : 0;
    if (!steady) box.scrollTo({ left: x, top: y, behavior: "instant" });
    await sleep(100);
  }
  if (touched.signal.aborted) return;
  touched.abort();
  await flash(x, y);
}

async function flash(x, y) {
  const { spots = [] } = await api.storage.local.get("spots");
  const key = spotKey(x, y);
  const spot = spots.find((each) => each.key === key);
  if (!topFrame && spot) return;
  const marked = spot?.text && findText(spot.text);
  // Lists move on between visits, and then the text counts for more than the place.
  if (marked) {
    const { top, bottom } = marked.getBoundingClientRect();
    if (bottom < 0 || top > innerHeight) marked.startContainer.parentElement.scrollIntoView({ block: "center" });
  }
  const range = marked || firstText();
  if (!range) return;
  if (topFrame) light(range, Boolean(marked));
  if (spot || api.extension.inIncognitoContext) return;
  // Only name a mark if Vimium actually reached its saved position.
  const box = topFrame ? scroller() : document.scrollingElement;
  if (box && Math.abs(box.scrollLeft - x) < 2 && Math.abs(box.scrollTop - y) < 2) {
    await saveSpot(spots, key, "", range.toString());
  }
}

function textNodes(root) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, (node) =>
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
  const nodes = textNodes(document.body);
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
  for (const node of textNodes(scroller())) {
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

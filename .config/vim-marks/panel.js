// One list in the corner of the page, a letter to a row. vimMarksMode says which:
//   list    the marks, while Vimium C waits for the letter. It swallows the
//           letter, so the panel closes on what a jump causes instead: a scroll,
//           or the tab going out of view. Esc causes neither, hence the limit.
//   forget  the marks, and the letter takes one off the list.
//   pins    the links pinned in the link picker, and the letter opens one.
(() => {
  window.vimMarksClose?.();

  const api = globalThis.browser ?? chrome;
  const mode = window.vimMarksMode ?? "list";
  const TITLES = { forget: "delete which mark?", pins: "open which pin?" };
  const LIFETIME = mode === "list" ? 5000 : 20000;
  const events = ["mousedown", "blur", "pagehide", "visibilitychange"];
  if (mode === "list") events.push("scroll", "keydown");
  const box = document.createElement("div");
  const root = box.attachShadow({ mode: "closed" });
  const field = document.createElement("input");
  const focused = document.activeElement;
  const rows = new Map();
  let early = null;
  let done = false;

  function close() {
    clearTimeout(timer);
    for (const name of events) window.removeEventListener(name, close, true);
    window.removeEventListener("keydown", pick, true);
    delete window.vimMarksKey;
    api.runtime.onMessage.removeListener(show);
    box.remove();
    field.remove();
    if (mode !== "list" && focused !== document.body) focused?.focus({ preventScroll: true });
  }

  // Titles come from web pages, so they only ever go in as text.
  function cell(row, text, style) {
    const span = document.createElement("span");
    span.textContent = text;
    span.style.cssText = style;
    row.append(span);
  }

  function show({ marks }) {
    if (!marks) return;
    const panel = document.createElement("div");
    panel.style.cssText =
      "position:fixed;right:16px;bottom:32px;z-index:2147483647;max-width:min(720px,90vw);max-height:80vh;" +
      "overflow:hidden;padding:8px 12px;border:1px solid #bd93f9;border-radius:6px;background:#282a36;" +
      "color:#f8f8f2;font:14px/1.6 monospace;pointer-events:none";
    if (TITLES[mode]) cell(panel, TITLES[mode], `color:${mode === "forget" ? "#ff5555" : "#bd93f9"}`);
    for (const mark of marks) {
      const row = document.createElement("div");
      row.style.cssText = "overflow:hidden;text-overflow:ellipsis;white-space:nowrap";
      cell(row, mark.letter, "display:inline-block;width:2ch;color:#50fa7b;font-weight:bold");
      if (mark.local) cell(row, "(this page) ", "color:#ffb86c;white-space:pre");
      const description = mark.description?.replace(/\s+/g, " ").trim() || "";
      const excerpt = description.length > 72 ? `${description.slice(0, 72).trimEnd()}…` : description;
      if (excerpt) cell(row, `“${excerpt}”  `, "white-space:pre");
      if (mark.title) cell(row, mark.title + "  ", excerpt ? "color:#a7abca;white-space:pre" : "white-space:pre");
      cell(row, mark.url.replace(/^https?:\/\//, ""), "color:#6272a4");
      panel.append(row);
      rows.set(mark.letter, { mark, row });
    }
    if (!marks.length) cell(panel, mode === "pins" ? " none yet" : " no marks yet", "color:#6272a4");
    root.append(panel);
    document.documentElement.append(box);
    if (early) choose(early);
  }

  function choose(letter) {
    const found = rows.get(letter);
    if (!found) return;
    done = true;
    api.runtime.sendMessage({ [mode]: found.mark });
    if (mode === "pins") return close();
    found.row.style.textDecoration = "line-through";
    found.row.style.opacity = 0.5;
    setTimeout(close, 900);
  }

  // A page cannot press a key here: what its scripts send is not trusted.
  function pick(event) {
    if (!event.isTrusted || event.ctrlKey || event.altKey || event.metaKey) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    if (event.key === "Escape") close();
    else if (event.key.length > 1 || done) return;
    else if (rows.size) choose(event.key);
    else early = event.key;
  }

  // Vimium C leaves the keys alone while a text field has the focus. In Chrome it
  // does not see one inside the panel, so this empty one stands beside it.
  if (mode !== "list") {
    field.autocomplete = "off";
    field.style.cssText =
      "all:initial!important;position:fixed!important;right:0!important;bottom:0!important;" +
      "width:1px!important;height:1px!important;opacity:0!important";
    document.documentElement.append(field);
    field.focus({ preventScroll: true });
    window.vimMarksKey = pick;
    window.addEventListener("keydown", pick, true);
  }
  const timer = setTimeout(close, LIFETIME);
  for (const name of events) window.addEventListener(name, close, true);
  api.runtime.onMessage.addListener(show);
  window.vimMarksClose = close;
})();

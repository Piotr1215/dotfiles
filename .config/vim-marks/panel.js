// One list of marks in the corner of the page. Vimium C swallows the letter, so
// the panel cannot see it and closes on what a jump causes instead: a scroll, or
// the tab going out of view. Esc causes neither, so there is a time limit too.
(() => {
  window.vimMarksClose?.();

  const api = globalThis.browser ?? chrome;
  const LIFETIME = 5000;
  const events = ["scroll", "keydown", "mousedown", "blur", "pagehide", "visibilitychange"];
  const box = document.createElement("div");

  function close() {
    clearTimeout(timer);
    for (const name of events) window.removeEventListener(name, close, true);
    api.runtime.onMessage.removeListener(show);
    box.remove();
  }

  // Titles come from web pages, so they only ever go in as text.
  function cell(row, text, style) {
    const span = document.createElement("span");
    span.textContent = text;
    span.style.cssText = style;
    row.append(span);
  }

  function show({ marks }) {
    const root = box.attachShadow({ mode: "closed" });
    const panel = document.createElement("div");
    panel.style.cssText =
      "position:fixed;right:16px;bottom:32px;z-index:2147483647;max-width:min(720px,90vw);max-height:80vh;" +
      "overflow:hidden;padding:8px 12px;border:1px solid #bd93f9;border-radius:6px;background:#282a36;" +
      "color:#f8f8f2;font:14px/1.6 monospace;pointer-events:none";
    for (const mark of marks) {
      const row = document.createElement("div");
      row.style.cssText = "overflow:hidden;text-overflow:ellipsis;white-space:nowrap";
      cell(row, mark.letter, "display:inline-block;width:2ch;color:#50fa7b;font-weight:bold");
      if (mark.local) cell(row, "(this page) ", "color:#ffb86c;white-space:pre");
      if (mark.title) cell(row, mark.title + "  ", "white-space:pre");
      cell(row, mark.url.replace(/^https?:\/\//, ""), "color:#6272a4");
      panel.append(row);
    }
    if (!marks.length) cell(panel, "no marks yet", "color:#6272a4");
    root.append(panel);
    document.documentElement.append(box);
  }

  const timer = setTimeout(close, LIFETIME);
  for (const name of events) window.addEventListener(name, close, true);
  api.runtime.onMessage.addListener(show);
  window.vimMarksClose = close;
})();

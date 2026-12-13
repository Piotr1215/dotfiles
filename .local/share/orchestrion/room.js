const el = (id) => document.getElementById(id);
const library = el("library");
const query = el("query");
const rows = el("rows");
const announce = el("announce");
const photo = document.querySelector(".photo");
const artworkPreview = el("artworkPreview");
const tracks = new Map();
let artwork = {};
let requestedArtwork;
let displayedArtwork;
let results = [];
let selected = 0;
let previewSelection = false;
let hasLibrary = false;
let playState = null;
let archivePick = null;
let detailsOpen = false;
let detailTrack = null;
let detailTimer = null;

const send = (action, value) => {
  window.webkit.messageHandlers.music.postMessage({ action, value });
};

function timeText(seconds) {
  if (!Number.isFinite(seconds)) return "—";
  const whole = Math.max(0, Math.floor(seconds));
  const minutes = Math.floor(whole / 60) % 60;
  const tail = String(whole % 60).padStart(2, "0");
  const hours = Math.floor(whole / 3600);
  return hours
    ? `${hours}:${String(minutes).padStart(2, "0")}:${tail}`
    : `${minutes}:${tail}`;
}

function renderTransport() {
  const track = tracks.get(playState?.id);
  const playing = playState?.paused === false;
  el("title").textContent =
    track?.title || playState?.title || "The listening room";
  el("state").textContent = playState
    ? playing
      ? "Now playing"
      : "Paused"
    : "Ready";
  el("room").classList.toggle(
    "running",
    playing && Number.isFinite(playState?.position),
  );
  el("toggle").disabled = !playState;
  el("toggle").setAttribute("aria-label", playing ? "Pause" : "Resume");
  el("playIcon").setAttribute(
    "d",
    playing ? "M7 5h3.5v14H7zM14 5h3.5v14H14z" : "M7 4v16l13-8z",
  );
  const seeker = el("scrub");
  const duration = playState?.duration || 0;
  const position = playState?.position || 0;
  seeker.disabled = duration <= 0;
  seeker.max = duration || 1;
  if (document.activeElement !== seeker || !seeker.dataset.editing) {
    seeker.value = position;
    el("elapsed").textContent = timeText(playState?.position);
    el("scale").firstElementChild.style.width =
      `${duration ? (100 * position) / duration : 0}%`;
  }
  el("length").textContent = timeText(playState?.duration);
  el("footState").lastElementChild.textContent = playState?.queued
    ? `Queued: ${tracks.get(playState.queued)?.title || "next recording"}`
    : "Repeat this recording";
  if (playState?.queueError) el("notice").textContent = playState.queueError;
}

function renderArchive() {
  const queued = tracks.get(playState?.queued);
  const candidate = tracks.get(archivePick?.id);
  document.querySelector(".archive").hidden = !(queued || candidate);
  el("pickTitle").textContent =
    queued?.title || candidate?.title || "Nothing from the archive today";
  el("reason").textContent = queued
    ? "Starts when the current recording finishes."
    : archivePick?.lastPlayed
      ? `Last played ${archivePick.lastPlayed}.`
      : candidate
        ? "No listen recorded yet."
        : "";
  el("queueBtn").lastElementChild.textContent = queued
    ? "Cancel queued track"
    : playState
      ? "Play after this pass"
      : "Play now";
  el("queueBtn").disabled = !(queued || candidate);
}

function renderArtwork() {
  const track = previewSelection ? results[selected] : null;
  const preview = track?.id !== playState?.id && artwork[track?.id];
  const scene = preview || artwork[playState?.id];
  artworkPreview.hidden = !preview || displayedArtwork !== scene;
  if (!artworkPreview.hidden)
    artworkPreview.textContent = `Artwork preview · ${track.title}`;
  if (scene === requestedArtwork) return;
  requestedArtwork = scene;
  displayedArtwork = undefined;
  photo.style.removeProperty("background-image");
  photo.style.removeProperty("background-position");
  el("cylinder").hidden = false;
  if (!scene) return;

  const image = new Image();
  image.onload = () => {
    if (scene !== requestedArtwork) return;
    photo.style.backgroundImage = `url("${scene.image}")`;
    photo.style.backgroundPosition = scene.position;
    el("cylinder").hidden = true;
    displayedArtwork = scene;
    renderArtwork();
  };
  image.src = scene.image;
}

function showCylinder() {
  const width = photo.clientWidth;
  const height = photo.clientHeight;
  if (!width || !height) return;
  const scale = Math.max(width / 1536, height / 1024);
  const compact = matchMedia("(max-width: 720px)").matches;
  const x = (width - 1536 * scale) * (compact ? 0.62 : 0.5);
  const y = (height - 1024 * scale) * (compact ? 0.5 : 0.42);
  const cylinder = el("cylinder").style;
  cylinder.left = x + 950 * scale + "px";
  cylinder.top = y + 524 * scale + "px";
  cylinder.width = 373 * scale + "px";
  cylinder.height = 85 * scale + "px";
}

function wordScore(queryWord, title) {
  if (title.startsWith(queryWord)) return 0;
  if (title.includes(queryWord)) return 1;
  let index = 0;
  for (const char of title) if (char === queryWord[index]) index++;
  return index === queryWord.length ? 2 : Infinity;
}

function searchResults() {
  const words = query.value
    .trim()
    .toLocaleLowerCase()
    .split(/\s+/)
    .filter(Boolean);
  return [...tracks.values()]
    .map((track) => ({
      track,
      score: words.reduce(
        (score, word) =>
          score + wordScore(word, track.title.toLocaleLowerCase()),
        0,
      ),
    }))
    .filter((match) => Number.isFinite(match.score))
    .sort((a, b) => a.score - b.score)
    .map((match) => match.track);
}

function renderRows(recompute = true) {
  if (!recompute) {
    rows
      .querySelector('[aria-selected="true"]')
      ?.setAttribute("aria-selected", "false");
    const chosen = el("track-" + results[selected]?.id);
    if (chosen) {
      chosen.setAttribute("aria-selected", "true");
      query.setAttribute("aria-activedescendant", chosen.id);
      chosen.scrollIntoView({ block: "nearest" });
      selectedTrack();
    }
    return;
  }
  results = searchResults();
  el("playNow").disabled = !results.length;
  selected = Math.min(selected, Math.max(0, results.length - 1));
  rows.replaceChildren();
  if (!results.length) {
    const note = document.createElement("p");
    note.className = "empty";
    note.textContent = hasLibrary
      ? tracks.size
        ? "No recordings match. Edit your search."
        : "Your library is empty."
      : "Reading library…";
    rows.append(note);
    query.removeAttribute("aria-activedescendant");
    renderArtwork();
    return;
  }
  results.forEach((track, index) => {
    const row = document.createElement("button");
    row.type = "button";
    row.className = "track";
    row.id = "track-" + track.id;
    row.setAttribute("role", "option");
    row.setAttribute("aria-selected", String(index === selected));
    row.tabIndex = -1;
    const star = document.createElement("span");
    star.className = "star";
    star.textContent =
      track.id === playState?.id ? "▶" : track.favourite ? "★" : "";
    star.setAttribute("aria-hidden", "true");
    const name = document.createElement("span");
    name.textContent = track.title;
    name.className = "track-name";
    const time = document.createElement("span");
    time.className = "track-time";
    if (track.id === playState?.id)
      time.textContent = playState.paused ? "Paused" : "Playing";
    row.append(star, name, time);
    row.onmousedown = (event) => event.preventDefault();
    row.onclick = () => {
      selected = index;
      previewSelection = true;
      renderRows(false);
      query.focus();
    };
    row.ondblclick = () => choose(track);
    rows.append(row);
  });
  const chosen = el("track-" + results[selected].id);
  query.setAttribute("aria-activedescendant", chosen.id);
  chosen.scrollIntoView({ block: "nearest" });
  selectedTrack();
}

function selectedTrack() {
  const track = results[selected];
  if (!track) return;
  renderArtwork();
  el("playLabel").textContent =
    track.id === playState?.id ? "Current recording" : "Play now";
  clearTimeout(detailTimer);
  detailTimer = setTimeout(() => {
    if (el("layout").hidden === false) send("detail", track.id);
  }, 140);
}

function openSearch(initial) {
  if (typeof initial === "string") {
    query.value = initial;
    selected = 0;
    previewSelection = Boolean(initial.trim());
  }
  query.focus();
  query.scrollIntoView({ block: "nearest" });
  query.setSelectionRange(query.value.length, query.value.length);
  renderRows();
}

function closeSearch() {
  if (detailsOpen) {
    detailsOpen = false;
    el("detail").hidden = true;
    query.focus();
    return;
  }
  if (query.value) openSearch("");
  else {
    previewSelection = false;
    renderArtwork();
    el("searchBtn").focus();
  }
}

function choose(track) {
  if (track) send("play", track.id);
}

function details(track) {
  if (!track) return;
  detailsOpen = true;
  el("detail").hidden = false;
  el("detailTitle").textContent = track.title;
  el("filename").textContent = track.filename;
  el("detailDuration").textContent = "Reading duration…";
  detailTrack = track.id;
  send("detail", track.id);
  el("detailBack").focus();
}

window.orchestrionUpdate = (state) => {
  if ("artwork" in state) {
    artwork = state.artwork;
    renderArtwork();
  }
  if (state.opening) {
    el("layout").hidden = false;
    el("room").hidden = false;
    library.hidden = false;
    el("footState").hidden = false;
    showCylinder();
    detailsOpen = false;
    el("detail").hidden = true;
    if (state.search || state.typeahead) openSearch(state.typeahead || "");
    else {
      previewSelection = false;
      renderArtwork();
      el("searchBtn").focus();
    }
  }
  if ("library" in state) {
    tracks.clear();
    for (const track of state.library || []) tracks.set(track.id, track);
    hasLibrary = true;
    renderTransport();
    renderArchive();
    renderRows();
  }
  if ("playback" in state) {
    const newTrack = playState?.id !== state.playback?.id;
    const changed =
      newTrack ||
      playState?.paused !== state.playback?.paused;
    playState = state.playback;
    if (newTrack && playState?.id === results[selected]?.id)
      previewSelection = false;
    renderArtwork();
    renderTransport();
    renderArchive();
    if (changed) renderRows();
  }
  if ("suggestion" in state) {
    archivePick = state.suggestion;
    renderArchive();
  }
  if ("chosen" in state) {
    if (state.chosen) {
      el("error").textContent = "";
    } else {
      el("error").textContent =
        "Could not play this recording. Try another track.";
      announce.textContent = el("error").textContent;
    }
  }
  if (detailsOpen && state.detail?.id === detailTrack) {
    el("detailDuration").textContent = state.detail.duration
      ? timeText(state.detail.duration)
      : "Duration unknown";
  }
  if (state.detail) {
    const slot = el("track-" + state.detail.id)?.querySelector(".track-time");
    if (slot && state.detail.duration && !slot.textContent)
      slot.textContent = timeText(state.detail.duration);
  }
  if ("transportError" in state)
    el("notice").textContent = state.transportError;
};

el("toggle").onclick = () => send("toggle");
el("queueBtn").onclick = () => {
  if (playState?.queued) send("cancel-queue");
  else if (archivePick) send(playState ? "enqueue" : "play", archivePick.id);
};
el("searchBtn").onclick = () => openSearch();
el("playNow").onclick = () => choose(results[selected]);
el("close").onclick = el("detailBack").onclick = closeSearch;
query.oninput = () => {
  el("error").textContent = "";
  selected = 0;
  previewSelection = Boolean(query.value.trim());
  renderRows();
};

const scrub = el("scrub");
window.addEventListener("resize", showCylinder);
scrub.oninput = () => {
  scrub.dataset.editing = "1";
  el("elapsed").textContent = timeText(Number(scrub.value));
  el("scale").firstElementChild.style.width =
    `${(100 * Number(scrub.value)) / Number(scrub.max)}%`;
};
scrub.onchange = () => {
  send("seek", Number(scrub.value));
  delete scrub.dataset.editing;
};

function browse(direction) {
  selected = Math.max(0, Math.min(results.length - 1, selected + direction));
  previewSelection = true;
  renderRows(false);
  query.focus();
}

const help = el("keys");
function toggleHelp() {
  if (help.open) help.close();
  else help.showModal();
}
el("shortcutsBtn").onclick = toggleHelp;

const inRoom = (event) =>
  event.target !== query && event.target !== scrub && !detailsOpen;
const inLibrary = () => !detailsOpen;
const shortcuts = [
  [
    "Library",
    [
      [["/"], "Focus search", () => openSearch(), inRoom],
      [
        ["ArrowUp"],
        "Select the previous recording",
        () => browse(-1),
        (event) => inLibrary() && event.target !== scrub,
      ],
      [
        ["ArrowDown"],
        "Select the next recording",
        () => browse(1),
        (event) => inLibrary() && event.target !== scrub,
      ],
      [
        ["Enter"],
        "Play the selected recording",
        () => choose(results[selected]),
        (event) => event.target === query && inLibrary(),
      ],
      [
        ["Ctrl+o"],
        "Show the selected recording’s details",
        () => details(results[selected]),
        inLibrary,
      ],
      [
        ["Ctrl+f"],
        "Star or unstar the selection",
        () => {
          if (results[selected]) send("favourite", results[selected].id);
        },
        inLibrary,
      ],
    ],
  ],
  [
    "Playback",
    [
      [
        ["Space"],
        "Pause or resume while the search field is out of focus",
        () => {
          if (playState) send("toggle");
        },
        inRoom,
      ],
      [
        ["q"],
        "Queue or cancel the archive pick",
        () => el("queueBtn").click(),
        inRoom,
      ],
      [["Ctrl+Alt+Shift+T"], "Pause or resume from any app"],
    ],
  ],
  [
    "Window",
    [
      [["Ctrl+Alt+O"], "Open Orchestrion from any app"],
      [
        ["?", "F1"],
        "Show or close this list",
        toggleHelp,
        (event) => event.key === "F1" || event.target !== query,
      ],
      [
        ["Escape"],
        "Go back one level",
        (event) => {
          if (detailsOpen || event.target === query) closeSearch();
          else send("hide");
        },
      ],
      [
        ["Ctrl+q"],
        "Quit Orchestrion while mpv keeps playing",
        () => send("quit"),
      ],
    ],
  ],
];

const keyLabels = { ArrowUp: "↑", ArrowDown: "↓", Escape: "Esc" };
for (const [group, entries] of shortcuts) {
  const heading = document.createElement("h3");
  heading.textContent = group;
  const list = document.createElement("dl");
  for (const [keys, description] of entries) {
    const term = document.createElement("dt");
    for (const key of keys) {
      const chip = document.createElement("kbd");
      chip.textContent =
        keyLabels[key] ||
        key.replace(
          /^Ctrl\+([a-z])$/,
          (_, letter) => "Ctrl+" + letter.toUpperCase(),
        );
      term.append(chip, " ");
    }
    const definition = document.createElement("dd");
    definition.textContent = description;
    list.append(term, definition);
  }
  el("shortcutGroups").append(heading, list);
}

document.addEventListener("keydown", (event) => {
  if (event.isComposing || event.altKey || event.metaKey) return;
  if (help.open) {
    if (event.key === "?" || event.key === "F1") {
      event.preventDefault();
      toggleHelp();
    }
    return;
  }
  const key = event.ctrlKey
    ? "Ctrl+" + event.key.toLowerCase()
    : event.key === " "
      ? "Space"
      : event.key;
  for (const [, entries] of shortcuts) {
    const match = entries.find(
      ([keys, , action, enabled]) =>
        action && keys.includes(key) && (!enabled || enabled(event)),
    );
    if (match) {
      event.preventDefault();
      match[2](event);
      return;
    }
  }
  if (inRoom(event) && key.length === 1 && !event.ctrlKey) {
    event.preventDefault();
    openSearch(event.key);
  }
});

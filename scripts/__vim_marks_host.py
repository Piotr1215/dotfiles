#!/usr/bin/env python3
"""Native messaging host: the Vimium C marks of the profile that asks, and the
pins of the link picker.

The vim-marks browser extension sends a uuid that only one profile holds:
LibreWolf lists it in prefs.js, and in Chrome the extension keeps it in its own
storage. The reading itself is the link picker's, in __link_candidates.py. Marks
no key can reach are left out: the list is there to be jumped from.
"""

import json
import os
import re
import struct
import sys
import tempfile
from string import ascii_lowercase, ascii_uppercase, digits
from urllib.parse import urlsplit

import __link_candidates as links


def read_message():
    header = sys.stdin.buffer.read(4)
    if len(header) < 4:
        return {}
    return json.loads(sys.stdin.buffer.read(struct.unpack("<I", header)[0]))


def write_message(message):
    data = json.dumps(message).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(data)) + data)
    sys.stdout.buffer.flush()


# Chrome starts a host with the origin of the extension that asks, and Firefox
# with the path of the host manifest.
def holds(profile, uuid):
    origin = urlsplit(sys.argv[1] if len(sys.argv) > 1 else "")
    if origin.scheme == "chrome-extension":
        store = links.read_leveldb(os.path.join(profile, links.CHROME_STORE % origin.netloc))
        return store.get("uuid") == json.dumps(uuid).encode()
    with open(os.path.join(profile, "prefs.js")) as handle:
        return uuid in handle.read()


def write_json(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=os.path.dirname(path), delete=False) as handle:
        json.dump(value, handle, indent=1)
    os.replace(handle.name, path)


# The profile that asks: its tag in the link picker, and its history database.
def profile_of(uuid):
    if not uuid:
        return None, None
    _, profiles = links.load_conf()
    for tag, places in links.history_dbs(profiles):
        try:
            if not holds(os.path.dirname(places), uuid):
                continue
        except FileNotFoundError:
            continue
        return tag, places
    return None, None


def marks_in(places):
    with tempfile.TemporaryDirectory(prefix="vim-marks-") as workdir:
        marks = links.profile_vim_marks(places, workdir, reachable_only=True)
    return [dict(zip(("local", "letter", "title", "url", "x", "y", "tab"), mark)) for mark in marks]


def forget(places, mark):
    path = links.forgotten_path()
    entry = [os.path.dirname(places), *(mark[name] for name in ("local", "letter", "url", "x", "y"))]
    write_json(path, [each for each in links.read_json(path, []) if each != entry] + [entry])


# A mark was set here. Vimium C does not say which letter, so every deleted one
# for this place comes back.
def made(places, mark):
    path = links.forgotten_path()
    entries = links.read_json(path, [])
    place = [mark["url"], mark["x"], mark["y"]]
    kept = [each for each in entries if each[:2] != [os.path.dirname(places), False] or each[3:] != place]
    if len(kept) < len(entries):
        write_json(path, kept)


# Every pin with a letter that stays its own while others come and go, taken
# from its title where one is free. The pins of the profile that asks come first,
# with those that belong to no side in particular; the others say whose they are.
def pins(mine):
    conf, _ = links.load_conf()
    path = os.path.expanduser(
        os.environ.get("LINK_PIN_LETTERS_FILE") or "~/.local/state/link-picker/pin-letters.json"
    )
    rows = [(url, title, owner) for url, title, _, owner in links.load_pins(links.pins_path(conf)) if url]
    pinned = [(url, title) for url, title, _ in rows]
    known = links.read_json(path, {})
    letters = {url: known[url] for url, _ in pinned if url in known}
    # First the titles that can have their own first letter, then the rest.
    for wide in (False, True):
        for url, title in pinned:
            words = re.findall("[a-z]+", title.lower())
            wanted = [word[0] for word in words[: None if wide else 1]]
            if wide:
                wanted += list("".join(words) + ascii_lowercase + digits + ascii_uppercase)
            free = [letter for letter in wanted if letter not in letters.values()]
            if url not in letters and free:
                letters[url] = free[0]
    if letters != known:
        write_json(path, letters)
    own, other = [], []
    for url, title, owner in rows:
        away = mine not in (None, links.DEFAULT_TAG) and owner not in ("", mine)
        if url in letters:
            shown = "#%s %s" % (owner, title) if away else title
            (other if away else own).append({"letter": letters[url], "title": shown, "url": url})
    return own + other


def main():
    message = read_message()
    tag, places = profile_of(message.get("uuid"))
    if message.get("pins"):
        write_message({"pins": pins(tag)})
    elif not places:
        write_message({"marks": []})
    elif "forget" in message:
        forget(places, message["forget"])
        write_message({})
    elif "made" in message:
        made(places, message["made"])
        write_message({})
    else:
        write_message({"marks": marks_in(places)})


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Native messaging host: the Vimium C marks of the profile that asks.

The vim-marks browser extension sends a uuid that only one profile holds:
LibreWolf lists it in prefs.js, and in Chrome the extension keeps it in its own
storage. The reading itself is the link picker's, in __link_candidates.py. Marks
no key can reach are left out: the list is there to be jumped from.
"""

import json
import os
import struct
import sys
import tempfile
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


def marks_for(uuid):
    if not uuid:
        return []
    _, profiles = links.load_conf()
    for _, places in links.history_dbs(profiles):
        try:
            if not holds(os.path.dirname(places), uuid):
                continue
        except FileNotFoundError:
            continue
        with tempfile.TemporaryDirectory(prefix="vim-marks-") as workdir:
            return links.profile_vim_marks(places, workdir, reachable_only=True)
    return []


def main():
    marks = marks_for(read_message().get("uuid"))
    write_message(
        {
            "marks": [
                dict(zip(("local", "letter", "title", "url", "x", "y", "tab"), mark))
                for mark in marks
            ]
        }
    )


if __name__ == "__main__":
    main()

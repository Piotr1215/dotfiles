#!/usr/bin/env python3
"""Native messaging host: the Vimium C marks of the profile that asks.

The vim-marks browser extension sends its own uuid, which Firefox makes up per
profile, and the profile whose prefs.js holds that uuid is the one to read. The
reading itself is the link picker's, in __link_candidates.py. Marks no key can
reach are left out: the list is there to be jumped from.
"""

import json
import os
import struct
import sys
import tempfile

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


def marks_for(uuid):
    _, profiles = links.load_conf()
    for _, places in links.history_dbs(profiles):
        try:
            with open(os.path.join(os.path.dirname(places), "prefs.js")) as handle:
                if not uuid or uuid not in handle.read():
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
                {"local": local, "letter": letter, "title": title, "url": url}
                for local, letter, title, url in marks
            ]
        }
    )


if __name__ == "__main__":
    main()

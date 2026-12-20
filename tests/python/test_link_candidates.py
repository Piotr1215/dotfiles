import json
import os
import re
import shlex
import sqlite3
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).parents[2] / "scripts" / "__link_candidates.py"

SNIPPETS = """
[[Snippets]]
  Description = "Link to Zeta docs"
  Output = ""
  Tag = ["link"]
  command = "xdg-open https://zeta.example.com/docs"

[[Snippets]]
  Description = "Link to Zeta under its other name"
  Output = ""
  Tag = ["link"]
  command = "xdg-open https://zeta.example.com/docs"

[[Snippets]]
  Description = "Link to Alpha anchor"
  Output = ""
  Tag = ["link"]
  command = "xdg-open https://alpha.example.com/page/\\\\#:\\\\~:text\\\\=hit"
"""

# Chrome stores microseconds since 1601-01-01, Firefox since the unix epoch.
CHROME_EPOCH_OFFSET = 11644473600

ANSI = re.compile(r"\x1b\[[0-9;]*m")


# The display column: a pin marker, the title padded to its column, the url
# padded to its column, the tag. Colour codes wrap the url and the tag, so
# every reading of the column strips them first.
def plain(row):
    return ANSI.sub("", row[0])


def title_of(row):
    return plain(row)[2:].split("  ", 1)[0].strip()


def tag_of(row):
    return plain(row).rsplit("  ", 1)[-1].strip()


def titles(rows):
    return [title_of(row) for row in rows]


def firefox_db(path, rows):
    Path(path).unlink(missing_ok=True)
    conn = sqlite3.connect(path)
    conn.execute(
        "create table moz_places "
        "(id integer primary key, url text, title text, last_visit_date integer)"
    )
    conn.executemany(
        "insert into moz_places (url, title, last_visit_date) values (?, ?, ?)",
        [(url, title, int(when * 1000000)) for url, title, when in rows],
    )
    conn.commit()
    conn.close()


# Firefox keeps bookmarks in a table of their own, each pointing at a
# moz_places row. A bookmark never visited still has one, with no visit date,
# so it belongs to the bookmarks and not to history.
def bookmark_table(path, rows):
    conn = sqlite3.connect(path)
    conn.execute(
        "create table if not exists moz_bookmarks (fk integer, type integer, title text)"
    )
    for url, title in rows:
        found = conn.execute("select id from moz_places where url = ?", (url,)).fetchone()
        if found is None:
            cursor = conn.execute("insert into moz_places (url, title) values (?, '')", (url,))
            found = (cursor.lastrowid,)
        conn.execute("insert into moz_bookmarks values (?, 1, ?)", (found[0], title))
    conn.commit()
    conn.close()


def chrome_db(path, rows):
    Path(path).unlink(missing_ok=True)
    conn = sqlite3.connect(path)
    conn.execute("create table urls (url text, title text, last_visit_time integer)")
    conn.executemany(
        "insert into urls values (?, ?, ?)",
        [
            (url, title, int((when + CHROME_EPOCH_OFFSET) * 1000000))
            for url, title, when in rows
        ],
    )
    conn.commit()
    conn.close()


# Snappy as Firefox writes it: literals, and copies of earlier bytes wherever
# four or more repeat.
def snappy(raw):
    size, out, literal, at = len(raw), bytearray(), bytearray(), 0
    while size > 127:
        out.append(size & 127 | 128)
        size >>= 7
    out.append(size)

    def flush():
        for start in range(0, len(literal), 60):
            chunk = literal[start : start + 60]
            out.append(len(chunk) - 1 << 2)
            out.extend(chunk)
        literal.clear()

    while at < len(raw):
        length = 0
        for size in range(min(64, len(raw) - at), 3, -1):
            found = raw.rfind(raw[at : at + size], 0, at)
            if found >= 0:
                length, back = size, at - found
                break
        if not length:
            literal.append(raw[at])
            at += 1
            continue
        flush()
        if length < 12 and back < 2048:
            out.extend((1 | length - 4 << 2 | back >> 8 << 5, back & 255))
        else:
            out.append(2 | length - 1 << 2)
            out.extend(back.to_bytes(2, "little"))
        at += length
    flush()
    return bytes(out)


# A structured clone, in the 8 byte words Firefox writes.
def clone(value):
    def word(tag, data=0):
        return struct.pack("<II", data, tag)

    def body(value):
        if isinstance(value, int):
            return word(0xFFFF0003, value)
        if isinstance(value, str):
            text = value.encode("latin-1")
            return word(0xFFFF0004, len(text) | 1 << 31) + text + b"\0" * (-len(text) % 8)
        if isinstance(value, list):
            items = b"".join(word(0xFFFF0003, i) + body(v) for i, v in enumerate(value))
            return word(0xFFFF0007, len(value)) + items + word(0xFFFF0013)
        items = b"".join(body(k) + body(v) for k, v in value.items())
        return word(0xFFFF0008) + items + word(0xFFFF0013)

    return word(0xFFF10000, 3) + body(value)


# Vimium C's own storage inside a Firefox profile. prefs.js maps the extension
# to the uuid its directory is named after, and each key is one byte up.
def vimium_store(profile, records):
    uuid = "c60aa9be-5472-4fc8-8fc5-33bc173f38c4"
    Path(profile, "prefs.js").write_text(
        'user_pref("extensions.webextensions.uuids", '
        '"{\\"other@example.com\\":\\"00000000-0000-0000-0000-000000000000\\",'
        '\\"vimium-c@gdh1995.cn\\":\\"%s\\"}");\n' % uuid
    )
    store = Path(
        profile, "storage/default/moz-extension+++%s^userContextId=4294967295/idb" % uuid
    )
    store.mkdir(parents=True, exist_ok=True)
    db = store / "3647222921wleabcEoxlt-eengsairo.sqlite"
    db.unlink(missing_ok=True)
    conn = sqlite3.connect(db)
    conn.execute("create table object_data (key blob, data blob)")
    conn.executemany(
        "insert into object_data values (?, ?)",
        [
            (b"0" + bytes(ord(char) + 1 for char in key), snappy(clone(value)))
            for key, value in records.items()
        ],
    )
    conn.commit()
    conn.close()
    return db


def varint(number):
    out = bytearray()
    while number >= 0x80:
        out.append(number & 0x7F | 0x80)
        number >>= 7
    return bytes(out) + bytes([number])


def sized(raw):
    return varint(len(raw)) + raw


# What Chrome keeps for one extension: a LevelDB folder with older writes in a
# table and newer ones in a log. A value of None is a delete.
def chrome_store(profile, extension, old, new):
    folder = Path(profile, "Local Extension Settings", extension)
    folder.mkdir(parents=True, exist_ok=True)
    raw = {key: None if value is None else json.dumps(value).encode() for key, value in new.items()}
    batch = struct.pack("<QI", len(old) + 1, len(raw))
    for key, value in raw.items():
        batch += b"\0" + sized(key.encode()) if value is None else b"\1" + sized(key.encode()) + sized(value)
    log = b""
    pieces = [batch[:32761]] + [batch[at : at + 32761] for at in range(32761, len(batch), 32761)]
    for index, piece in enumerate(pieces):
        first, last = index == 0, index == len(pieces) - 1
        kind = 1 if first and last else 2 if first else 4 if last else 3
        log += struct.pack("<IHB", 0, len(piece), kind) + piece
    # A write that Chrome is in the middle of.
    (folder / "000005.log").write_bytes(log + struct.pack("<IHB", 0, 500, 1) + b"half")

    def block(rows, packed):
        data, before = b"", b""
        for key, value in rows:
            shared = len(os.path.commonprefix([key, before]))
            data += varint(shared) + varint(len(key) - shared) + varint(len(value)) + key[shared:] + value
            before = key
        data += struct.pack("<II", 0, 1)
        return (snappy(data) + b"\1" if packed else data + b"\0") + b"crc."

    rows = [
        (key.encode() + struct.pack("<Q", sequence << 8 | 1), json.dumps(value).encode())
        for sequence, (key, value) in enumerate(sorted(old.items()), 1)
    ]
    data = block(rows, packed=True)
    index = block([(b"~", varint(0) + varint(len(data) - 5))], packed=False)
    footer = varint(0) + varint(0) + varint(len(data)) + varint(len(index) - 5)
    (folder / "000004.ldb").write_bytes(data + index + footer.ljust(40, b"\0") + b"magic...")


def pins_file(workdir):
    return Path(workdir) / "pins"


# Ask the native host of the vim-marks extension, as the browser does.
def ask_host(workdir, dbs, message, *args):
    data = json.dumps(message).encode()
    env = {k: v for k, v in os.environ.items() if not k.startswith("LINK_")}
    for name in ("FORGOTTEN_FILE", "PIN_LETTERS_FILE", "PICKER_CONF"):
        env["LINK_" + name] = str(Path(workdir) / "state" / name.lower())
    result = subprocess.run(
        [str(SCRIPT.with_name("__vim_marks_host.py")), *args],
        input=struct.pack("<I", len(data)) + data,
        capture_output=True,
        env={**env, "LINK_HISTORY_DBS": ":".join(dbs), "LINK_PINS_FILE": str(pins_file(workdir))},
        check=True,
    )
    assert struct.unpack("<I", result.stdout[:4])[0] == len(result.stdout) - 4
    return json.loads(result.stdout[4:])


def run_script(workdir, dbs=(), conf_text=None, args=(), **env_overrides):
    snippet_file = Path(workdir) / "pet-links.toml"
    snippet_file.write_text(SNIPPETS)
    conf_file = Path(workdir) / "picker.conf"
    if conf_text is None:
        conf_file.unlink(missing_ok=True)
    else:
        conf_file.write_text(conf_text)

    # Never inherit the real machine's settings into a test run.
    env = {k: v for k, v in os.environ.items() if not k.startswith("LINK_")}
    env["PET_SNIPPET_FILE"] = str(snippet_file)
    env["LINK_PICKER_CONF"] = str(conf_file)
    # Without these two the defaults reach the real ~/.local/state files, and
    # the stream would carry this machine's own browser history.
    env["LINK_PINS_FILE"] = str(pins_file(workdir))
    env["LINK_CORPUS_FILE"] = str(Path(workdir) / "corpus")
    env["LINK_FORGOTTEN_FILE"] = str(Path(workdir) / "forgotten.json")
    env["TIMEOFF_MODE_FILE"] = str(Path(workdir) / "timeoff_mode")
    # The tail is built once per run rather than reused between them.
    env["LINK_CORPUS_TTL"] = "0"
    if dbs:
        env["LINK_HISTORY_DBS"] = ":".join(str(db) for db in dbs)
    elif conf_text is None:
        # Neither a db nor a conf naming profiles: pin history to a path that
        # matches nothing, or the default globs reach the real browser
        # profiles on whatever machine this runs on.
        env["LINK_HISTORY_DBS"] = str(Path(workdir) / "no-such-history.sqlite")
    env.update(env_overrides)

    result = subprocess.run(
        ["python3", str(SCRIPT), *args],
        text=True,
        capture_output=True,
        env=env,
        check=True,
    )
    return [tuple(line.split("\t")) for line in result.stdout.splitlines()]


class LinkCandidatesTest(unittest.TestCase):
    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.path = Path(self.workdir.name)

    def make_db(self, name, rows, kind="firefox"):
        db = self.path / name
        (firefox_db if kind == "firefox" else chrome_db)(db, rows)
        return db

    def candidates(self, firefox_rows=(), chrome_rows=(), **env):
        dbs = []
        if firefox_rows:
            dbs.append(self.make_db("places.sqlite", firefox_rows))
        if chrome_rows:
            dbs.append(self.make_db("History", chrome_rows, kind="chrome"))
        return run_script(self.workdir.name, dbs, **env)

    def history(self, rows):
        return [row for row in rows if tag_of(row) != "#link"]

    def test_history_leads_and_snippets_follow_sorted_and_tagged(self):
        rows = self.candidates(firefox_rows=[("https://a.example.com/", "A", 100)])
        self.assertEqual(title_of(rows[0]), "A")
        self.assertEqual(tag_of(rows[0]), "#history")
        self.assertEqual(title_of(rows[1]), "Alpha anchor")
        self.assertEqual(tag_of(rows[1]), "#link")
        self.assertEqual(title_of(rows[2]), "Zeta docs")

    def test_snippets_still_win_the_dedupe_from_below(self):
        # Order is display only: a bookmarked url must not come back a second
        # time as a history row just because history is emitted first.
        rows = self.candidates(
            firefox_rows=[
                ("https://zeta.example.com/docs", "Zeta docs the browser saw", 100),
                ("https://fresh.example.com/", "fresh", 90),
            ]
        )
        self.assertEqual(len(self.history(rows)), 1)
        self.assertEqual(title_of(rows[0]), "fresh")
        self.assertEqual(title_of(rows[2]), "Zeta docs")

    def test_snippet_command_survives_shell_escapes(self):
        # No history source, so the snippets are the whole list.
        rows = self.candidates()
        self.assertEqual(
            rows[0][1],
            r"xdg-open https://alpha.example.com/page/\#:\~:text\=hit",
        )
        # The display drops the escapes and the scheme, the command keeps them.
        self.assertIn("alpha.example.com/page/#:~:text=hit", plain(rows[0]))
        self.assertEqual(rows[0][3], "https://alpha.example.com/page/#:~:text=hit")

    def test_two_bookmarks_on_one_url_both_stay_searchable(self):
        # Two descriptions for one page are two ways to recall it. Only a pin
        # collapses them, never the presence of the other bookmark.
        rows = self.candidates()
        zeta = [row for row in rows if row[3] == "https://zeta.example.com/docs"]
        self.assertEqual(len(zeta), 2)

    def test_history_row_matching_a_snippet_is_dropped(self):
        rows = self.candidates(
            firefox_rows=[("https://zeta.example.com/docs", "Zeta docs", 100)]
        )
        self.assertEqual(self.history(rows), [])

    def test_notion_page_dedupes_across_hosts_and_query_strings(self):
        page = "a" * 32
        rows = self.candidates(
            firefox_rows=[
                ("https://www.notion.so/loftsh/Runbook-%s" % page, "Runbook | Notion", 100),
                ("https://app.notion.com/p/loftsh/%s?pvs=55" % page, "(7) Runbook | Notion", 200),
            ]
        )
        notion = [row for row in rows if "notion" in row[3]]
        self.assertEqual(len(notion), 1)
        # Newest visit wins, and the unread badge and app suffix are stripped.
        self.assertEqual(title_of(notion[0]), "Runbook")
        self.assertIn("app.notion.com", notion[0][1])

    def test_search_engine_rows_are_dropped(self):
        rows = self.candidates(
            firefox_rows=[
                ("https://duckduckgo.com/?q=netflix", "netflix at DuckDuckGo", 100),
                ("https://keep.example.com/x", "Keep me", 90),
            ]
        )
        self.assertEqual(titles(self.history(rows)), ["Keep me"])

    def test_same_title_on_one_host_collapses(self):
        rows = self.candidates(
            firefox_rows=[
                ("https://github.com/org/repo/pull/1", "fix: the thing", 100),
                ("https://github.com/org/repo/pull/1/changes", "fix: the thing", 90),
            ]
        )
        self.assertEqual(len(self.history(rows)), 1)

    # A repo root and its /tree/main view share a title. The root is the
    # address worth keeping, whichever of the two was opened last.
    def test_the_shortest_url_wins_a_title_collision(self):
        rows = self.candidates(
            firefox_rows=[
                ("https://github.com/me/classif/tree/main", "me/classif: a shell if", 300),
                ("https://other.example.com/", "other", 200),
                ("https://github.com/me/classif", "me/classif: a shell if", 100),
            ]
        )
        history = self.history(rows)
        self.assertEqual(titles(history), ["me/classif: a shell if", "other"])
        self.assertEqual(history[0][3], "https://github.com/me/classif")

    def test_per_host_cap_keeps_a_busy_host_from_taking_over(self):
        rows = self.candidates(
            firefox_rows=[
                ("https://github.com/org/repo/pull/1", "first pr", 100),
                ("https://github.com/org/repo/pull/2", "second pr", 90),
                ("https://other.example.com/x", "other page", 80),
            ],
            LINK_HISTORY_PER_HOST="1",
        )
        # The capped row is not lost: it comes back in the tail.
        self.assertEqual(titles(self.history(rows)), ["first pr", "other page", "second pr"])

    def test_history_limit_and_kill_switch(self):
        firefox_rows = [
            ("https://one.example.com/", "one", 100),
            ("https://two.example.com/", "two", 90),
        ]
        capped = self.candidates(firefox_rows=firefox_rows, LINK_HISTORY_LIMIT="1")
        self.assertEqual(titles(self.history(capped)), ["one", "two"])
        self.assertEqual(tag_of(capped[0]), "#history")

        off = self.candidates(firefox_rows=firefox_rows, LINK_HISTORY="0")
        self.assertEqual(self.history(off), [])

    def test_history_command_is_quoted_for_eval(self):
        rows = self.candidates(
            chrome_rows=[("https://ci.example.com/job?id=7&x=1", "Job 7", 100)]
        )
        self.assertEqual(
            self.history(rows)[0][1], "xdg-open 'https://ci.example.com/job?id=7&x=1'"
        )

    def test_untitled_rows_are_skipped(self):
        rows = self.candidates(
            firefox_rows=[
                ("https://blank.example.com/", "", 100),
                ("https://good.example.com/", "Good", 90),
            ]
        )
        self.assertEqual(titles(self.history(rows)), ["Good"])

    # fzf reads the colour out of the display column (--ansi) and nothing
    # else may carry it: field 2 is eval'd, 3 and 4 are written to the pins.
    def test_colour_lives_in_the_display_column_only(self):
        rows = self.candidates(firefox_rows=[("https://a.example.com/", "A", 100)])
        for row in rows:
            self.assertIn("\x1b[", row[0])
            for field in row[1:]:
                self.assertNotIn("\x1b", field)

    def test_the_hidden_key_column_is_the_dedupe_key(self):
        rows = self.candidates(
            firefox_rows=[("https://A.example.com/path/?x=1", "A", 100)]
        )
        self.assertEqual(rows[0][4], "a.example.com/path?x=1")


class ConfFileTest(unittest.TestCase):
    """The picker runs from a hotkey with no shell environment, so the conf
    file is the only setting channel that reaches it."""

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.path = Path(self.workdir.name)
        self.work_db = self.path / "work.sqlite"
        self.home_db = self.path / "home.sqlite"
        firefox_db(
            self.work_db,
            [
                ("https://linear.app/issue/1", "work issue", 300),
                ("https://github.com/org/a", "work repo a", 200),
                ("https://github.com/org/b", "work repo b", 190),
            ],
        )
        firefox_db(
            self.home_db,
            [
                ("https://github.com/me/dotfiles", "home repo", 100),
                ("https://youtube.com/watch?v=1", "home video", 90),
            ],
        )

    def conf(self, *extra):
        lines = list(extra) + [
            "profile = work:%s" % self.work_db,
            "profile = home:%s" % self.home_db,
        ]
        return "\n".join(lines) + "\n"

    def candidates(self, *extra, **env):
        return run_script(self.workdir.name, conf_text=self.conf(*extra), **env)

    # The recent block: everything above the snippets. The tail below them
    # is covered by StreamTest.
    def recent(self, rows):
        for index, row in enumerate(rows):
            if tag_of(row) == "#link":
                return rows[:index]
        return rows

    def test_profile_tag_rides_on_its_rows(self):
        rows = self.recent(self.candidates())
        tags = [tag_of(row) for row in rows]
        self.assertEqual(tags.count("#work"), 3)
        self.assertEqual(tags.count("#home"), 2)
        self.assertEqual(title_of(rows[0]), "work issue")

    def test_profiles_group_in_conf_order_with_recency_inside(self):
        # Interleaved in time, so a plain newest-first sort would drop the
        # home rows in between the work ones.
        firefox_db(
            self.work_db,
            [
                ("https://linear.app/issue/1", "work newest", 300),
                ("https://linear.app/issue/2", "work oldest", 100),
            ],
        )
        firefox_db(
            self.home_db,
            [
                ("https://youtube.com/watch?v=1", "home newest", 250),
                ("https://youtube.com/watch?v=2", "home oldest", 150),
            ],
        )
        rows = self.recent(self.candidates())
        self.assertEqual(
            titles(rows), ["work newest", "work oldest", "home newest", "home oldest"]
        )

    def test_swapping_the_conf_blocks_flips_the_groups(self):
        # Nothing hardcodes "work": the conf order is what decides.
        conf_text = "profile = home:%s\nprofile = work:%s\n" % (
            self.home_db,
            self.work_db,
        )
        rows = self.recent(run_script(self.workdir.name, conf_text=conf_text))
        self.assertEqual([tag_of(row) for row in rows], ["#home"] * 2 + ["#work"] * 3)

    def test_conf_limit_is_applied(self):
        self.assertEqual(len(self.recent(self.candidates("limit = 2"))), 2)

    def test_env_beats_conf(self):
        rows = self.recent(self.candidates("limit = 2", LINK_HISTORY_LIMIT="4"))
        self.assertEqual(len(rows), 4)

    def test_conf_can_switch_history_off(self):
        rows = self.candidates("history = off")
        self.assertEqual({tag_of(row) for row in rows}, {"#link"})

    def test_per_host_cap_counts_within_a_profile(self):
        # github.com appears in both profiles: a cap of 1 keeps one row from
        # each, rather than letting work github consume the only slot.
        rows = self.recent(self.candidates("per_host = 1"))
        github = [row for row in rows if "github.com" in row[1]]
        self.assertEqual(sorted(tag_of(row) for row in github), ["#home", "#work"])

    def test_comments_and_blank_lines_are_ignored(self):
        rows = self.recent(self.candidates("# limit = 1", "", "   ", "limit = 2"))
        self.assertEqual(len(rows), 2)


class PinTest(unittest.TestCase):
    """ctrl-f writes a whole row to the pins file; pinned rows float above
    both history and the bookmarks."""

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.path = Path(self.workdir.name)
        self.db = self.path / "places.sqlite"
        firefox_db(
            self.db,
            [
                ("https://recent.example.com/", "recent page", 300),
                ("https://older.example.com/", "older page", 200),
            ],
        )

    def write_pins(self, *rows):
        pins_file(self.workdir.name).write_text(
            "".join("\t".join(row) + "\n" for row in rows)
        )

    def candidates(self, **env):
        return run_script(self.workdir.name, dbs=[self.db], **env)

    def test_a_pin_sits_above_history_and_bookmarks(self):
        self.write_pins(
            ("https://older.example.com/", "older page", "xdg-open 'https://older.example.com/'")
        )
        rows = self.candidates()
        self.assertEqual(tag_of(rows[0]), "#pin")
        self.assertTrue(plain(rows[0]).startswith("* "), plain(rows[0]))
        self.assertEqual(title_of(rows[0]), "older page")
        # And it is not also still down in the history block or the tail.
        self.assertEqual(len([r for r in rows if "older.example.com" in r[3]]), 1)

    def test_pinning_a_bookmark_takes_it_out_of_the_link_block(self):
        self.write_pins(
            ("https://zeta.example.com/docs", "Zeta docs", "xdg-open https://zeta.example.com/docs")
        )
        rows = self.candidates()
        zeta = [row for row in rows if title_of(row) == "Zeta docs"]
        self.assertEqual(len(zeta), 1)
        self.assertEqual(tag_of(zeta[0]), "#pin")

    def test_a_pin_outlives_the_row_it_was_made_from(self):
        # Nothing in history or the snippets points here any more.
        self.write_pins(
            ("https://gone.example.com/doc", "long gone", "xdg-open 'https://gone.example.com/doc'")
        )
        rows = self.candidates()
        self.assertEqual(title_of(rows[0]), "long gone")
        self.assertEqual(rows[0][1], "xdg-open 'https://gone.example.com/doc'")

    def test_toggle_pins_then_unpins_the_same_row(self):
        row = self.candidates()[0]
        self.assertEqual(tag_of(row), "#history")

        run_script(self.workdir.name, dbs=[self.db], args=["--toggle-pin", "\t".join(row)])
        after = self.candidates()
        self.assertEqual(tag_of(after[0]), "#pin")
        self.assertEqual(title_of(after[0]), "recent page")

        run_script(
            self.workdir.name, dbs=[self.db], args=["--toggle-pin", "\t".join(after[0])]
        )
        self.assertEqual(tag_of(self.candidates()[0]), "#history")

    def test_hidden_columns_carry_the_untruncated_title_and_url(self):
        long_title = "a very long tab title that the display column has to cut short " * 2
        long_url = "https://long.example.com/" + "segment/" * 20
        firefox_db(self.db, [(long_url, long_title, 300)])
        row = self.candidates()[0]
        # Display is truncated, the hidden columns are not, so a pin made from
        # this row stores the real title and url rather than "...".
        self.assertIn("...", plain(row))
        self.assertEqual(row[2], " ".join(long_title.split()))
        self.assertEqual(row[3], long_url)


class OwnerTest(unittest.TestCase):
    """Pins, marks, bookmarks and snippets say whether they are work or home:
    by the browser profile they came from, else by the ufp mode of that moment."""

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.path = Path(self.workdir.name)
        self.profiles = {}
        for name in ("work", "home"):
            profile = self.path / name
            profile.mkdir()
            firefox_db(profile / "places.sqlite", [("https://%s.example.com/" % name, name + " page", 300)])
            self.profiles[name] = profile
        self.conf = "".join("profile = %s:%s/places.sqlite\n" % pair for pair in self.profiles.items())

    def candidates(self, *args, **env):
        return run_script(self.workdir.name, conf_text=self.conf, args=args, **env)

    def ufp(self, mode):
        switch = self.path / "timeoff_mode"
        switch.touch() if mode == "home" else switch.unlink(missing_ok=True)

    def tags(self, rows):
        return {title_of(row): tag_of(row) for row in rows}

    def pin_row(self, title):
        row = next(row for row in self.candidates() if title_of(row) == title)
        self.candidates("--toggle-pin", "\t".join(row))

    def test_a_pinned_page_keeps_the_profile_it_came_from(self):
        self.ufp("home")
        self.pin_row("work page")
        self.assertEqual(self.tags(self.candidates())["work page"], "#pin #work")

    def test_a_pin_without_a_profile_takes_the_mode_of_that_moment(self):
        self.ufp("home")
        self.pin_row("Zeta docs")
        self.ufp("work")
        self.pin_row("Alpha anchor")
        tags = self.tags(self.candidates())
        self.assertEqual((tags["Zeta docs"], tags["Alpha anchor"]), ("#pin #home", "#pin #work"))

    def test_a_page_saved_by_hand_takes_the_mode_unless_told(self):
        self.ufp("home")
        self.candidates("--pin", "https://a.example.com/it's", "Mine")
        self.ufp("work")
        self.candidates("--pin", "https://b.example.com/", "Theirs")
        self.candidates("--pin", "https://c.example.com/", "Told", "home")
        rows = self.candidates()[:3]
        self.assertEqual([tag_of(row) for row in rows], ["#pin #home", "#pin #work", "#pin #home"])
        self.assertEqual(shlex.split(rows[0][1]), ["xdg-open", "https://a.example.com/it's"])
        # Saved again it moves nowhere, and takes the new title and side.
        self.candidates("--pin", "https://a.example.com/it's", "Renamed")
        self.assertEqual(titles(self.candidates())[:3], ["Renamed", "Theirs", "Told"])
        self.assertEqual(tag_of(self.candidates()[0]), "#pin #work")

    def test_a_pin_from_before_has_no_side_and_loses_nothing(self):
        pins_file(self.workdir.name).write_text("https://old.example.com/\told\txdg-open https://old.example.com/\n")
        self.candidates("--pin", "https://b.example.com/", "new", "work")
        self.assertEqual([tag_of(row) for row in self.candidates()[:2]], ["#pin", "#pin #work"])

    def test_a_title_that_names_a_tag_decides_nothing(self):
        self.candidates("--pin", "https://b.example.com/", "about  #home", "work")
        row = self.candidates()[0]
        self.candidates("--toggle-pin", "\t".join(row))
        self.assertNotIn("about  #home", [row[2] for row in self.candidates()])
        self.candidates("--toggle-pin", "\t".join(row))
        self.assertEqual(tag_of(self.candidates()[0]), "#pin #work")

    def test_a_browser_bookmark_and_a_tagged_snippet_say_whose_they_are(self):
        bookmark_table(self.profiles["home"] / "places.sqlite", [("https://saved.example.com/", "saved")])
        snippets = self.path / "tagged.toml"
        snippets.write_text(SNIPPETS.replace('["link"]', '["web", "link", "work"]', 1))
        tags = self.tags(self.candidates(PET_SNIPPET_FILE=str(snippets)))
        self.assertEqual(tags["saved"], "#mark #home")
        self.assertEqual((tags["Zeta docs"], tags["Alpha anchor"]), ("#link #work", "#link"))

    def test_marks_are_grouped_by_side_and_the_dead_ones_are_gone(self):
        page = {"s": 0, "t": 5, "u": "https://docs.example.com/"}
        vimium_store(self.profiles["home"], {"vimiumGlobalMark|A": page})
        vimium_store(
            self.profiles["work"],
            {"keyMappings": "map ` Marks.activate swap", "vimiumGlobalMark|p": page, "vimiumGlobalMark|P": page},
        )
        marks = [(row[2], tag_of(row)) for row in self.candidates() if tag_of(row).startswith("#vim")]
        self.assertEqual(marks, [("`p docs.example.com", "#vim #work"), ("`A docs.example.com", "#vim #home")])

    # The panel in the browser: what is not this profile's comes last and says so.
    def test_the_browser_lists_its_own_pins_first(self):
        for name, profile in self.profiles.items():
            Path(profile, "prefs.js").write_text("// vim-marks uuid-of-%s\n" % name)
        (self.path / "state").mkdir()
        (self.path / "state/picker_conf").write_text(self.conf)
        for title, side in (("Stacks", "work"), ("Homelab", "home"), ("Grafana", "work")):
            self.candidates("--pin", "https://%s.example.com/" % title, title, side)
        with open(pins_file(self.workdir.name), "a") as handle:
            handle.write("https://any.example.com/\tAny\txdg-open x\n")

        def listed(message):
            pins = ask_host(self.workdir.name, [], {"pins": True, **message})["pins"]
            return [(pin["letter"], pin["title"]) for pin in pins]

        home = [("h", "Homelab"), ("a", "Any"), ("s", "#work Stacks"), ("g", "#work Grafana")]
        self.assertEqual(listed({"uuid": "uuid-of-home"}), home)
        work = [("s", "Stacks"), ("g", "Grafana"), ("a", "Any"), ("h", "#home Homelab")]
        self.assertEqual(listed({"uuid": "uuid-of-work"}), work)
        unknown = [("s", "Stacks"), ("h", "Homelab"), ("g", "Grafana"), ("a", "Any")]
        self.assertEqual(listed({"uuid": "uuid-of-nobody"}), unknown)


class VimMarkTest(unittest.TestCase):
    """Vimium C shows its marks nowhere, so the picker does: one row per mark,
    between the pins and the history, led by the keys that jump to it."""

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.path = Path(self.workdir.name)
        self.db = self.path / "places.sqlite"
        firefox_db(
            self.db,
            [
                ("https://docs.example.com/guide", "The guide", 300),
                ("http://nas.local:8080/", "NAS", 200),
            ],
        )

    def marks(self, records):
        vimium_store(self.path, records)
        rows = run_script(self.workdir.name, dbs=[self.db])
        return [row for row in rows if tag_of(row) == "#vim"]

    def test_a_local_mark_shows_its_keys_and_the_title_of_its_page(self):
        (row,) = self.marks({"vimiumMark|docs.example.com/guide|a": 11362304})
        self.assertEqual(row[2], "`a (local) The guide")
        self.assertEqual(row[3], "https://docs.example.com/guide")
        self.assertEqual(row[1], "xdg-open https://docs.example.com/guide")

    def test_the_scheme_vimium_drops_comes_back_from_history(self):
        (row,) = self.marks({"vimiumMark|nas.local:8080/|n": 0})
        self.assertEqual(row[3], "http://nas.local:8080/")

    def test_a_global_mark_takes_its_page_from_the_stored_value(self):
        url = "https://far.example.com/far.example.com/far.example.com/page"
        rows = self.marks(
            {
                "vimiumGlobalMark|A": {"s": 8192, "t": 5, "u": url},
                "vimiumGlobalMark|B": {"s": [0, 0, "#u"], "t": 5, "u": url + "#u"},
            }
        )
        self.assertEqual([row[3] for row in rows], [url, url + "#u"])
        # No history for the page, so its address stands in for the title.
        self.assertEqual(rows[0][2], "`A far.example.com/far.example.com/far.example.com/page")

    def test_global_marks_come_first_whatever_their_letter(self):
        url = "https://docs.example.com/guide"
        rows = self.marks(
            {
                "vimiumMark|docs.example.com/guide|a": 0,
                "vimiumGlobalMark|R": {"s": 0, "t": 5, "u": url},
            }
        )
        self.assertEqual([row[2] for row in rows], ["`R The guide", "`a (local) The guide"])

    def test_every_mark_on_a_page_is_listed_and_other_settings_are_not(self):
        rows = self.marks(
            {
                "vimiumMark|docs.example.com/guide|b": 0,
                "vimiumMark|docs.example.com/guide|a": 0,
                "findModeRawQueryList": "vimiumMark",
            }
        )
        self.assertEqual([row[2] for row in rows], ["`a (local) The guide", "`b (local) The guide"])

    def test_marks_sit_under_the_pins_and_leave_history_alone(self):
        pins_file(self.workdir.name).write_text(
            "https://pin.example.com/\tpinned\txdg-open https://pin.example.com/\n"
        )
        vimium_store(self.path, {"vimiumMark|docs.example.com/guide|a": 0})
        rows = run_script(self.workdir.name, dbs=[self.db])
        self.assertEqual(
            [tag_of(row) for row in rows[:4]], ["#pin", "#vim", "#history", "#history"]
        )

    def test_a_broken_store_costs_the_marks_and_nothing_else(self):
        vimium_store(self.path, {}).write_bytes(b"not a database")
        rows = run_script(self.workdir.name, dbs=[self.db])
        self.assertIn("The guide", titles(rows))

    def test_one_unreadable_mark_does_not_hide_the_others(self):
        db = vimium_store(
            self.path, {"vimiumGlobalMark|A": 7, "vimiumMark|docs.example.com/guide|a": 0}
        )
        conn = sqlite3.connect(db)
        conn.execute("insert into object_data values (?, ?)", (b"0wjnjvnHmpcbmNbsl}C", b"\x40"))
        conn.commit()
        conn.close()
        rows = run_script(self.workdir.name, dbs=[self.db])
        self.assertEqual([r[2] for r in rows if tag_of(r) == "#vim"], ["`a (local) The guide"])


class ChromeMarkTest(unittest.TestCase):
    """Chrome has the same marks in another store, and one extension id in
    every profile, so there the extension keeps a uuid of its own."""

    VIMIUM = "hfjbmagddngcpeloejdejnfgbamkjaeg"
    OURS = "abcdefghijklmnopabcdefghijklmnop"
    PAGE = "https://app.example.com/stacks"

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.dbs = []
        for name in ("home", "work"):
            profile = Path(self.workdir.name, name)
            profile.mkdir()
            chrome_db(profile / "History", [(self.PAGE, "Stacks", 1)])
            chrome_store(profile, self.OURS, {}, {"uuid": "uuid-of-" + name})
            self.dbs.append(str(profile / "History"))

    def ask(self, uuid):
        origin = "chrome-extension://%s/" % self.OURS
        marks = ask_host(self.workdir.name, self.dbs, {"uuid": uuid}, origin)["marks"]
        return [(m["local"], m["letter"], m["title"], m["url"], m["y"], m["tab"]) for m in marks]

    def test_the_newest_write_of_the_asking_profile_counts(self):
        work, home = Path(self.workdir.name, "work"), Path(self.workdir.name, "home")
        mark = {"s": 100 << 13, "t": 7, "u": self.PAGE}
        chrome_store(
            work,
            self.VIMIUM,
            {"vimiumGlobalMark|A": mark, "vimiumGlobalMark|B": mark, "vimiumGlobalMark|C": mark},
            {
                "vimiumGlobalMark|B": {**mark, "s": [0, 2500], "t": 8},
                "vimiumGlobalMark|C": None,
                "vimiumMark|app.example.com/stacks|d": 40 << 13,
            },
        )
        chrome_store(home, self.VIMIUM, {"vimiumGlobalMark|H": mark}, {})
        self.assertEqual(
            self.ask("uuid-of-work"),
            [
                (False, "A", "Stacks", self.PAGE, 100, 7),
                (False, "B", "Stacks", self.PAGE, 2500, 8),
                (True, "d", "Stacks", self.PAGE, 40, -1),
            ],
        )
        self.assertEqual([row[1] for row in self.ask("uuid-of-home")], ["H"])
        self.assertEqual(self.ask("uuid-of-nobody"), [])

    def test_a_write_longer_than_a_log_block_is_read_whole(self):
        work = Path(self.workdir.name, "work")
        mark = {"s": 0, "t": 7, "u": self.PAGE}
        chrome_store(
            work,
            self.VIMIUM,
            {},
            {"keyMappings": "# " + "x" * 90000 + "\nmap ` Marks.activate swap", "vimiumGlobalMark|t": mark, "vimiumGlobalMark|T": mark},
        )
        self.assertEqual([row[1] for row in self.ask("uuid-of-work")], ["t"])

    def test_the_picker_lists_them_too(self):
        chrome_store(
            Path(self.workdir.name, "work"), self.VIMIUM, {"vimiumGlobalMark|S": {"s": 0, "t": 1, "u": self.PAGE}}, {}
        )
        rows = run_script(self.workdir.name, dbs=self.dbs)
        self.assertEqual([title_of(row) for row in rows if tag_of(row) == "#vim"], ["`S Stacks"])


class VimMarkHostTest(unittest.TestCase):
    """The browser extension asks the native host for the marks of the profile
    it runs in, named by the uuid Firefox gave the extension there."""

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.dbs = []
        for name, letter in (("home", "H"), ("work", "W")):
            profile = Path(self.workdir.name, name)
            profile.mkdir()
            firefox_db(profile / "places.sqlite", [("https://docs.example.com/", "Docs", 1)])
            vimium_store(
                profile, {"vimiumGlobalMark|" + letter: {"t": 1, "u": "https://docs.example.com/"}}
            )
            with open(profile / "prefs.js", "a") as handle:
                handle.write("// vim-marks uuid-of-%s\n" % name)
            self.dbs.append(str(profile / "places.sqlite"))

    def ask(self, message):
        return ask_host(self.workdir.name, self.dbs, message)["marks"]

    def test_it_returns_the_marks_of_the_asking_profile_only(self):
        self.assertEqual(
            self.ask({"uuid": "uuid-of-work"}),
            [
                {
                    "local": False,
                    "letter": "W",
                    "title": "Docs",
                    "url": "https://docs.example.com/",
                    "x": 0,
                    "y": 0,
                    "tab": 1,
                }
            ],
        )

    def reachable(self, mappings):
        page = {"t": 1, "u": "https://docs.example.com/"}
        profile = Path(self.workdir.name, "work")
        vimium_store(
            profile,
            {
                "keyMappings": mappings,
                "vimiumGlobalMark|T": page,
                "vimiumGlobalMark|t": page,
                "vimiumGlobalMark|1": page,
                "vimiumMark|docs.example.com/|A": 0,
                "vimiumMark|docs.example.com/|a": 0,
            },
        )
        with open(profile / "prefs.js", "a") as handle:
            handle.write("// vim-marks uuid-of-work\n")
        marks = self.ask({"uuid": "uuid-of-work"})
        return [("local " if mark["local"] else "") + mark["letter"] for mark in marks]

    def test_marks_no_key_can_reach_are_left_out(self):
        self.assertEqual(self.reachable("map ,h LinkHints.activate"), ["1", "T", "local a"])
        # Only the jump command decides, so swapping the other one changes nothing.
        self.assertEqual(self.reachable("map m Marks.activateCreate swap"), ["1", "T", "local a"])
        self.assertEqual(
            self.reachable("#!no-check\nmap <v-jump> Marks.activate swap\nmap ,h autoOpen"),
            ["1", "t", "local A"],
        )

    def test_a_position_is_read_packed_or_as_a_list(self):
        url = "https://docs.example.com/"
        profile = Path(self.workdir.name, "work")
        vimium_store(
            profile,
            {
                "vimiumGlobalMark|A": {"s": 12 | 2500 << 13, "t": 7, "u": url},
                "vimiumGlobalMark|B": {"s": [9000, 600000], "t": 8, "u": url},
                "vimiumGlobalMark|C": {"s": 1 << 31, "t": 9, "u": url},
                "vimiumMark|docs.example.com/|d": 40 << 13,
            },
        )
        with open(profile / "prefs.js", "a") as handle:
            handle.write("// vim-marks uuid-of-work\n")
        self.assertEqual(
            [(m["letter"], m["x"], m["y"], m["tab"]) for m in self.ask({"uuid": "uuid-of-work"})],
            [("A", 12, 2500, 7), ("B", 9000, 600000, 8), ("C", 0, 262144, 9), ("d", 0, 40, -1)],
        )

    def test_a_deleted_mark_stays_off_the_lists_until_it_is_set_again(self):
        url = "https://docs.example.com/"
        work = Path(self.workdir.name, "work")
        mark = {"s": 40 << 13, "t": 7, "u": url}
        vimium_store(work, {"vimiumGlobalMark|A": mark, "vimiumGlobalMark|B": mark})
        with open(work / "prefs.js", "a") as handle:
            handle.write("// vim-marks uuid-of-work\n")
        me = {"uuid": "uuid-of-work"}
        letters = lambda: [found["letter"] for found in self.ask(me)]
        (first, _) = self.ask(me)
        for _ in range(2):
            ask_host(self.workdir.name, self.dbs, {**me, "forget": first})
        self.assertEqual(letters(), ["B"])
        # Another profile's mark on the same spot is not this one.
        ask_host(self.workdir.name, self.dbs, {"uuid": "uuid-of-home", "made": {"url": url, "x": 0, "y": 40}})
        ask_host(self.workdir.name, self.dbs, {**me, "made": {"url": url, "x": 0, "y": 41}})
        self.assertEqual(letters(), ["B"])
        rows = run_script(
            self.workdir.name, self.dbs, LINK_FORGOTTEN_FILE=str(Path(self.workdir.name, "state/forgotten_file"))
        )
        self.assertEqual([title_of(row) for row in rows if tag_of(row) == "#vim"], ["`B Docs", "`H Docs"])
        ask_host(self.workdir.name, self.dbs, {**me, "made": {"url": url, "x": 0, "y": 40}})
        self.assertEqual(letters(), ["A", "B"])

    def test_a_deleted_letter_set_elsewhere_is_a_new_mark(self):
        work = Path(self.workdir.name, "work")
        (mark,) = self.ask({"uuid": "uuid-of-work"})
        ask_host(self.workdir.name, self.dbs, {"uuid": "uuid-of-work", "forget": mark})
        self.assertEqual(self.ask({"uuid": "uuid-of-work"}), [])
        vimium_store(work, {"vimiumGlobalMark|W": {"t": 1, "u": "https://else.example.com/"}})
        with open(work / "prefs.js", "a") as handle:
            handle.write("// vim-marks uuid-of-work\n")
        self.assertEqual([m["url"] for m in self.ask({"uuid": "uuid-of-work"})], ["https://else.example.com/"])

    def pins(self, *rows):
        pins_file(self.workdir.name).write_text("".join("%s\t%s\txdg-open x\n" % row for row in rows))
        return {pin["title"]: pin["letter"] for pin in ask_host(self.workdir.name, [], {"pins": True})["pins"]}

    def test_a_pin_keeps_its_letter_while_others_come_and_go(self):
        stacks, slack, home = ("https://s.example/", "Stacks"), ("https://k.example/", "Slack apps"), ("https://h.example/", "1 日本")
        self.assertEqual(self.pins(stacks, slack, home), {"Stacks": "s", "Slack apps": "a", "1 日本": "b"})
        self.assertEqual(self.pins(slack, home), {"Slack apps": "a", "1 日本": "b"})
        # The letter of a removed pin is free again.
        late = ("https://n.example/", "Sandbox")
        self.assertEqual(self.pins(late, slack, home), {"Sandbox": "s", "Slack apps": "a", "1 日本": "b"})

    def test_the_first_letter_of_a_title_goes_before_an_earlier_pins_other_words(self):
        rows = [("https://%d.example/" % n, title) for n, title in enumerate(["Peter Vine", "Peter self-hosted", "Stacks"])]
        self.assertEqual(self.pins(*rows), {"Peter Vine": "p", "Peter self-hosted": "h", "Stacks": "s"})

    def test_many_pins_get_a_letter_each(self):
        letters = self.pins(*(("https://p%d.example/" % n, "Page %d" % n) for n in range(70)))
        self.assertEqual(len(letters), 62)
        self.assertEqual(len(set(letters.values())), 62)

    def test_an_unknown_or_missing_profile_has_no_marks(self):
        self.assertEqual(self.ask({"uuid": "uuid-of-nobody"}), [])
        self.assertEqual(self.ask({}), [])


class StreamTest(unittest.TestCase):
    """Below the recent rows and the snippets comes the long tail: every
    bookmark and history row the profiles hold, rendered once into a cache
    and streamed from it, so fzf searches all of it. fzf does the matching;
    these cover what is in the stream and in what order."""

    def setUp(self):
        self.workdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.workdir.cleanup)
        self.path = Path(self.workdir.name)
        self.db = self.path / "places.sqlite"
        self.corpus = self.path / "corpus"

    def stream(self, **env):
        return run_script(self.workdir.name, [self.db], **env)

    # Everything after the snippets, which close the recent block.
    def tail(self, rows):
        last = max((i for i, row in enumerate(rows) if tag_of(row) == "#link"), default=-1)
        return rows[last + 1 :]

    def test_a_row_past_the_history_limit_is_still_streamed(self):
        # The recent block holds one row; the stream still reaches the other
        # twenty, which is the reach the picker was missing.
        firefox_db(self.db, [
            ("https://e.example.com/%d" % n, "page %d" % n, 100 + n) for n in range(20)
        ] + [("https://needle.example.com/", "the needle", 1)])
        rows = self.stream(LINK_HISTORY_LIMIT="1")
        self.assertEqual(titles(rows)[0], "page 19")
        self.assertEqual(titles(rows).count("the needle"), 1)
        self.assertEqual(titles(self.tail(rows))[-1], "the needle")

    def test_the_tail_is_bookmarks_first_then_history_newest_first(self):
        firefox_db(self.db, [
            ("https://old.example.com/", "old page", 100),
            ("https://older.example.com/", "older page", 50),
            ("https://new.example.com/", "new page", 300),
        ])
        bookmark_table(self.db, [("https://saved.example.com/doc", "the saved doc")])
        rows = self.stream(LINK_HISTORY_LIMIT="1")
        self.assertEqual(titles(self.tail(rows)), ["the saved doc", "old page", "older page"])
        self.assertEqual(tag_of(self.tail(rows)[0]), "#mark")
        self.assertEqual(tag_of(self.tail(rows)[1]), "#history")

    def test_bookmarks_can_be_turned_off(self):
        firefox_db(self.db, [("https://a.example.com/", "unrelated", 300)])
        bookmark_table(self.db, [("https://saved.example.com/doc", "the saved doc")])
        self.assertNotIn("the saved doc", titles(self.stream(LINK_BOOKMARKS="0")))

    # A places file with no bookmark tables must not take its history with it.
    def test_a_profile_without_bookmark_tables_still_fills_the_tail(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "findable", 300),
            ("https://b.example.com/", "also findable", 200),
        ])
        rows = self.stream(LINK_HISTORY_LIMIT="1")
        self.assertEqual(titles(self.tail(rows)), ["also findable"])

    def test_the_tail_repeats_nothing_the_recent_block_holds(self):
        # The same page under a query string, and the same title under a
        # second path, both collapse onto the recent row.
        firefox_db(self.db, [
            ("https://a.example.com/doc", "the doc", 300),
            ("https://a.example.com/doc?utm=1", "the doc", 200),
            ("https://a.example.com/doc/changes", "the doc", 100),
            ("https://zeta.example.com/docs", "Zeta docs as the browser saw it", 90),
        ])
        rows = self.stream()
        self.assertEqual(titles(rows).count("the doc"), 1)
        self.assertEqual(len([r for r in rows if "zeta.example.com" in r[3]]), 2)
        self.assertEqual(self.tail(rows), [])

    def test_the_tail_keeps_the_shortest_url_for_a_title(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://github.com/me/classif/tree/main", "me/classif: a shell if", 200),
            ("https://github.com/me/classif", "me/classif: a shell if", 100),
        ])
        tail = self.tail(self.stream(LINK_HISTORY_LIMIT="1"))
        self.assertEqual(titles(tail), ["me/classif: a shell if"])
        self.assertEqual(tail[0][3], "https://github.com/me/classif")
        self.assertEqual(tail[0][1], "xdg-open https://github.com/me/classif")

    def test_a_shorter_tail_url_replaces_the_recent_rows_address(self):
        # The branch view is today's page, the root sits in the tail: the
        # recent row keeps its place and takes the root address.
        firefox_db(self.db, [
            ("https://github.com/me/classif/tree/main", "me/classif: a shell if", 300),
            ("https://github.com/me/classif", "me/classif: a shell if", 100),
        ])
        rows = self.stream(LINK_HISTORY_LIMIT="1")
        self.assertEqual(titles(rows).count("me/classif: a shell if"), 1)
        self.assertEqual(rows[0][3], "https://github.com/me/classif")
        self.assertEqual(rows[0][1], "xdg-open https://github.com/me/classif")
        self.assertEqual(tag_of(rows[0]), "#history")

    def test_a_cache_in_an_older_format_is_rebuilt(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://b.example.com/", "tail row", 200),
        ])
        self.corpus.write_text("h\thistory\t200\thttps://b.example.com/\told format\n")
        self.assertEqual(titles(self.tail(self.stream(LINK_HISTORY_LIMIT="1"))), ["tail row"])

    def test_search_engine_rows_stay_out_of_the_tail(self):
        firefox_db(self.db, [
            ("https://keep.example.com/", "keep", 300),
            ("https://duckduckgo.com/?q=netflix", "netflix at DuckDuckGo", 200),
            ("https://also.example.com/", "also", 100),
        ])
        rows = self.stream(LINK_HISTORY_LIMIT="1")
        self.assertEqual(titles(self.tail(rows)), ["also"])

    def test_the_tail_is_cached_and_streamed_from_the_cache(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://b.example.com/", "tail row", 200),
        ])
        self.stream(LINK_HISTORY_LIMIT="1")
        self.assertTrue(self.corpus.exists())
        # Rewritten by hand: the next stream must answer out of it rather than
        # go back to the database.
        self.corpus.write_text(
            "#link-picker-corpus 3\n" + "\t".join([
                "  cached row",
                "xdg-open 'https://cached.example.com/'",
                "cached row",
                "https://cached.example.com/",
                "cached.example.com",
            ]) + "\n"
        )
        self.assertEqual(titles(self.tail(self.stream(LINK_HISTORY_LIMIT="1"))), ["cached row"])

    def test_refresh_rebuilds_the_cache_once_a_database_moved_on(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://b.example.com/", "first tail", 200),
        ])
        self.stream(LINK_HISTORY_LIMIT="1")
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://c.example.com/", "second tail", 200),
        ])
        run_script(self.workdir.name, [self.db], args=["--refresh"])
        self.assertEqual(titles(self.tail(self.stream(LINK_HISTORY_LIMIT="1"))), ["second tail"])

    # The rebuild used to run inline on the keystroke that found the cache
    # stale, and fzf killed it on the next key. The popup now takes the cache
    # as it is; the runner refreshes it in the background as the popup opens.
    def test_the_popup_never_rebuilds_the_cache_itself(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://b.example.com/", "first tail", 200),
        ])
        self.stream(LINK_HISTORY_LIMIT="1")
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://c.example.com/", "second tail", 200),
        ])
        self.assertEqual(titles(self.tail(self.stream(LINK_HISTORY_LIMIT="1"))), ["first tail"])

    def test_refresh_within_the_ttl_leaves_the_cache_alone(self):
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://b.example.com/", "first tail", 200),
        ])
        self.stream(LINK_HISTORY_LIMIT="1")
        firefox_db(self.db, [
            ("https://a.example.com/", "recent", 300),
            ("https://c.example.com/", "second tail", 200),
        ])
        run_script(self.workdir.name, [self.db], args=["--refresh"], LINK_CORPUS_TTL="3600")
        self.assertEqual(titles(self.tail(self.stream(LINK_HISTORY_LIMIT="1"))), ["first tail"])


if __name__ == "__main__":
    unittest.main()

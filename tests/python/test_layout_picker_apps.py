import importlib.util
from pathlib import Path
from types import SimpleNamespace

import pytest


MODULE = Path(__file__).resolve().parents[2] / "scripts/__layout_picker_apps.py"
SPEC = importlib.util.spec_from_file_location("layout_picker_apps", MODULE)
apps = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(apps)


def window(app, wm_class):
    return SimpleNamespace(app=app, wm_class=wm_class)


@pytest.mark.parametrize(("key", "name"), [
    ("a", "Alacritty"), ("c", "Chrome"), ("l", "LibreWolf"), ("d", "Codex"),
    ("s", "Slack"), ("z", "Zoom"), ("p", "1Password"), ("b", "Bitwarden"), ("r", "Reply Desk"),
    ("x", "Claude"),
])
def test_requested_letters_are_assigned(key, name):
    assert apps.APPS[key].name == name


@pytest.mark.parametrize(("item", "expected"), [
    (window("Alacritty", "Alacritty"), "a"),
    (window("Chrome", "Google-chrome"), "c"),
    (window("LibreWolf", "Navigator"), "l"),
    (window("Codex", "Chatgpt"), "d"),
    (window("ChatGPT", "chatgpt"), None),
    (window("Slack", "com.slack.Slack"), "s"),
    (window("Zoom", "zoom"), "z"),
    (window("1Password", "com.onepassword.OnePassword"), "p"),
    (window("Bitwarden", "Bitwarden"), "b"),
    (window("reply-desk", "reply-desk"), "r"),
    (window("com.anthropic.Claude", "com.anthropic.Claude"), "x"),
])
def test_window_identity_uses_class_and_app_without_codex_chatgpt_collision(item, expected):
    assert apps.app_key(item) == expected


def test_launcher_requests_desktop_start(monkeypatch):
    calls = []

    class Desktop:
        def launch(self, files, context):
            calls.append((files, context))
            return True

    monkeypatch.setattr(apps, "desktop_app", lambda desktop_id: Desktop())
    apps.launch_app("c")
    assert calls == [([], None)]


def test_codex_launcher_uses_its_codex_profile_and_does_not_wait(monkeypatch):
    calls = []
    monkeypatch.setattr(apps.shutil, "which", lambda binary: "/usr/bin/chatgpt")
    monkeypatch.setattr(apps.subprocess, "Popen", lambda command, **kwargs: calls.append((command, kwargs)))
    apps.launch_app("d")
    assert calls[0][0] == [
        "/usr/bin/chatgpt", f"--user-data-dir={Path.home() / '.config/Codex'}"
    ]
    assert calls[0][1]["start_new_session"] is True


def test_missing_launcher_reports_application(monkeypatch):
    monkeypatch.setattr(apps, "desktop_app", lambda desktop_id: None)
    with pytest.raises(RuntimeError, match="Chrome is not installed"):
        apps.launch_app("c")


def test_new_apps_keep_their_letters_when_other_windows_open_or_close(monkeypatch):
    monkeypatch.setattr(apps, "desktop_ids_by_class", lambda: {})
    editor = apps.window_app_key(window("Writer", "writer"))
    other = apps.window_app_key(window("Workbench", "workbench"))
    catalog = apps.ApplicationKeys()
    catalog.update({editor: [1]})
    assert catalog.letters[editor] == "w"
    catalog.update({other: [2], editor: [1, 3]})
    assert catalog.letters[editor] == "w"
    assert catalog.letters[other] not in {*apps.APPS, "w", None}
    letter = catalog.letters[other]
    catalog.update({other: [2]})
    assert editor not in catalog.letters
    assert catalog.letters[other] == letter
    assert all(catalog.letters[key] == key for key in apps.APPS)


def test_every_open_app_stays_available_when_letters_run_out():
    catalog = apps.ApplicationKeys()
    catalog.update({f"wm:viewer-{number}": [number] for number in range(30)})
    letters = [letter for letter in catalog.letters.values() if letter is not None]
    assert len(letters) == len(set(letters)) == 26
    assert len(catalog.letters) == len(apps.APPS) + 30

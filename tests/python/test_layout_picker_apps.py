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

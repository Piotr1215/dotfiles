import importlib.util
from pathlib import Path
import subprocess

import pytest


MODULE_PATH = Path(__file__).resolve().parents[2] / "scripts/__layout_picker_x11.py"
SPEC = importlib.util.spec_from_file_location("layout_picker_x11", MODULE_PATH)
layout = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(layout)


def test_snapshot_filters_and_orders_windows(monkeypatch):
    props = {
        0x10: 'WM_CLASS(STRING) = "term", "Alacritty"\nWM_NORMAL_HINTS(WM_SIZE_HINTS):\n program specified minimum size: 400 by 300\n_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_NORMAL\n',
        0x20: 'WM_CLASS(STRING) = "chatgpt (/home/decoder/.config/Codex)", "Chatgpt"\nWM_NORMAL_HINTS(WM_SIZE_HINTS):\n program specified minimum size: 480 by 600\n_NET_FRAME_EXTENTS(CARDINAL) = 2, 2, 4, 4\n_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_NORMAL\n',
        0x30: 'WM_CLASS(STRING) = "popup", "Dialog"\nWM_TRANSIENT_FOR(WINDOW): window id # 0x10\n',
        0x40: 'WM_CLASS(STRING) = "chrome", "Google-chrome"\n_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_NORMAL\n',
    }

    def run(*args):
        if args[:2] == ("xdotool", "get_desktop"):
            return subprocess.CompletedProcess(args, 0, "1\n", "")
        if args[:2] == ("xdotool", "getactivewindow"):
            return subprocess.CompletedProcess(args, 0, str(0x20), "")
        if args[:2] == ("xprop", "-root"):
            return subprocess.CompletedProcess(args, 0, "_NET_CLIENT_LIST_STACKING(WINDOW): window id # 0x10, 0x20, 0x30, 0x40\n", "")
        if args[:2] == ("wmctrl", "-l"):
            return subprocess.CompletedProcess(args, 0,
                "0x10 1 host Terminal\n0x20 1 host Codex\n0x30 1 host popup\n0x40 0 host old workspace\n", "")
        xid = int(args[2], 16)
        return subprocess.CompletedProcess(args, 0, props.get(xid, ""), "")

    monkeypatch.setattr(layout, "_run", run)
    desktop, active, windows = layout.snapshot()
    assert desktop == 1
    assert active == 0x20
    assert [window.app for window in windows] == ["Codex", "Alacritty"]
    assert windows[0].min_width == 484
    assert windows[0].min_height == 608


def test_codex_detection_does_not_match_chatgpt_web():
    assert layout._window_name('WM_CLASS(STRING) = "chatgpt", "Chatgpt"') == "ChatGPT"
    assert layout._window_name('WM_CLASS(STRING) = "chatgpt (/home/decoder/.config/Codex)", "Chatgpt"') == "Codex"


def test_apply_layout_checks_every_window_before_moving(monkeypatch):
    calls = []
    monkeypatch.setattr(layout, "snapshot", lambda: (2, 7, (layout.Window(7, "Codex", ""),)))
    monkeypatch.setattr(layout, "_run", lambda *args, **kwargs: calls.append(args))
    with pytest.raises(RuntimeError, match="closed or moved"):
        layout.apply_layout(2, [(7, 0, 0, 800, 900), (8, 800, 0, 800, 900)], 7)
    assert calls == []


def test_apply_layout_places_exact_windows_and_restores_active(monkeypatch):
    calls = []
    windows = (layout.Window(7, "Codex", ""), layout.Window(8, "Slack", ""))
    monkeypatch.setattr(layout, "snapshot", lambda: (2, 7, windows))
    monkeypatch.setattr(layout, "_run", lambda *args, **kwargs: (
        calls.append(args) or subprocess.CompletedProcess(args, 0, "(true,)\n", "")))
    layout.apply_layout(2, [(7, 0, 0, 800, 900), (8, 800, 0, 800, 900)], 7)
    assert [call[-5:] for call in calls] == [
        ("8", "800", "0", "800", "900"),
        ("7", "0", "0", "800", "900"),
    ]


def test_apply_layout_fails_on_partial_tile(monkeypatch):
    calls = []
    monkeypatch.setattr(layout, "snapshot", lambda: (
        2, 7, (layout.Window(7, "Codex", ""), layout.Window(8, "Slack", ""))))
    def run(*args, **kwargs):
        calls.append(args)
        response = "(true,)\n" if len(calls) == 1 else "(false,)\n"
        return subprocess.CompletedProcess(args, 0, response, "")
    monkeypatch.setattr(layout, "_run", run)
    with pytest.raises(RuntimeError, match="may be incomplete"):
        layout.apply_layout(2, [(7, 0, 0, 800, 900), (8, 800, 0, 800, 900)], 7)
    assert len(calls) == 2

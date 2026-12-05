"""Exercise the fixed focus expression and the helper's socket protocol."""
import importlib.util
import json
import multiprocessing
import os
import socket
import subprocess
import time
from pathlib import Path

import pytest

HELPER = Path(__file__).resolve().parents[2] / "scripts/__slack_place_helper.py"
spec = importlib.util.spec_from_file_location("slack_place_focus", HELPER)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


class Pipe:
    def call(self, method, params=None, session=None):
        if method == "Target.getTargets":
            return {"targetInfos": [{"type": "page", "url": "https://app.slack.com/client/T1/C1", "targetId": "P"}]}
        if method == "Target.attachToTarget":
            return {"sessionId": "S"}
        return {"result": {"value": {"expression": params["expression"]}}}


def expression(channel="C1", thread="1.2"):
    return helper.Place(Pipe()).read(channel, thread)["expression"]


NODE = r'''
const input = JSON.parse(process.argv[1]);
const document = {title: 'Slack', activeElement: null};
const location = {pathname: input.path};
let focused = [];
const els = input.boxes.map((box, i) => ({
  closest: () => ({dataset: {channelId: box.channel, threadTs: box.thread}}),
  getClientRects: () => box.hidden ? [] : [1],
  focus: function () { focused.push(i); document.activeElement = this; },
  contains: function (el) { return this === el; },
  getAttribute: () => 'composer', innerText: 'existing text'
}));
document.querySelectorAll = () => els;
const result = eval(input.expression);
process.stdout.write(JSON.stringify({focused, result}));
'''


def evaluate(boxes, path="/client/T1/C1", thread="1.2", channel="C1"):
    data = {"boxes": boxes, "path": path, "expression": expression(channel, thread)}
    return json.loads(subprocess.check_output(["node", "-e", NODE, json.dumps(data)], text=True))


def box(channel="C1", thread="1.2", **extra):
    return {"channel": channel, "thread": thread, **extra}


def test_focus_thread_reads_back_the_selected_composer():
    result = evaluate([box(thread=None), box()])
    assert result["focused"] == [1]
    assert result["result"]["focused"] is True
    assert (result["result"]["channel"], result["result"]["thread"]) == ("C1", "1.2")
    assert result["result"]["words"] == "existing text"


def test_focus_top_selects_main_composer_even_with_thread_open():
    result = evaluate([box(thread=None), box()], path="/client/T1/C1/thread/C1-1.2", thread="top")
    assert result["focused"] == [0]
    assert result["result"]["thread"] is None


@pytest.mark.parametrize("boxes,path", [
    ([box(channel="C2")], "/client/T1/C1"),
    ([box(thread="2.3")], "/client/T1/C1"),
    ([box()], "/client/T1/C2"),
    ([box()], "/client/T1/C1/thread/C1-2.3"),
    ([box(), box()], "/client/T1/C1"),
    ([box(hidden=True)], "/client/T1/C1"),
])
def test_focus_refuses_wrong_or_ambiguous_composer(boxes, path):
    result = evaluate(boxes, path=path)
    assert result["focused"] == []
    assert result["result"]["focused"] is False


def serve_at(path):
    helper.SOCK = str(path)
    helper.serve(helper.Place(Pipe()))


def test_socket_accepts_only_narrow_focus_request(tmp_path):
    path = tmp_path / "place.sock"
    proc = multiprocessing.Process(target=serve_at, args=(path,))
    proc.start()
    try:
        for _ in range(100):
            if path.exists():
                break
            time.sleep(0.01)
        def ask(request):
            with socket.socket(socket.AF_UNIX) as conn:
                conn.settimeout(2)
                conn.connect(str(path))
                conn.sendall(request + b"\n")
                return json.loads(conn.makefile().readline())
        assert '"C1", "1.2"' in ask(b"focus C1 1.2")["expression"]
        assert '"C1", null' in ask(b"focus C1 top")["expression"]
        for request in (b"focus C1 1.2;alert(1)", b"focus C1", b"focus C1 1.2 extra", b"focus C1 x"):
            assert "error" in ask(request)
    finally:
        proc.terminate()
        proc.join(3)

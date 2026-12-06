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
  closest: sel => sel.includes('flexpane') ? (box.side ? {} : null)
    : sel.includes('message_input') ? {} : ({dataset: {channelId: box.channel, threadTs: box.thread}}),
  getClientRects: () => box.hidden ? [] : [1],
  isContentEditable: box.live !== false,
  focus: function () { focused.push(i); document.activeElement = this; },
  contains: function (el) { return this === el || (el && el.parent === i); },
  parent: box.parent === undefined ? -1 : box.parent,
  getAttribute: () => 'composer', innerText: 'existing text'
}));
if (input.active !== undefined) document.activeElement = els[input.active];
document.querySelectorAll = () => els;
const result = eval(input.expression);
process.stdout.write(JSON.stringify({focused, result}));
'''


def evaluate(boxes, path="/client/T1/C1", thread="1.2", channel="C1", active=None):
    data = {"boxes": boxes, "path": path, "expression": expression(channel, thread)}
    if active is not None:
        data["active"] = active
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
    ([box(hidden=True)], "/client/T1/C1"),
    ([box(live=False)], "/client/T1/C1"),
])
def test_focus_refuses_wrong_or_ambiguous_composer(boxes, path):
    result = evaluate(boxes, path=path)
    assert result["focused"] == []
    assert result["result"]["focused"] is False


def test_focus_takes_the_side_pane_editor_of_several_for_the_thread():
    """Slack can keep two editors for one thread; the old rule focused neither and left the cursor in the channel box
    with the thread open (Piotr, 6 Dec: "it opens it but placces cursor in wrong place")."""
    assert evaluate([box(thread=None), box(), box(side=True)])["focused"] == [2]
    assert evaluate([box(thread=None), box(side=True), box()])["focused"] == [1]
    result = evaluate([box(thread=None), box(), box()])
    assert result["focused"] == [2] and result["result"]["candidates"] == 2
    assert result["result"]["thread"] == "1.2"


def test_focus_takes_the_innermost_of_nested_editors():
    result = evaluate([box(thread=None), box(), box(parent=1)])
    assert result["focused"] == [2] and result["result"]["candidates"] == 1


def test_focus_leaves_an_already_focused_composer_alone():
    result = evaluate([box(thread=None), box()], active=1)
    assert result["focused"] == []
    assert result["result"]["focused"] is True and result["result"]["thread"] == "1.2"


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
        assert ask(b"composers")["composers"]["expression"] == helper.COMPOSERS
        for request in (b"focus C1 1.2;alert(1)", b"focus C1", b"focus C1 1.2 extra", b"focus C1 x"):
            assert "error" in ask(request)
    finally:
        proc.terminate()
        proc.join(3)

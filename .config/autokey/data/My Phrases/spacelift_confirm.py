import re
import subprocess
import sys
# backspace:false in the .json: the command erases ";;spacelift" and the space.
# AutoKey erased that space with a key GTK apps drop; typing it back the same
# way leaves ";;spacelift " in every app before the command starts.
erase = "12"
try:
    io = keyboard.mediator.interface
    queue, sync = io.queue, io.localDisplay.sync
    keyboard.mediator.send_string(" ")
    queue.put_nowait((sync, ()))
    queue.join()
except Exception:
    erase = "11"
# Several words with no space between them are a chain: __shortcut_chain.sh.
typed = sys._getframe(1).f_locals.get("buffer") or ""
chain = re.search(r"(?:;;[^\s;]+){2,}(?=\s$)", typed)
if not chain:
    subprocess.Popen(["/home/decoder/dev/dotfiles/scripts/__spacelift_confirm_pick.sh", erase])
else:
    extra = int(erase) - len(";;spacelift")
    subprocess.Popen(["/home/decoder/dev/dotfiles/scripts/__shortcut_chain.sh", str(len(chain.group()) + extra), chain.group()])

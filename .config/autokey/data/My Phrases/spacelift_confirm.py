import subprocess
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
subprocess.Popen(["/home/decoder/dev/dotfiles/scripts/__spacelift_confirm_pick.sh", erase])

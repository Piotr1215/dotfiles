import subprocess
# backspace:false in the .json: the command erases ";;skill" and the space.
# AutoKey erased that space with a key GTK apps drop; typing it back the same
# way leaves ";;skill " in every app before the command starts.
erase = "8"
try:
    io = keyboard.mediator.interface
    queue, sync = io.queue, io.localDisplay.sync
    keyboard.mediator.send_string(" ")
    queue.put_nowait((sync, ()))
    queue.join()
except Exception:
    erase = "7"
subprocess.Popen(["/home/decoder/dev/dotfiles/scripts/__value_picker.sh", "skills", erase])

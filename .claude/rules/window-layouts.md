---
paths:
  - "scripts/__layouts.sh"
---

# Debugging window management

For troubleshooting `scripts/__layouts.sh`:

- Add timestamp debugging (`echo "$(date +%T.%N): Action description"`) to identify where delays occur
- Avoid `--sync` flags with `xdotool windowsize/windowmove` operations, as they can cause significant delays (15+ seconds)
- For Firefox/Slack layouts, always activate Firefox first to ensure it's on the current workspace
- Use `set -x` to trace execution when debugging window management issues
- Firefox may appear full-screen if resize operations are applied before unmaximizing
- Use timeout commands (e.g., `timeout 5 xdotool command`) to prevent hanging on problematic operations

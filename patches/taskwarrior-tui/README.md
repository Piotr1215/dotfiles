# Taskwarrior TUI rebuild

The updater builds from `Piotr1215/taskwarrior-tui` main. It carries forward
any committed work in the installed build, including changes still waiting for a
PR to merge. The patches in this directory are kept for history.

Build a release binary without changing the installation:

```sh
scripts/__build_taskwarrior_tui.sh
```

Install a committed app change from a checkout. The installer combines that
commit with the fork and the installed source. It builds and runs an isolated
selection smoke test before it replaces the binary:

```sh
scripts/__build_taskwarrior_tui.sh --install --source ~/dev/taskwarrior-tui
```

Use `--source` for the first install when migrating an existing binary, and
point it at the checkout containing the changes you want to keep. A fresh
machine can omit `--source`. After the first install, set up automatic updates:

```sh
scripts/__build_taskwarrior_tui.sh --setup
```

The user timer checks for merges every five minutes and skips the build when the
installed source is current. A failed build, failed smoke test, or merge
conflict leaves the last verified build in place. If another installer replaces
the binary, the next check restores the saved build before fetching updates.
Already-open views pick up the replacement on their next launch.

The installer prints the source commit. The pinned source, verified binaries,
and replaced executables are under
`${XDG_STATE_HOME:-$HOME/.local/state}/taskwarrior-tui`. Check the service log
for install results:

```sh
journalctl --user -u taskwarrior-tui-update.service -n 40
```

To exercise an existing binary with isolated tasks, a test hook and stub desktop
commands:

```sh
python3 tests/python/taskwarrior_tui_selection_smoke.py /path/to/taskwarrior-tui \
  --start-hook tests/fixtures/taskwarrior-tui/on-modify-handoff.py
```

The smoke test covers selection signals, uppercase S, and lowercase s start and
stop. A started row must only stop. A started `+piotr` row must preserve window
layout and focus, with `HANDOFF_SWITCH=1` suppressing stop navigation. A row
without a start attribute keeps its handoff action. The test does not touch the
live task database or running views.

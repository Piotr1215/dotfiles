# Development Guidelines

`~/CLAUDE.md` links here, so every session under home loads this file.

## Decision tree

Before you decide, or ask Piotr to, stop at the first line that fits:

1. Can a rule, code or a check prove the answer? Let it decide, silently. "Always X" beats a fresh judgment each time.
2. Is there precedent, and does the evidence clearly favour one option? Weigh the cost of being wrong. If it is low or easy to undo, decide, act and say what you chose. If it is high, get more evidence first.
3. Is it truly novel (no precedent), high in consequence, or only his to authorize? Give Piotr one recommendation, the reason and the single step he owns. Never a menu.

Afterwards, if the same kind of decision will come back, move it one line up. Telling these three apart matters more than how much you get done. Detail: `~/.claude/docs/decision-ladder.md`.

## Heuristics

- Know your system, know your tools, assume nothing. Read the man page, the docs or the live state before you script against it (for tmux: `man tmux` on `send-keys`, `display-message`, `split-window`).
- "Looks good enough, ship it" is a bad heuristic. Prove it: run it on a real case, in a throwaway session where you can (`tmux new-session -d -s test_session`), before you ask Piotr to try it.
- Understand the need before you build. A question is not a request to build something.
- Extend what exists before you add something new. If you do add, name what you looked at and why it did not fit.
- Simplest thing that works, then stop: "clear screen + display output" beats "temp file + sed replacements".
- Correct beats cheap, and reliable beats fast.
- Subtract. Good work removes something Piotr has to remember, watch, decide or do by hand.

## Workflow

### Command output
- Keep command output quiet: drop echoes and redirect noise to `/dev/null`
- Use `command` to bypass aliases (`command cat` bypasses `alias cat=bat`)

### Tmux Scripting Best Practices
- Use `tmux send-keys -t pane "command"` for commands that should execute
- Omit `C-m` (Enter) when you want to type but not execute (e.g., `print -z`)
- Use `clear &&` to clean output before displaying results
- Be aware of shell aliases in tmux panes (use `command` prefix to bypass)

## Code Style Guidelines
- Scripts: Use `#!/usr/bin/env bash` with `set -eo pipefail`
- Documentation: Comment above each function explaining purpose
- Error handling: Use `>&2` for error messages, proper exit codes (exit 1)
- Tests:
  - Shell tests: `_test.sh` suffix with assertion and cleanup functions (two older files use `_tests.sh`)
  - Bats tests: `_test.bats` suffix with `@test` annotations

## Common Patterns
- Debug traces with `export PS4='+(${BASH_SOURCE}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'`
- IFS setting with `$'\n\t'` for safer word splitting
- Modular functions with single responsibilities
- Defensive coding with parameter validation
- when creating scripts never create v2 etc but modify existing ones

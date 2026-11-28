# Development Guidelines for Dotfiles Repository

## Workflow

### Documentation before implementation
- Read the relevant man pages and documentation before scripting against a tool
- Example: For tmux scripting, read `man tmux` sections on `send-keys`, `display-message`, `split-window`
- Verify tool behavior in the documentation rather than guessing it

### Test before presenting
- Create test cases to verify script behavior before asking user to test
- Use temporary test sessions/environments to validate changes
- Example: `tmux new-session -d -s test_session` to test tmux commands

### Simplicity first
- Start with the simplest solution
- Avoid overengineering (temp files, sed injection, complex pipelines)
- Example: "clear screen + display output" is simpler than "create temp file + sed replacements"

### Output Cleanliness
- Only produce output explicitly requested by user
- Suppress verbose command echoes and unnecessary information
- Use `command` to bypass aliases when needed (e.g., `command cat` bypasses `alias cat=bat`)
- Redirect noise to `/dev/null` when appropriate

### Tmux Scripting Best Practices
- Use `tmux send-keys -t pane "command"` for commands that should execute
- Omit `C-m` (Enter) when you want to type but not execute (e.g., `print -z`)
- Use `clear &&` to clean output before displaying results
- Be aware of shell aliases in tmux panes (use `command` prefix to bypass)

## Code Style Guidelines
- Scripts: Use `#!/usr/bin/env bash` with `set -eo pipefail`
- Naming: 
  - Scripts: Double underscore prefix (`__script_name.sh`)
  - Functions: Snake_case (`function_name()`)
  - Library scripts: `__lib_` prefix
  - Variables: Lowercase snake_case with `local` keyword
- Documentation: Comment above each function explaining purpose
- Error handling: Use `>&2` for error messages, proper exit codes (exit 1)
- Tests:
  - Shell tests: `_test.sh` suffix with assertion and cleanup functions (two older files use `_tests.sh`)
  - Bats tests: `_test.bats` suffix with `@test` annotations

## Common Patterns
- Source other scripts with `source ./__script_name.sh`
- Debug traces with `export PS4='+(${BASH_SOURCE}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'`
- IFS setting with `$'\n\t'` for safer word splitting
- Modular functions with single responsibilities
- Defensive coding with parameter validation
- when creating scripts never create v2 etc but modify existing ones

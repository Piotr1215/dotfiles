# Dotfiles commands

Run from the repo root.

- Install: `cd install && ./install.sh`
- Lint scripts: `shellcheck scripts/__*.sh`
- Run all shell tests: `cd tests/shell && bash detect_os_test.sh && bash lib_taskwarrior_interop_test.sh`
- Run single shell test: `bash tests/shell/lib_taskwarrior_interop_test.sh test_function_name`
- Run bats tests: `cd tests/bats && bats github_issue_sync_test.bats`
- Run specific bats test: `cd tests/bats && bats github_issue_sync_test.bats --filter "test_name"`
- Run python tests: `cd tests/python && python -m pytest test_*.py -v`
- Create symlinks: `stow --target=/home/[USER]/.config/[TARGET] [SOURCE]`
- Add to dotfiles: `./scripts/__dotfiles_adder.sh [PATH_TO_FILE]`

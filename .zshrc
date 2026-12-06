# zmodload zsh/zprof
zmodload zsh/mapfile # Bring mapfile functionality similar to bash
typeset -U path  # Dedupe PATH
path=($path)     # Force deduplication of inherited PATH

# Path to your oh-my-zsh installation.
export ZSH="${HOME}/.oh-my-zsh"
export XDG_CONFIG_HOME="$HOME/.config"
export CLAUDE_KEEP_WORKTREE=1  # Prevent auto-cleanup of git worktrees
DISABLE_AUTO_UPDATE=true
DISABLE_MAGIC_FUNCTIONS=true
ZSH_AUTOSUGGEST_MANUAL_REBIND=1
ZSH_AUTOSUGGEST_PARTIAL_ACCEPT_WIDGETS=(forward-word)
bindkey '^[[1;5C' forward-word  # Ctrl+Right Arrow
export XCURSOR_SIZE=24

if [[ -z ${TMUX+X}${ZSH_SCRIPT+X}${ZSH_EXECUTION_STRING+X} ]] && [[ "$(tty)" != /dev/tty* ]]; then
  tmuxinator start poke
fi

ZSH_THEME="simple" #Best theme ever
# autoload -Uz compinit
# compinit -d "${ZDOTDIR:-$HOME}/.zcompdump" -C
source /home/decoder/.config/broot/launcher/bash/br

function y() {
	local tmp="$(mktemp -t "yazi-cwd.XXXXXX")" cwd
	yazi "$@" --cwd-file="$tmp"
	if cwd="$(command cat -- "$tmp")" && [ -n "$cwd" ] && [ "$cwd" != "$PWD" ]; then
		builtin cd -- "$cwd"
	fi
	rm -f -- "$tmp"
}

# Add completions to this path, file names must start with underscore
fpath=(${HOME}/dev/dotfiles/.zsh/completions $fpath)

# PUGINS & MODULES
# fzf-tab should be last because it binds to ^I
zstyle ':zledit:' binding '^X^X'  # Ctrl+X Ctrl+X to trigger zledit
zstyle ':zledit:' picker fzf
zstyle ':zledit:' picker-opts '--reverse --border --prompt="JUMP → "'
zstyle ':zledit:' config ~/.config/zledit/config.toml
plugins=(z kubectl zsh-autosuggestions zsh-syntax-highlighting web-search colored-man-pages sudo zledit)
source /home/decoder/dev/fzf-tab/fzf-tab.plugin.zsh
source $ZSH/oh-my-zsh.sh

# source ~/dev/dotfiles/.zsh/completions/just_completions.zsh
# source ${HOME}/dev/dotfiles/.zsh/completions/talos_completions.zsh

# Set ZSH_CUSTOM dir if env var not present
if [[ -z "$ZSH_CUSTOM" ]]; then
    ZSH_CUSTOM="$ZSH/custom"
fi

# Don't run the completion function when being source-ed or eval-ed
if [ "$funcstack[1]" = "_k3d" ]; then
    _k3d
fi

# Exclude cache and temporary directories from zoxide
export _ZO_EXCLUDE_DIRS="$HOME/.cache:$HOME/.cache/*"
eval "$(zoxide init zsh)"

# Directory history
setopt AUTO_PUSHD                  # pushes the old directory onto the stack
setopt PUSHD_MINUS                 # exchange the meanings of '+' and '-'
setopt CDABLE_VARS                 # expand the expression (allows 'cd -2/tmp')
setopt extended_glob
zstyle ':fzf-tab:*' fzf-command ftb-tmux-popup
# disable sort when completing `git checkout`
zstyle ':completion:*:git-checkout:*' sort false
# set descriptions format to enable group support
# NOTE: don't use escape sequences here, fzf-tab will ignore them
zstyle ':completion:*:descriptions' format '[%d]'
# set list-colors to enable filename colorizing
zstyle ':completion:*' list-colors ${(s.:.)LS_COLORS}
# force zsh not to show completion menu, which allows fzf-tab to capture the unambiguous prefix
zstyle ':completion:*' menu no
zstyle ':completion:*' use-cache on
# Let TAB expand global aliases (A, C, G, L, R ...) in place, so completion
# can see the real command behind them instead of an opaque single letter.
zstyle ':completion:*' completer _expand_alias _complete _ignored
zstyle ':completion:*:expand-alias:*' global true
zstyle ':completion:*' cache-path $ZSH_CACHE_DIR
# preview directory's content with eza when completing cd
zstyle ':fzf-tab:complete:cd:*' fzf-preview 'eza -1 --color=always $realpath'
# switch group using `<` and `>`
zstyle ':fzf-tab:*' switch-group '<' '>'
zstyle ':fzf-tab:*' popup-min-size 75 20

# Turn history on to have cd - history
SAVEHIST=100000
HISTSIZE=100000

setopt append_history           # append
setopt hist_ignore_all_dups     # no duplicate
unsetopt hist_ignore_space      # ignore space prefixed commands
setopt hist_reduce_blanks       # trim blanks
setopt hist_verify              # show before executing history commands
setopt inc_append_history       # add commands as they are typed, don't wait until shell exit 
setopt share_history            # share hist between sessions
setopt bang_hist                # !keyword
HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history

# Gnome related Settings
# Enable animations
gsettings set org.gnome.desktop.interface enable-animations true

# Completions and scripts
# source ~/.oh-my-zsh/plugins/tmuxinator/_mst 
# source ~/.oh-my-zsh/plugins/tmuxinator/_ms
source ~/.zsh/completions/*
source ~/dev/dotfiles/scripts/__gh_cli.sh
# Source functions and aliases. Aliases are for Piotr's convenience, so agent
# shells (Claude Code snapshots them into every Bash call, Codex sources this
# file) skip them and get coreutils and real tools under their own names,
# oh-my-zsh's ls and grep flavours included (its grep skips .git and .venv).
# On 6 Dec 2026 `$(ls ...)` in an agent loop got eza's colored long columns,
# one cage per word, 518M copied each. A command agents need goes on PATH as a
# script or symlink (~/.local/bin/said, ~/.local/bin/jev), never as an alias.
if [[ -n $CLAUDECODE || -n $CODEX_MANAGED_BY_NPM ]]; then
    unalias ls grep egrep fgrep 2>/dev/null
    # Agents must be able to trust a search result. rg reads ~/.ripgreprc
    # (--hidden, skip .git); fd has no config file, so without this plain fd
    # missed every dot-path (.zshrc, .claude/) and said a file did not exist.
    # Same rules as rg; --no-hidden or `command fd` opts out.
    fd() { command fd --hidden --exclude .git "$@"; }
else
    source ~/.zsh_aliases
fi
source ~/.zsh_functions
source ~/.zsh_abbreviations
source ~/.zsh_claude

if [[ $(uname -s) == Linux ]]; then
  eval $(dircolors -p | sed -e 's/DIR 01;34/DIR 01;36/' | dircolors /dev/stdin)
else
  export CLICOLOR=YES
  export LSCOLORS="Gxfxcxdxbxegedabagacad"
  export TERM=alacritty
  # This prevents the 'too many files error' when running PackerSync
  ulimit -n 10240
fi

# EXPORT & PATH
export XDG_CONFIG_HOME=~/.config
export XDG_CONFIG_DIRS=/home/decoder/dev/dotfiles/.config/nvim:$XDG_CONFIG_DIRS
export FZF_DEFAULT_COMMAND='fd --hidden --exclude .git'
export FZF_CTRL_T_COMMAND='fd --hidden'
export FZF_ALT_C_COMMAND='fd --hidden'
export GOBIN=$HOME/go/bin

# PATH additions (each path added once)
export PATH=$HOME/.local/bin:$PATH
export PATH=$HOME/.nimble/bin:$PATH
export PATH="${KREW_ROOT:-$HOME/.krew}/bin:$PATH"
export PATH=$HOME/scripts:$PATH
export PATH=$HOME/go/bin:$PATH
export PATH=$HOME/go:$PATH
export PATH=/usr/local/go/bin:$PATH
export PATH=$HOME/.claude/scripts:$PATH
export PATH=$PATH:$HOME/.istioctl/bin
export PATH=$PATH:$HOME/dev/dotfiles/scripts
export PATH=$PATH:$HOME/.luarocks/bin
export PATH=$PATH:$HOME/.arkade/bin/
export FONTCONFIG_PATH=/etc/fonts
export GH_USER=Piotr1215
export STARSHIP_CONFIG=${HOME}/.config/starship.toml
export PLANTUML_LIMIT_SIZE=8192
export DEMODIR=${HOME}/dev/crossplane-scenarios
export git_main_branch=main
export PATH="$HOME/.yarn/bin:$HOME/.config/yarn/global/node_modules/.bin:$PATH"
export PATH=$PATH:${HOME}/bin
export RIPGREP_CONFIG_PATH=$HOME/.ripgreprc
export COLLECT_LEARNINGS_OPT_OUT=true  # Opt out of collecting learning data
export CLIPBOARD_NOGUI=0  # Enable GUI-based clipboard operations
export WEATHER_LOCATION=Mittelbuchen

if [ -d "$HOME/.dotnet/tools" ] ; then
    PATH="$HOME/.dotnet/tools:$PATH"
fi

# source ~/.github_variables

source <(fzf --zsh)
# zvm removed - using zledit now

function pex() {
    pet exec
}

function psx() {
    pet exec -q $1
}
function prev() {
  PREV=$(fc -lrn | head -n 1)
  sh -c "pet new -t  `printf %q "$PREV"`"
}

function email_analysis() {
    local cmd
    cmd="$HOME/.config/mutt/scripts/__mail_inbox_extractor.py | fabric -sp email-organizer; echo -e '\nPress any key to close...'; read -k1"
    alacritty --working-directory "$(pwd)" -e zsh -c "$cmd"
}
zle -N email_analysis
bindkey "^X^M" email_analysis

function open_file_git_staged() {
   __open-file-git-staged.sh 
}

# Binds Ctrl+Alt+O to open_file_git
bindkey "^[^O" open_file_git_staged       # Ctrl+Alt+O: Opens file in git staged
zle -N open_file_git_staged

# Unified function definition
function output_file_path() {
    local search_dir="$1"
    
    # Use fd or find to list files and pipe into fzf for selection
    local selected_file=$(fd . "$search_dir" | fzf)

    # Check if a file was selected
    if [[ -n $selected_file ]]; then
        # Convert to absolute path (realpath can also be used)
        local absolute_path=$(realpath "$selected_file")

        # Append the selected file's path to the current command line
        BUFFER="$BUFFER $absolute_path"
        CURSOR=$#BUFFER  # Move cursor to the end of the line
    fi

    zle reset-prompt  # Redraw the prompt to reflect the updated BUFFER
    zle .redisplay  # Explicitly request a redisplay
}

zle -N output_file_path

source /home/decoder/dev/dotfiles/scripts/__grep_and_open.sh
bindkey -s '^[q' 'gif\n'                  # Alt+q: Inserts 'gif' and a newline


# Wrapper functions for key bindings
function output_file_path_current() {
    output_file_path "."
}

function output_file_path_home() {
    output_file_path "$HOME"
}

zle -N output_file_path_current
zle -N output_file_path_home
bindkey '^[f' output_file_path_current # Alt+f: Outputs current file path
bindkey '^[F' output_file_path_home # Alt+Shift+F: Outputs home file path

function toggle_window_pinned() {
 ~/dev/dotfiles/scripts/__toggle_keep_top.sh 
}
zle -N toggle_window_pinned
bindkey '^[w' toggle_window_pinned        # Alt+w: Toggles window pinned state

function pet-select() {
  RBUFFER=$(/home/decoder/dev/dotfiles/scripts/__snippet_current_pane.sh)
  if [[ "$RBUFFER" =~ ^"xdg-open" ]]; then
    eval "$RBUFFER" 
    zle send-break  # This will exit the current command line
  else
    CURSOR=$#BUFFER
    zle redisplay
  fi
}

zle -N pet-select
stty -ixon
bindkey '^s' pet-select                   # Ctrl+s: Selects pet snippet

# ctrl-y copies the highlighted path and closes, same as M-x. zoxide passes its
# own fzf flags as arguments and only reads FZF_DEFAULT_OPTS, so the bind rides
# there; {2..} is the path, field 1 is the score. An empty pick (Esc, ctrl-y)
# keeps the command line instead of wiping it.
function zoxider() {
  local dir
  dir=$(FZF_DEFAULT_OPTS="$FZF_DEFAULT_OPTS --bind='ctrl-y:execute-silent($HOME/dev/dotfiles/scripts/__copy_path_with_notification.sh {2..})+abort'" zoxide query -i) || { zle reset-prompt; return }
  BUFFER=$dir
  zle accept-line
}

zle -N zoxider
bindkey '^[j' zoxider                     # Alt+j: Executes zoxider command

function f_enter() {
  BUFFER="__open-file.sh"
  zle accept-line
}

zle -N f_enter
bindkey '^f' f_enter                      # Ctrl+f: Enters f mode

function paste_file_content() {
    LBUFFER="xclip -o -sel clipboard > "
    zle recursive-edit
    local filename="${BUFFER##* }"
    sleep 0.1
    eval "$BUFFER"
    echo ""
    echo "Content:"
    tail "$filename" | ccze -A
    if [[ "$filename" =~ \.(sh|py)$ ]]; then
        chmod +x "$filename"
        echo "$filename is a script, making executable"
    fi
    zle accept-line
}
zle -N paste_file_content
bindkey '^X^P' paste_file_content

function copy_file_content() {
  local selected_file
  zle -I
  selected_file=$(fd --type f | fzf --height 40% --reverse)
  if [[ -n "$selected_file" ]]; then
      xclip -selection clipboard < "$selected_file"
      echo -n "File $selected_file content copied"
  else
    zle -M "No file selected."
  fi
  zle accept-line
}

zle -N copy_file_content
bindkey '^X^Y' copy_file_content

function copy_file_path() {
  local selected_file
  local full_path
  selected_file=$(fd --type f | fzf --height 40% --reverse)
  if [[ -n "$selected_file" ]]; then
      full_path=$(realpath "$selected_file")
      echo -n "$full_path" | xclip -selection clipboard
      echo -n "File path $full_path copied"
  else
    zle -M "No file selected."
  fi
  zle accept-line
}

zle -N copy_file_path
bindkey '^XY' copy_file_path

# zle -N open_logg
# bindkey '^l' open_logg

function f_git_enter() {
  BUFFER="__open-file-git.sh"
  zle accept-line
}

zle -N f_git_enter
bindkey '^o' f_git_enter                      # Ctrl+o: Enters git mode
copy-line-to-clipboard() {
  echo -n $BUFFER | xclip -selection clipboard
}
zle -N copy-line-to-clipboard
bindkey '^Y' copy-line-to-clipboard       # Ctrl+Y: Copies line to clipboard

# How __text_rewrite.sh (;;claude, ;;codex) reads and replaces the command line,
# byte for byte: Ctrl+Y's echo turns a backslash-t in the line into a tab.
text-rewrite-dump() { print -rn -- "$BUFFER" >| "${XDG_RUNTIME_DIR:-/run/user/$UID}/text-rewrite.line"; }
text-rewrite-load() {
  local new="${XDG_RUNTIME_DIR:-/run/user/$UID}/text-rewrite.new"
  [[ -r $new ]] || return 1
  BUFFER="$(<$new)"
  CURSOR=$#BUFFER
  command rm -f -- "$new"
}
zle -N text-rewrite-dump
zle -N text-rewrite-load
bindkey '^X^A' text-rewrite-dump          # Ctrl+X Ctrl+A: Writes the line out for ;;claude
bindkey '^X^L' text-rewrite-load          # Ctrl+X Ctrl+L: Takes the rewritten line

# A pipe alias binds only to the last command, so `a; b C` copies b alone.
# Wrap a line of several commands that ends in C or CC in braces before running
# it, so the alias gets the whole line. The group runs in a subshell: a cd or
# export on that line does not stick.
wrap-clip-alias-line() {
  setopt localoptions extendedglob
  unset __clip_typed_line
  local typed=$BUFFER body clip
  # A line recalled before the history hook below existed may carry the
  # braces already; unwrap it so they never stack.
  if [[ $typed == $'{\n'*$'\n} 'C(|C)[[:space:]]# ]]; then
    clip=${${typed%%[[:space:]]#}##*[[:space:]]}
    body=${${typed#$'{\n'}%$'\n} '*}
    typed="$body $clip"
  fi
  # PREBUFFER holds earlier lines of an unfinished command; leave those alone.
  if [[ -z $PREBUFFER && $typed =~ $'[;&|\n]' && $typed =~ '[[:space:]]C{1,2}[[:space:]]*$' ]]; then
    body=${typed%%[[:space:]]#}
    clip=${body##*[[:space:]]}
    body=${body%[[:space:]]$clip}
    BUFFER=$'{\n'"$body"$'\n} '"$clip"
    __clip_typed_line=$typed
  fi
  # Hand off to the F floating-pane widget (.zsh/float-command.zsh) when loaded.
  if (( ${+widgets[_float_command_accept_line]} )); then
    zle _float_command_accept_line
  else
    zle accept-line
  fi
}
zle -N wrap-clip-alias-line

# History keeps the line as typed, not the braces wrap-clip-alias-line added.
__clip_alias_history() {
  [[ -n $__clip_typed_line ]] || return 0
  print -sr -- "$__clip_typed_line"
  unset __clip_typed_line
  return 1
}
zshaddhistory_functions+=(__clip_alias_history)
bindkey '^@' autosuggest-accept           # Ctrl+@: Accepts autosuggestion

# Ctrl+X Ctrl+W : frequency-ranked history-word completion (replaces the word under the cursor).
# Like an IDE dropdown - type "kube", hit the chord, pick "kubectl" from your most-used words.
fzf-history-word() {
  local prefix=${LBUFFER##* }
  local word
  word=$(fc -ln 1 \
    | tr -cs 'A-Za-z0-9_./:@%+-' '\n' \
    | grep -vE '^-' \
    | grep -E '^.{2,}$' \
    | sort | uniq -c | sort -rn \
    | sed -E 's/^ *[0-9]+ //' \
    | fzf --no-sort --height 40% --reverse --query "$prefix" --prompt 'history-word> ') \
    || { zle redisplay; return }
  LBUFFER="${LBUFFER%$prefix}$word"
  zle reset-prompt
}
zle -N fzf-history-word
bindkey '^X^W' fzf-history-word           # Ctrl+X Ctrl+W: frequency-ranked history-word completion

# Ctrl+X w: complete words, phrases, lines, or structured spans from pane + history.
source "$HOME/dev/dotfiles/.zsh/pane-text-completion.zsh"

bindkey '^Xm' set-mark-command            # Ctrl+X m: Set mark for ^X^X
bindkey '^X^T' transpose-words            # Ctrl+X Ctrl+T: Transposes words

# Inline search-replace widget
autoload -Uz replace-string replace-string-again
zle -N replace-string
zle -N replace-string-again
bindkey '^X^R' replace-string             # Ctrl+X Ctrl+R: Search-replace in line
bindkey '^X^N' replace-string-again       # Ctrl+X Ctrl+N: Repeat last replace
# Shift+Enter: newline without running, as in Claude Code. Alacritty sends ESC CR
# for Shift+Enter, the same bytes as Alt+Enter, so both keys insert the newline.
bindkey '^[^M' self-insert-unmeta
source /home/decoder/dev/dotfiles/.zsh/float-command.zsh
# Enter: wrap `a; b C` lines, then run through the float widget. Bound after
# float-command.zsh, which binds the same keys.
bindkey '^M' wrap-clip-alias-line
bindkey '^J' wrap-clip-alias-line

# edit-command-line in $PWD so editor gets local file context
function edit-command-line-here() {
    local tmpfile="$PWD/.zsh_edit_$$.zsh"
    print -r -- "$BUFFER" > "$tmpfile"
    exec </dev/tty
    ${VISUAL:-${EDITOR:-vi}} "$tmpfile"
    BUFFER="$(<"$tmpfile")"
    CURSOR=$#BUFFER
    command rm -f "$tmpfile"
    zle redisplay
}
zle -N edit-command-line-here
bindkey '^X^E' edit-command-line-here


function g_checkout_branch () {
  BUFFER='gco'
  zle accept-line
}
zle -N g_checkout_branch
bindkey '^x^g' g_checkout_branch

# Function to edit systemd user services
function edit_systemd_service() {
    /home/decoder/dev/dotfiles/scripts/__edit_systemd_service.sh
}

# Binds Ctrl+X Ctrl+S to edit_systemd_service
bindkey "^X^S" edit_systemd_service
zle -N edit_systemd_service

stty -ixon

kubectl() {
    unfunction "$0"
    autoload -Uz compinit && compinit -C
    source <(command kubectl completion zsh)
    $0 "$@"
}

vcluster() {
    unfunction "$0"
    autoload -Uz compinit && compinit -C
    source <(command vcluster completion zsh)
    compdef v=vcluster
    $0 "$@"
}

# Prompt
source ${HOME}/kube-ps1/kube-ps1.sh
PROMPT='$(kube_ps1)'$PROMPT
PROMPT="$PROMPT"$'\n→ '

# OSC 133 prompt markers for nvim terminal (]] and [[ to jump between prompts)
precmd() { print -Pn "\e]133;A\e\\" }

# [[ -s "/home/decoder/.gvm/scripts/gvm" ]] && source "/home/decoder/.gvm/scripts/gvm"

eval "$(direnv hook zsh)"

# Let direnv drive Kubernetes by default. An explicit `kctx use` latches a
# pane-local override; release it to restore direnv or unset KUBECONFIG.
autoload -Uz add-zsh-hook
source "$HOME/dev/dotfiles/scripts/__kctx_zsh_hook.zsh"
add-zsh-hook -d precmd __kctx_apply_pane_override 2>/dev/null
add-zsh-hook -d preexec __kctx_apply_pane_override 2>/dev/null
add-zsh-hook precmd __kctx_apply_pane_override
add-zsh-hook preexec __kctx_apply_pane_override

eval "$(starship init zsh)"

if [ -f "$HOME/.cargo/env" ]; then
    . "$HOME/.cargo/env"
fi

if [ -f "/home/decoder/.config/fabric/fabric-bootstrap.inc" ]; then . "/home/decoder/.config/fabric/fabric-bootstrap.inc"; fi

# The next line updates PATH for the Google Cloud SDK.
if [ -f '/home/decoder/dev/google-cloud-sdk/path.zsh.inc' ]; then . '/home/decoder/dev/google-cloud-sdk/path.zsh.inc'; fi

# The next line enables shell command completion for gcloud.
if [ -f '/home/decoder/dev/google-cloud-sdk/completion.zsh.inc' ]; then . '/home/decoder/dev/google-cloud-sdk/completion.zsh.inc'; fi

# zprof > /tmp/zprof.out
export PATH=/home/decoder/.npm-global/bin:$PATH
typeset -U path && path=($path)  # Final deduplication
export PUPPETEER_EXECUTABLE_PATH=/usr/bin/google-chrome
alias stats="~/.claude/dashboards/claude-dashboard-swap.sh"

# bastion secret helpers (touch-gated secrets via YubiKey): sec / secadd / secfile
source ~/.config/age/secret.zsh

# password-store helpers (session secrets direnv autoloads, no gate): passfromenv
source ~/.config/pass/pass.zsh

# deno on PATH: yt-dlp wants a JS runtime for YouTube player extraction and warns
# on every invocation without one. Guarded like the cargo line above, since this
# file is stowed on machines that have no deno.
if [ -f "$HOME/.deno/env" ]; then
    . "$HOME/.deno/env"
fi

# sqz — context intelligence layer (auto-installed)
sqz_run() {
    "$@" 2>&1 | SQZ_CMD="$*" sqz compress
}
sqz_sudo() {
    sudo "$@" 2>&1 | SQZ_CMD="sudo $*" sqz compress
}

# opencode
export PATH=/home/decoder/.opencode/bin:$PATH

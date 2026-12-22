#!/usr/bin/env bash
set -eo pipefail
IFS=$'\n\t'

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
	cat <<-EOF
	Usage: $(basename "$0") [--help]

	A small fzf board of two-state toggles. Each row shows a state tag and a name:

	  [on ] reading-margin
	  [off] timeoff-mode
	  [?? ] something-unreadable

	KEYS:
	  enter     flip the selected toggle(s), the board stays open and re-renders
	  tab       multi-select, then enter flips all of them
	  ctrl-r    re-read every state
	  ctrl-e    the toggle's own editor when registered, else the config
	  ctrl-a    open a Claude session in the toggle's code folder, waiting for instructions
	  esc       back to the launching picker, when there is one
	  ctrl-c    quit everything, including the launching picker

	OPTIONS:
	  --return-marker <file>   touch <file> on a soft exit (esc) so a wrapping
	                           picker knows to restart; ctrl-c leaves no marker

	CONFIG:
	  Plain bash, sourced at startup. Each toggle is registered with:

	    toggle_register "<name>" "<status>" "<on>" "<off>" \
	        ["<description>"] ["<on-label>" "<off-label>"]

	  The three actions are bash function names or single shell commands.
	  The optional description is a short paragraph shown in the preview.
	  Labels rename the two states for display (speak/base, active/disabled);
	  the model underneath stays binary on/off.

	  toggle_edit_action "<name>" "<command>" gives a toggle its own ctrl-e
	  editor (a systemd toggle opens its unit file); default is the conf.
	  toggle_info_action "<name>" "<command>" adds live, read-only output
	  to the toggle's preview, printed under its state.
	  toggle_units "<name>" "<follows|needs|always>" <unit>... registers user units.
	  toggle_health_action "<name>" "<command>" registers a read-only probe.
	  Probe exit 0 is healthy, 1 degraded, and other exits unknown.
	  The status action reports the state through its exit code:
	    0 = on, 1 = off, any other code = unreadable (renders "[?? ]").
	  The on/off actions set that state explicitly, they never blind-flip.
	  A composite action is a function with several steps: it runs them in
	  order and stops at the first failure.

	AGENT VIEW:
	  __json                   one JSON object per toggle
	  __history [name]         last 20 flips, optionally filtered by name
	  __health                 non-ok backing health, exit 0, 1 or 3
	  __expected-down          units deliberately stopped by follows toggles
	  __run <name> on|off      set a toggle and record the result

	ENVIRONMENT:
	  TOGGLES_CONF        config file (default: <script dir>/__toggles.conf)
	  TOGGLES_STATE_DIR   last-result files and flips.log (default: ~/.local/state/toggles)
	  TOGGLES_TMUX        tmux binary (default: tmux)
	  TOGGLES_SYSTEMCTL   systemctl binary for backing health (default: systemctl)
	EOF
	exit 0
fi

SELF="$(readlink -f "$0")"
SCRIPT_DIR="$(dirname "$SELF")"
: "${TOGGLES_CONF:=${SCRIPT_DIR}/__toggles.conf}"
: "${TOGGLES_STATE_DIR:=${HOME}/.local/state/toggles}"

# Soft exits touch this file so a wrapping picker knows to restart itself.
RETURN_MARKER=""
if [[ "${1:-}" == "--return-marker" ]]; then
	RETURN_MARKER="${2:-}"
	shift 2 || { printf 'toggles: --return-marker needs a path\n' >&2; exit 2; }
fi

# Registry, filled by toggle_register calls from the config file.
TOGGLE_ORDER=()
declare -A TOGGLE_STATUS=()
declare -A TOGGLE_ON=()
declare -A TOGGLE_OFF=()
declare -A TOGGLE_DESC=()
declare -A TOGGLE_LABEL_ON=()
declare -A TOGGLE_LABEL_OFF=()
declare -A TOGGLE_EDIT=()
declare -A TOGGLE_INFO=()
declare -A TOGGLE_UNIT_MODE=()
declare -A TOGGLE_UNITS=()
declare -A TOGGLE_HEALTH_ACTION=()

# Results of the last action run. Globals rather than a captured stdout because
# callers need the output and the exit code together.
RUN_OUTPUT=""
TOGGLES_NET_PLACE="${TOGGLES_NET_PLACE:-$HOME/.claude/scripts/__net_place.sh}"
RUN_RC=0

# Register a toggle. This is the only API the config file uses. The fifth
# argument is an optional short description shown in the preview panel; the
# sixth and seventh rename the two states for display (speak/base,
# active/disabled). The model underneath stays binary on/off.
toggle_register() {
	local name="$1" status_action="$2" on_action="$3" off_action="$4" desc="${5:-}"
	local label_on="${6:-on}" label_off="${7:-off}"
	if [[ -z "$name" || -z "$status_action" || -z "$on_action" || -z "$off_action" ]]; then
		printf 'toggles: toggle_register needs name, status, on and off actions\n' >&2
		return 1
	fi
	if [[ -n "${TOGGLE_STATUS[$name]:-}" ]]; then
		printf 'toggles: duplicate toggle "%s" in %s\n' "$name" "$TOGGLES_CONF" >&2
		return 1
	fi
	TOGGLE_ORDER+=("$name")
	TOGGLE_STATUS["$name"]="$status_action"
	TOGGLE_ON["$name"]="$on_action"
	TOGGLE_OFF["$name"]="$off_action"
	TOGGLE_DESC["$name"]="$desc"
	TOGGLE_LABEL_ON["$name"]="$label_on"
	TOGGLE_LABEL_OFF["$name"]="$label_off"
}

# Optional per-toggle editor for ctrl-e: a command or function name run in
# the popup terminal, so TUIs work. Without one, ctrl-e opens the conf.
toggle_edit_action() {
	local name="$1" action="$2"
	if [[ -z "$name" || -z "$action" ]]; then
		printf 'toggles: toggle_edit_action needs a name and an action\n' >&2
		return 1
	fi
	TOGGLE_EDIT["$name"]="$action"
}

# Optional per-toggle live info for the preview: a read-only command or
# function whose output the preview prints under the state, so a toggle can
# show what it is doing (counts, last events), not just whether it is on. It
# runs on every cursor move, so like a status action it must not write state.
toggle_info_action() {
	local name="$1" action="$2"
	if [[ -z "$name" || -z "$action" ]]; then
		printf 'toggles: toggle_info_action needs a name and an action\n' >&2
		return 1
	fi
	TOGGLE_INFO["$name"]="$action"
}

# Register the systemd user units and their relation to a toggle's state.
toggle_units() {
	local name="${1:-}" mode="${2:-}" unit
	shift 2 || return 1
	if [[ -z "${TOGGLE_STATUS[$name]:-}" || ! "$mode" =~ ^(follows|needs|always)$ || $# -eq 0 ]]; then
		printf 'toggles: invalid unit registration for "%s"\n' "$name" >&2
		return 1
	fi
	TOGGLE_UNIT_MODE["$name"]="$mode"
	TOGGLE_UNITS["$name"]=''
	for unit in "$@"; do TOGGLE_UNITS["$name"]+="${unit}"$'\n'; done
}

# Register a read-only probe for non-systemd backing.
toggle_health_action() {
	local name="${1:-}" action="${2:-}"
	if [[ -z "${TOGGLE_STATUS[$name]:-}" || -z "$action" ]]; then
		printf 'toggles: invalid health action for "%s"\n' "$name" >&2
		return 1
	fi
	TOGGLE_HEALTH_ACTION["$name"]="$action"
}

# Run a toggle's info action, combined stdout+stderr, capped so a chatty
# command cannot push the rest of the preview off screen.
toggle_info() {
	local name="$1"
	( set +e; eval "${TOGGLE_INFO[$name]}" ) 2>&1 | head -n 40
}

# Ctrl-e: run the highlighted toggle's own editor when registered, otherwise
# open the config.
toggle_edit() {
	local name
	name="$(toggle_name_from_row "${1:-}")"
	if [[ -n "$name" && -n "${TOGGLE_EDIT[$name]:-}" ]]; then
		eval "${TOGGLE_EDIT[$name]}"
	else
		"${EDITOR:-nvim}" "$TOGGLES_CONF"
	fi
}

# Display label for an internal state word. on/off stay the engine's truth;
# labels only change what the board and the preview print.
toggle_label() {
	local name="$1" state="$2"
	case "$state" in
		on) printf '%s\n' "${TOGGLE_LABEL_ON[$name]:-on}" ;;
		off) printf '%s\n' "${TOGGLE_LABEL_OFF[$name]:-off}" ;;
		*) printf '??\n' ;;
	esac
}

# Widest label on the board, so the tag column stays aligned.
toggle_tag_width() {
	local name label width=2
	for name in "${TOGGLE_ORDER[@]}"; do
		for label in "${TOGGLE_LABEL_ON[$name]}" "${TOGGLE_LABEL_OFF[$name]}"; do
			if (( ${#label} > width )); then
				width=${#label}
			fi
		done
	done
	printf '%s\n' "$width"
}

# Read a toggle's status action, capturing combined stdout+stderr into
# RUN_OUTPUT and the exit code into RUN_RC. A nonzero result here is data, not
# a failure, so this one deliberately runs without errexit.
toggle_read_status() {
	local name="$1"
	local restore_errexit=false
	if [[ $- == *e* ]]; then
		restore_errexit=true
	fi
	set +e
	RUN_OUTPUT="$( ( set +e; eval "${TOGGLE_STATUS[$name]}" ) 2>&1 )"
	RUN_RC=$?
	if [[ "$restore_errexit" == true ]]; then
		set -e
	fi
}

# Drive a toggle to a target state, capturing combined stdout+stderr into
# RUN_OUTPUT and the exit code into RUN_RC.
#
# The action runs in a fresh bash process rather than a subshell, and that is
# load-bearing for composites. Bash ignores errexit for the entire dynamic
# extent of a command sitting in a conditional context (an `if`, or a `|| true`
# anywhere up the call chain), and the suppression reaches inside subshells even
# when they `set -e` themselves: the composite would sail past its failing step
# and report success. A separate process starts from a clean slate, so "stop at
# the first failure" holds no matter how a caller wraps this.
toggle_apply() {
	local name="$1" target="$2"
	local restore_errexit=false
	if [[ $- == *e* ]]; then
		restore_errexit=true
	fi
	set +e
	RUN_OUTPUT="$(TOGGLES_NESTED=1 "$SELF" __run "$name" "$target" 2>&1)"
	RUN_RC=$?
	if [[ "$restore_errexit" == true ]]; then
		set -e
	fi
}

# Body of the __run subcommand: execute one action with errexit on, so a
# composite stops at its first failing step and exits with that step's code.
toggle_exec_action() {
	local name="$1" target="$2" action
	if [[ -z "${TOGGLE_STATUS[$name]:-}" ]]; then
		printf 'toggles: unknown toggle "%s"\n' "$name" >&2
		return 1
	fi
	if [[ "$target" == on ]]; then
		action="${TOGGLE_ON[$name]}"
	else
		action="${TOGGLE_OFF[$name]}"
	fi
	set -e
	eval "$action"
}

# Translate a status action's exit code into a state word.
toggle_state_word() {
	case "$1" in
		0) printf 'on\n' ;;
		1) printf 'off\n' ;;
		*) printf 'unknown\n' ;;
	esac
}

# Read one toggle's current state, printing on, off or unknown.
toggle_state() {
	local name="$1"
	toggle_read_status "$name"
	toggle_state_word "$RUN_RC"
}

# Path of the file holding a toggle's last flip result.
toggle_state_file() {
	local safe="${1//[^A-Za-z0-9_-]/_}"
	printf '%s/%s.last\n' "$TOGGLES_STATE_DIR" "$safe"
}

# Strip the "[on ] " tag so fzf can pass a board row through untouched.
# Tags are label-width, so anything bracketed counts.
toggle_name_from_row() {
	local row="$1"
	if [[ "$row" =~ ^\[[^]]*\][[:space:]](.+)$ ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
	else
		printf '%s\n' "$row"
	fi
}

# Find the code's repository, or its directory when it is outside a repository.
toggle_code_dir() {
	local name="$1" path dir root
	if [[ "${TOGGLE_DESC[$name]:-}" =~ Code:[[:space:]]+([^[:space:]]+) ]]; then
		path="${BASH_REMATCH[1]}"
		while [[ "$path" == *[.,\;:!\?\)\]] ]]; do
			path="${path%?}"
		done
		if [[ "$path" == \~/* ]]; then
			path="${HOME}/${path#\~/}"
		fi
		if [[ -e "$path" ]]; then
			if [[ -d "$path" ]]; then dir="$path"; else dir="$(dirname "$path")"; fi
			root="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || root="$dir"
			printf '%s\n' "$root"
			return
		fi
	fi
	dir="$(dirname "$TOGGLES_CONF")"
	root="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || root="$dir"
	printf '%s\n' "$root"
}

# Open an interactive shell so its c alias can start the waiting session.
toggle_agent() {
	local name dir pane prompt
	name="$(toggle_name_from_row "${1:-}")"
	if [[ -z "$name" || -z "${TOGGLE_STATUS[$name]:-}" ]]; then
		printf 'toggles: unknown toggle "%s"\n' "$name" >&2
		return 1
	fi
	if [[ -z "${TMUX:-}" ]]; then
		printf 'toggles: a tmux session is required to open an agent\n' >&2
		return 1
	fi
	dir="$(toggle_code_dir "$name")"
	pane="$("${TOGGLES_TMUX:-tmux}" new-window -P -F '#{pane_id}' -c "$dir" -n "$name")"
	prompt="Toggle board: $name, registered in scripts/__toggles.conf of ~/dev/dotfiles. Do nothing yet. Wait for my instructions."
	prompt="${prompt//\\/\\\\}"
	prompt="${prompt//\"/\\\"}"
	prompt="${prompt//\$/\\\$}"
	prompt="${prompt//\`/\\\`}"
	"${TOGGLES_TMUX:-tmux}" send-keys -t "$pane" "c \"$prompt\"" Enter
}

# Identify the caller responsible for a flip.
toggle_actor() {
	if [[ ${TOGGLES_ACTOR+x} ]]; then
		printf '%s\n' "$TOGGLES_ACTOR"
	elif [[ ${CODEX_THREAD_ID+x} ]]; then
		printf 'codex %s\n' "${CODEX_THREAD_ID:0:8}"
	elif [[ ${CLAUDECODE+x} ]]; then
		printf 'claude %s\n' "${CLAUDE_CODE_SESSION_ID:0:8}"
	else
		printf 'shell\n'
	fi
}

# Write the last-result file and append the flip to the log.
toggle_record() {
	local name="$1" from="$2" to="$3" action="$4" outcome="$5" rc="$6" output="$7"
	local file time by
	mkdir -p "$TOGGLES_STATE_DIR"
	file="$(toggle_state_file "$name")"
	time="$(date '+%Y-%m-%d %H:%M:%S')"
	by="$(toggle_actor)"
	{
		printf '%s  flip %s: %s -> %s\n' "$time" "$name" "$from" "$to"
		printf 'action: %s\n' "$action"
		printf 'by: %s\n' "$by"
		if [[ "$outcome" == refused ]]; then
			printf 'outcome: refused, state unreadable so nothing was run\n'
		else
			printf 'outcome: %s (exit %s)\n' "$outcome" "$rc"
		fi
		printf 'output:\n'
		if [[ -n "$output" ]]; then
			printf '%s\n' "$output" | tail -n 20 | sed 's/^/  /'
		else
			printf '  (none)\n'
		fi
	} >"$file"
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$time" "$name" "$from" "$to" "$outcome" "$rc" "$by" >>"$TOGGLES_STATE_DIR/flips.log"
}

# Set an explicit target and record the result for an agent.
toggle_run_recorded() {
	local name="$1" target="$2" state from to action outcome rc output
	if [[ -z "$name" || -z "${TOGGLE_STATUS[$name]:-}" ]]; then
		printf 'toggles: unknown toggle "%s"\n' "$name" >&2
		return 1
	fi
	if [[ "$target" != on && "$target" != off ]]; then
		printf 'toggles: invalid target "%s" (expected on or off)\n' "$target" >&2
		return 2
	fi
	toggle_read_status "$name"
	state="$(toggle_state_word "$RUN_RC")"
	from="$(toggle_label "$name" "$state")"
	to="$(toggle_label "$name" "$target")"
	if [[ "$target" == on ]]; then action="${TOGGLE_ON[$name]}"; else action="${TOGGLE_OFF[$name]}"; fi
	toggle_apply "$name" "$target"
	rc="$RUN_RC" output="$RUN_OUTPUT" outcome=ok
	if (( rc != 0 )); then outcome=failed; fi
	if [[ -n "$output" ]]; then
		if (( rc == 0 )); then printf '%s\n' "$output"; else printf '%s\n' "$output" >&2; fi
	fi
	toggle_record "$name" "$from" "$to" "$action" "$outcome" "$rc" "$output"
	return "$rc"
}

# Find the last logged flip, falling back to an older last-result file.
toggle_last_flip() {
	local name="$1" line file time from to outcome='' by='-' rest
	if [[ -f "$TOGGLES_STATE_DIR/flips.log" ]]; then
		line="$(awk -F '\t' -v name="$name" '$2 == name {last = $1 "\t" $3 "\t" $4 "\t" $5 "\t" $7} END {if (last != "") print last}' "$TOGGLES_STATE_DIR/flips.log")"
		if [[ -n "$line" ]]; then printf '%s\n' "$line"; return 0; fi
	fi
	file="$(toggle_state_file "$name")"
	if [[ ! -f "$file" ]]; then return 0; fi
	IFS= read -r line <"$file" || return 0
	if [[ ! "$line" =~ ^([0-9-]+[[:space:]][0-9:]+)\ \ flip\ [^:]+:\ (.*)\ -\>\ (.*)$ ]]; then return 0; fi
	time="${BASH_REMATCH[1]}" from="${BASH_REMATCH[2]}" to="${BASH_REMATCH[3]}"
	while IFS= read -r line; do
		case "$line" in
			'outcome: '*) rest="${line#outcome: }"; outcome="${rest%% *}"; outcome="${outcome%,}" ;;
			'by: '*) by="${line#by: }" ;;
		esac
	done <"$file"
	printf '%s\t%s\t%s\t%s\t%s\n' "$time" "$from" "$to" "$outcome" "$by"
}

# Print recent log entries in chronological order, optionally filtered by name.
toggle_history() {
	local name="${1:-}" limit="$2" show_name="$3" lines
	lines=''
	if [[ -f "$TOGGLES_STATE_DIR/flips.log" ]]; then
		lines="$(awk -F '\t' -v name="$name" -v show_name="$show_name" '
			name == "" || $2 == name {
				prefix = $1
				if (show_name == "yes") prefix = prefix "  " $2
				print prefix "  " $3 " -> " $4 "  " $5 "  by " $7
			}' "$TOGGLES_STATE_DIR/flips.log" | tail -n "$limit")"
	fi
	if [[ -n "$lines" ]]; then printf '%s\n' "$lines"; else printf '(no flips logged)\n'; fi
}

# Collect backing health for one already-read toggle without writing state.
# Arrays and scalars are globals so callers can render the same observation.
toggle_backing_health() {
	local name="$1" state="$2" label="$3" mode="${TOGGLE_UNIT_MODE[$1]:-}"
	local unit line key value id='' output='' probe='' probe_rc=0 expect running
	local load active sub result type remain restarts since
	local -a requested=()
	local -A loads=() actives=() subs=() results=() types=() remains=() counts=() times=()
	HEALTH=ok HEALTH_REASON='' HEALTH_UNITS=() HEALTH_PROBLEMS=()
	# Only a state-dependent expectation needs the state. A toggle with no backing,
	# or whose units run in both states, stays ok when its status reads unknown
	# (margin-default reads unknown outside tmux, so the monitor would see unknown
	# on every run).
	if [[ "$state" == unknown && ( "$mode" == follows || "$mode" == needs || -n "${TOGGLE_HEALTH_ACTION[$name]:-}" ) ]]; then
		HEALTH=unknown HEALTH_REASON="$name state unreadable"
	fi
	if [[ -n "$mode" ]]; then
		while IFS= read -r unit; do [[ -z "$unit" ]] || requested+=("$unit"); done <<<"${TOGGLE_UNITS[$name]}"
		if ! output="$("${TOGGLES_SYSTEMCTL:-systemctl}" --user show -p Id -p LoadState -p ActiveState -p SubState -p Result -p Type -p RemainAfterExit -p NRestarts -p ActiveEnterTimestamp "${requested[@]}" 2>/dev/null)"; then
			HEALTH_REASON='systemd unit status unavailable'
		fi
		# systemctl prints properties in its own order, with Id often near the end.
		load='' active='' sub='' result='' type='' remain='' restarts='' since=''
		while IFS= read -r line || [[ -n "$line" ]]; do
			if [[ -z "$line" ]]; then
				if [[ -n "$id" ]]; then
					loads["$id"]="$load" actives["$id"]="$active" subs["$id"]="$sub" results["$id"]="$result"
					types["$id"]="$type" remains["$id"]="$remain" counts["$id"]="$restarts" times["$id"]="$since"
				fi
				id='' load='' active='' sub='' result='' type='' remain='' restarts='' since=''
				continue
			fi
			key="${line%%=*}" value="${line#*=}"
			case "$key" in
				Id) id="$value" ;; LoadState) load="$value" ;; ActiveState) active="$value" ;;
				SubState) sub="$value" ;; Result) result="$value" ;; Type) type="$value" ;;
				RemainAfterExit) remain="$value" ;; NRestarts) restarts="$value" ;;
				ActiveEnterTimestamp) since="$value" ;;
			esac
		done <<<"${output}"$'\n'
		for unit in "${requested[@]}"; do
			load="${loads[$unit]:-unknown}" active="${actives[$unit]:-unknown}" sub="${subs[$unit]:-unknown}"
			result="${results[$unit]:-success}" type="${types[$unit]:-}" remain="${remains[$unit]:-}"
			restarts="${counts[$unit]:-0}" since="${times[$unit]:-}" expect=none
			if [[ "$type" != oneshot || "$remain" == yes ]]; then
				case "$mode:$state" in follows:on|needs:on|always:*) expect=active ;; follows:off) expect=inactive ;; esac
				# In ufp home the target is stopped and its units are down on purpose.
				if [[ "$expect" == active && -e "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/ufp-work.target.wants/$unit" ]] &&
					! "${TOGGLES_SYSTEMCTL:-systemctl}" --user is-active -q ufp-work.target; then expect=none; fi
			fi
			if [[ "$load" == unknown ]]; then
				[[ "$HEALTH" == degraded ]] || HEALTH=unknown
				HEALTH_REASON="${HEALTH_REASON:-$unit status unavailable}"
			elif [[ "$load" == not-found ]]; then
				HEALTH_PROBLEMS+=("$unit not installed")
			# exec-condition is a start that was skipped on purpose, such as work units
			# in ufp home; systemd leaves the unit inactive, not failed.
			elif [[ "$active" == failed || ( "$result" != success && "$result" != exec-condition ) ]]; then
				HEALTH_PROBLEMS+=("$unit failed ($result)")
			else
				running=false
				case "$active" in active|activating|reloading) running=true ;; esac
				if [[ ( "$expect" == active && "$running" == false ) || ( "$expect" == inactive && "$running" == true ) ]]; then
					HEALTH_PROBLEMS+=("$unit $active while $name is $label")
				fi
			fi
			if [[ "$restarts" =~ ^[0-9]+$ ]] && (( 10#$restarts >= 3 )); then
				HEALTH_PROBLEMS+=("$unit restarted $restarts times since it started")
			fi
			HEALTH_UNITS+=("$(jq -nc --arg unit "$unit" --arg load "$load" --arg active "$active" --arg sub "$sub" --arg result "$result" --arg type "$type" --arg restarts "$restarts" --arg since "$since" --arg expect "$expect" '{unit:$unit,load:$load,active:$active,sub:$sub,result:$result,type:$type,restarts:($restarts | tonumber? // 0),since:$since,expect:$expect}')")
		done
	fi
	if [[ "$state" == on && -n "${TOGGLE_HEALTH_ACTION[$name]:-}" ]]; then
		probe="$( ( set +e; eval "${TOGGLE_HEALTH_ACTION[$name]}" ) 2>&1)" || probe_rc=$?
		probe="${probe%%$'\n'*}" probe="${probe:0:200}"
		case "$probe_rc" in
			0) ;;
			1) HEALTH_PROBLEMS+=("${probe:-$name health probe failed}") ;;
			*) [[ "$HEALTH" == degraded ]] || HEALTH=unknown; HEALTH_REASON="${probe:-$name health probe unavailable}" ;;
		esac
	fi
	if (( ${#HEALTH_PROBLEMS[@]} )); then HEALTH=degraded; fi
}

# Print the non-ok health of each toggle, preferring degraded over unknown.
toggle_health() {
	local name state label problem joined rc=0
	for name in "${TOGGLE_ORDER[@]}"; do
		toggle_read_status "$name"
		state="$(toggle_state_word "$RUN_RC")" label="$(toggle_label "$name" "$state")"
		toggle_backing_health "$name" "$state" "$label"
		# The homelab API answers on the home LAN only. Away from it these toggles
		# cannot be read, which is no fault; at home the same silence still is.
		if [[ "$HEALTH" == unknown && "$RUN_OUTPUT" == *'(off the LAN?)'* ]] && ! "$TOGGLES_NET_PLACE" has home-lan; then
			continue
		fi
		if [[ "$HEALTH" != ok ]]; then
			joined=''
			for problem in "${HEALTH_PROBLEMS[@]}"; do
				if [[ -n "$joined" ]]; then joined+='; '; fi
				joined+="$problem"
			done
			printf '%s\t%s\t%s\n' "$name" "$HEALTH" "$joined"
			if [[ "$HEALTH" == degraded ]]; then rc=1; elif (( rc == 0 )); then rc=3; fi
		fi
	done
	return "$rc"
}

# toggle_drifted <name> <label>: true when the state differs from the last
# recorded successful flip, so something outside the board changed it.
toggle_drifted() {
	local last time from to outcome by
	last="$(toggle_last_flip "$1")"
	[[ -n "$last" ]] || return 1
	IFS=$'\t' read -r time from to outcome by <<<"$last"
	[[ "$outcome" == ok && "$to" != "$2" ]]
}

# List units deliberately held down by an off follows toggle. The monitor skips
# these, so a crash must never land here: when a status reads the unit itself
# (nats-watcher, voice-mode, cpu-profile-auto), a crash reads as off. A failed
# unit is never listed, nor any unit of a toggle that drifted off since its
# last recorded flip; only a cleanly inactive unit is.
toggle_expected_down() {
	local name state label entry
	for name in "${TOGGLE_ORDER[@]}"; do
		[[ "${TOGGLE_UNIT_MODE[$name]:-}" == follows ]] || continue
		toggle_read_status "$name"
		state="$(toggle_state_word "$RUN_RC")"
		[[ "$state" == off ]] || continue
		label="$(toggle_label "$name" "$state")"
		toggle_drifted "$name" "$label" && continue
		toggle_backing_health "$name" "$state" "$label"
		for entry in "${HEALTH_UNITS[@]}"; do
			jq -r 'select(.active == "inactive" and (.result == "success" or .result == "exec-condition")) | .unit' <<<"$entry"
		done
	done
}

# Print a read-only JSON object for each registered toggle.
toggle_json() {
	local name start end state label reason rc ms last time from to outcome by drift units problems
	if ! command -v jq >/dev/null 2>&1; then
		printf 'toggles: jq is required for __json\n' >&2
		return 2
	fi
	for name in "${TOGGLE_ORDER[@]}"; do
		start="${EPOCHREALTIME//[.,]/}"
		toggle_read_status "$name"
		end="${EPOCHREALTIME//[.,]/}"
		ms=$(( (10#$end - 10#$start) / 1000 ))
		rc="$RUN_RC" reason="${RUN_OUTPUT:0:400}"
		state="$(toggle_state_word "$rc")"
		label="$(toggle_label "$name" "$state")"
		last="$(toggle_last_flip "$name")"
		time='' from='' to='' outcome='' by=''
		drift=false
		if [[ -n "$last" ]]; then
			IFS=$'\t' read -r time from to outcome by <<<"$last"
			if [[ "$state" != unknown ]] && toggle_drifted "$name" "$label"; then drift=true; fi
		fi
		toggle_backing_health "$name" "$state" "$label"
		units="$(printf '%s\n' "${HEALTH_UNITS[@]}" | jq -sc 'map(select(. != null))')"
		problems="$(printf '%s\n' "${HEALTH_PROBLEMS[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
		jq -nc --arg name "$name" --arg state "$state" --arg label "$label" \
			--argjson status_rc "$rc" --argjson status_ms "$ms" --arg reason "$reason" \
			--argjson drift "$drift" --arg time "$time" --arg from "$from" --arg to "$to" \
			--arg outcome "$outcome" --arg by "$by" --argjson has_last "$([[ -n "$last" ]] && printf true || printf false)" \
			--argjson units "$units" --argjson problems "$problems" --arg health "$HEALTH" --arg health_reason "$HEALTH_REASON" \
			'{name:$name,state:$state,label:$label,status_rc:$status_rc,status_ms:$status_ms,reason:$reason,drift:$drift,last:(if $has_last then {time:$time,from:$from,to:$to,outcome:$outcome,by:$by} else null end),units:$units,health:$health,health_reason:$health_reason,problems:$problems}'
	done
}

# Flip one toggle: read its state, then run the opposite state's action.
toggle_flip() {
	local name="$1"
	if [[ -z "${TOGGLE_STATUS[$name]:-}" ]]; then
		printf 'toggles: unknown toggle "%s"\n' "$name" >&2
		return 1
	fi

	local state target action outcome
	toggle_read_status "$name"
	state="$(toggle_state_word "$RUN_RC")"

	# Without a readable state there is no defined opposite, so refuse rather
	# than guess which way to drive it.
	if [[ "$state" == unknown ]]; then
		toggle_record "$name" "??" "-" "${TOGGLE_STATUS[$name]}" refused "$RUN_RC" "$RUN_OUTPUT"
		return 0
	fi

	local label_from label_to

	if [[ "$state" == on ]]; then
		target=off
		action="${TOGGLE_OFF[$name]}"
	else
		target=on
		action="${TOGGLE_ON[$name]}"
	fi

	toggle_apply "$name" "$target"
	outcome=ok
	if (( RUN_RC != 0 )); then
		outcome=failed
	fi
	label_from="$(toggle_label "$name" "$state")"
	label_to="$(toggle_label "$name" "$target")"
	toggle_record "$name" "$label_from" "$label_to" "$action" "$outcome" "$RUN_RC" "$RUN_OUTPUT"
	return 0
}

# Flip every named toggle, one independent of the next. Unknown names are
# filtered here rather than wrapping the flip in `|| true`, which would put the
# action in an errexit-ignored context, see toggle_apply.
toggle_flip_many() {
	local row name
	for row in "$@"; do
		name="$(toggle_name_from_row "$row")"
		if [[ -z "$name" ]]; then
			continue
		fi
		if [[ -z "${TOGGLE_STATUS[$name]:-}" ]]; then
			printf 'toggles: unknown toggle "%s"\n' "$name" >&2
			continue
		fi
		toggle_flip "$name"
	done
}

# Render the board: one tagged row per registered toggle, tags padded to the
# widest label so the name column lines up.
toggle_render() {
	local name state width
	width="$(toggle_tag_width)"
	for name in "${TOGGLE_ORDER[@]}"; do
		state="$(toggle_state "$name")"
		printf '[%-*s] %s\n' "$width" "$(toggle_label "$name" "$state")" "$name"
	done
}

# Read-only detail panel: current state, what enter would run, last result.
toggle_preview() {
	local name state action verb reason file last time from to outcome by entry problem
	name="$(toggle_name_from_row "$1")"
	if [[ -z "$name" ]]; then
		return 0
	fi
	if [[ -z "${TOGGLE_STATUS[$name]:-}" ]]; then
		printf 'unknown toggle: %s\n' "$name"
		return 0
	fi

	toggle_read_status "$name"
	state="$(toggle_state_word "$RUN_RC")"
	reason="$RUN_OUTPUT"

	printf 'toggle: %s\n' "$name"
	if [[ -n "${TOGGLE_DESC[$name]:-}" ]]; then
		printf '\n%s\n' "${TOGGLE_DESC[$name]}"
	fi

	local display="$state"
	if [[ "$state" == on || "$state" == off ]]; then
		display="$(toggle_label "$name" "$state")"
	fi
	printf '\nstate:  %s\n' "$display"
	last="$(toggle_last_flip "$name")"
	if [[ -n "$last" ]]; then
		IFS=$'\t' read -r time from to outcome by <<<"$last"
		if [[ "$state" != unknown && "$outcome" == ok && "$to" != "$display" ]]; then
			printf 'drift:  changed since the last recorded flip (%s at %s by %s)\n' "$to" "$time" "$by"
		fi
	fi
	if [[ -n "${TOGGLE_UNIT_MODE[$name]:-}" || -n "${TOGGLE_HEALTH_ACTION[$name]:-}" ]]; then
		toggle_backing_health "$name" "$state" "$display"
		printf 'units:\n'
		for entry in "${HEALTH_UNITS[@]}"; do
			jq -r '"  \(.unit)  \(.active)/\(.sub)  result=\(.result)  restarts=\(.restarts)  expect=\(.expect)"' <<<"$entry"
		done
		for problem in "${HEALTH_PROBLEMS[@]}"; do printf 'problem: %s\n' "$problem"; done
		if [[ "$HEALTH" == unknown && -n "$HEALTH_REASON" ]]; then printf 'health: unknown (%s)\n' "$HEALTH_REASON"; fi
	fi
	printf '\n'

	if [[ -n "${TOGGLE_INFO[$name]:-}" ]]; then
		printf 'info:\n'
		toggle_info "$name"
		printf '\n'
	fi

	case "$state" in
		on) action="${TOGGLE_OFF[$name]}"; verb="switch to $(toggle_label "$name" off)" ;;
		off) action="${TOGGLE_ON[$name]}"; verb="switch to $(toggle_label "$name" on)" ;;
		*) action=''; verb='' ;;
	esac

	if [[ -z "$action" ]]; then
		printf 'enter:  refuses, the state cannot be read (status exit %s)\n' "$RUN_RC"
		if [[ -n "$reason" ]]; then
			printf 'reason: %s\n' "$reason"
		fi
	else
		printf 'enter:  runs %s to %s\n\n' "$action" "$verb"
		printf 'action:\n'
		if declare -F "$action" >/dev/null 2>&1; then
			declare -f "$action"
		else
			printf '%s\n' "$action"
		fi
	fi

	printf '\nlast result:\n'
	file="$(toggle_state_file "$name")"
	if [[ -f "$file" ]]; then
		cat "$file"
	else
		printf '(nothing run yet)\n'
	fi
	printf '\nhistory:\n'
	toggle_history "$name" 5 no
}

# The board itself. Flips happen in a child process so fzf stays open, then the
# list reloads so the tags reflect what just happened. Esc is a soft exit that
# touches the return marker so a wrapping picker restarts; ctrl-c leaves no
# marker, so the whole popup chain quits.
toggle_board() {
	local list out
	list="$(toggle_render)"
	if [[ -z "$list" ]]; then
		printf 'toggles: no toggles registered in %s\n' "$TOGGLES_CONF" >&2
		exit 1
	fi

	export TOGGLES_ACTOR=board
	out="$(printf '%s\n' "$list" | fzf \
		--multi \
		--reverse \
		--expect=ctrl-c,ctrl-a \
		--prompt 'toggles> ' \
		--header 'enter flip · tab multi · C-r refresh · C-e edit · C-a agent · C-c quit' \
		--preview "'${SELF}' __preview {}" \
		--preview-window 'right:55%:wrap' \
		--bind "enter:execute-silent('${SELF}' __flip {+})+reload('${SELF}' __render)" \
		--bind "ctrl-r:reload('${SELF}' __render)" \
		--bind "ctrl-e:execute('${SELF}' __edit {})+reload('${SELF}' __render)")" || true

	if [[ "${out%%$'\n'*}" == ctrl-a ]]; then
		if [[ "$out" == *$'\n'* ]]; then
			out="${out#*$'\n'}"
			"$SELF" __agent "${out%%$'\n'*}"
		fi
		return 0
	fi
	if [[ "${out%%$'\n'*}" == ctrl-c ]]; then
		return 0
	fi
	if [[ -n "$RETURN_MARKER" ]]; then
		touch "$RETURN_MARKER"
	fi
}

if [[ ! -f "$TOGGLES_CONF" ]]; then
	printf 'toggles: config not found: %s\n' "$TOGGLES_CONF" >&2
	exit 1
fi
# shellcheck source=/dev/null
source "$TOGGLES_CONF"

# Child processes (fzf bindings, and the __run action runner) must resolve the
# same config and state dir this instance did
export TOGGLES_CONF TOGGLES_STATE_DIR

# Hidden subcommands this script re-invokes itself with
case "${1:-}" in
	__render) toggle_render; exit 0 ;;
	__flip) shift; toggle_flip_many "$@"; exit 0 ;;
	__preview) shift; toggle_preview "${1:-}"; exit 0 ;;
	__edit) shift; toggle_edit "${1:-}"; exit 0 ;;
	__agent) shift; toggle_agent "${1:-}"; exit 0 ;;
	__json) toggle_json; exit $? ;;
	__health) toggle_health; exit $? ;;
	__expected-down) toggle_expected_down; exit $? ;;
	__history) shift; toggle_history "${1:-}" 20 yes; exit $? ;;
	__run)
		shift
		if [[ ${TOGGLES_NESTED+x} ]]; then
			unset TOGGLES_NESTED
			toggle_exec_action "${1:-}" "${2:-}"
		else
			toggle_run_recorded "${1:-}" "${2:-}"
		fi
		exit $? ;;
esac

toggle_board

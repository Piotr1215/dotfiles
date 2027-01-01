#!/usr/bin/env bash
# Dedicate the machine to Steam and games while a Steam client runs:
# - stop the system Ollama service so its models leave VRAM, and start it again
#   once Steam exits, but only when this guard was the one that stopped it, so a
#   hand-stopped Ollama stays stopped;
# - register the Steam client with GameMode, so the ~/.config/gamemode.ini knobs
#   apply for the whole Steam session and not only while EVE runs. GameMode's
#   reaper drops the registration by itself when the Steam process exits;
# - apply the system76-power battery profile, Piotr's gaming profile, once when
#   Steam starts. A profile picked after that stands until Steam exits: until
#   1 Jan 2027 the guard put battery back every two seconds, over his choice.
#   Balanced comes back when Steam exits on battery. GameMode alone ran
#   an idle Steam at 88C package (2026-10-01). The guard never writes CPU sysfs
#   itself: EVE's max_perf_pct 60 plus turbo re-raise is measured for four EVE
#   clients and lives in the EVE wrapper, and holding it for every game ran a
#   non-EVE shader compile at 86C. The one exception is on exit: balanced does
#   not clear the battery profile's absolute 2.7GHz ceiling, so once turbo is
#   back the guard lifts every policy to its own hardware maximum.
#
# Usage: __steam_vram_guard.sh          poll forever (the user service runs this)
#        __steam_vram_guard.sh --once   one check, for tests and manual runs
set -eo pipefail

state_file="${STEAM_VRAM_GUARD_STATE:-${XDG_RUNTIME_DIR:-/tmp}/steam-vram-guard.stopped}"
thermal_state="${STEAM_VRAM_GUARD_THERMAL_STATE:-${XDG_RUNTIME_DIR:-/tmp}/steam-vram-guard.thermal}"
ceiling_state="${STEAM_VRAM_GUARD_CEILING_STATE:-${XDG_RUNTIME_DIR:-/tmp}/steam-vram-guard.ceiling}"
pstate_dir="${STEAM_VRAM_GUARD_PSTATE_DIR:-/sys/devices/system/cpu/intel_pstate}"
cpufreq_dir="${STEAM_VRAM_GUARD_CPUFREQ_DIR:-/sys/devices/system/cpu/cpufreq}"
interval="${STEAM_VRAM_GUARD_INTERVAL:-2}"

# Print the pid of this user's Steam client, or nothing when Steam is not running.
steam_pid() {
  pgrep -u "$(id -u)" -x steam | head -n 1 || true
}

# Register a pid with GameMode unless it already is. gamemoded -r toggles, so
# asking twice would end GameMode for that process.
gamemode_register() {
  local pid="$1"
  if ! gamemoded -s"$pid" | grep -qF "[$pid] registered"; then
    gamemoded -r"$pid" >/dev/null
    echo "steam $pid registered with gamemode"
  fi
}

# The profile in use. The output is captured before matching because
# system76-power panics on a closed pipe.
on_battery_profile() {
  local profile
  profile="$(system76-power profile 2>/dev/null)" || return 2
  [[ "$profile" == *"Power Profile: Battery"* ]]
}

# Apply the battery profile once per Steam session. The record says who chose
# the profile in use: this guard, or "user" after any other one was seen.
thermal_engage() {
  local battery=0
  [[ "$(cat "$thermal_state" 2>/dev/null || true)" != user ]] || return 0
  on_battery_profile || battery=$?
  if [[ ! -e "$thermal_state" ]]; then
    if (( battery != 0 )); then
      system76-power profile battery >/dev/null
      echo "steam up, battery profile applied"
    fi
    touch "$thermal_state"
    rm -f "$ceiling_state"
  elif (( battery == 1 )); then
    echo user >"$thermal_state"
    touch "$ceiling_state"
    echo "profile changed while steam runs, left alone until it exits"
  fi
}

# Lift the battery profile's 2.7GHz ceiling once balanced has turned turbo back
# on. Until then intel_pstate collapses cpuinfo_max_freq to the capped value, so
# copying it would lift nothing. Per policy, because the P-core and E-core
# clusters have different maximums.
ceiling_restore() {
  local policy max
  [[ "$(<"$pstate_dir/no_turbo")" == 0 ]] || return 0
  for policy in "$cpufreq_dir"/policy*; do
    [[ -e "$policy/cpuinfo_max_freq" ]] || continue
    max="$(<"$policy/cpuinfo_max_freq")"
    if [[ "$(<"$policy/scaling_max_freq")" != "$max" ]]; then
      sudo -n tee "$policy/scaling_max_freq" >/dev/null <<<"$max"
    fi
  done
  rm -f "$ceiling_state"
  echo "cpu ceiling lifted"
}

# One reconcile step between Steam's state, Ollama's, GameMode's, and the CPU's.
guard_tick() {
  local pid
  pid="$(steam_pid)"
  if [[ -n "$pid" ]]; then
    if [[ ! -e "$state_file" ]] && systemctl is-active --quiet ollama; then
      sudo -n systemctl stop ollama
      touch "$state_file"
      echo "steam up, ollama stopped"
    fi
    gamemode_register "$pid"
    thermal_engage
    if [[ -e "$ceiling_state" ]]; then
      ceiling_restore
    fi
    return
  fi
  if [[ -e "$state_file" ]]; then
    sudo -n systemctl start ollama
    rm -f "$state_file"
    echo "steam gone, ollama started"
  fi
  if [[ -e "$thermal_state" ]]; then
    if on_battery_profile; then
      system76-power profile balanced >/dev/null
      touch "$ceiling_state"
      echo "steam gone, balanced profile restored"
    fi
    rm -f "$thermal_state"
  fi
  if [[ -e "$ceiling_state" ]]; then
    ceiling_restore
  fi
}

main() {
  if [[ "${1:-}" == "--once" ]]; then
    guard_tick
    return
  fi
  while true; do
    guard_tick || echo "guard tick failed, retrying" >&2
    sleep "$interval"
  done
}

main "$@"

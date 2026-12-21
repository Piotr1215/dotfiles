#!/usr/bin/env bash
set -eo pipefail

# Panel label size follows the main screen width (see panel_label_size).
source "$HOME/dev/dotfiles/scripts/__lib_screen.sh"
PANEL_SIZE=$(panel_label_size 12)

# CPU package temp. A machine with no thermal zone (a VM) reads 0; under
# set -e a bare failing cat here ended the applet before it printed a line.
pkg_temp=$(cat "${HWMON_THERMAL_FILE:-/sys/class/thermal/thermal_zone0/temp}" 2>/dev/null || echo 0)
pkg_temp=$((pkg_temp / 1000))

# Fan speeds. The default paths are globs (hwmon*), so they stay unquoted.
# shellcheck disable=SC2086
fan1=$(cat ${HWMON_FAN1_FILE:-/sys/devices/platform/system76/hwmon/hwmon*/fan1_input} 2>/dev/null || echo 0)
# shellcheck disable=SC2086
fan2=$(cat ${HWMON_FAN2_FILE:-/sys/devices/platform/system76/hwmon/hwmon*/fan2_input} 2>/dev/null || echo 0)

# EPP
epp=$(cat "${HWMON_EPP_FILE:-/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference}" 2>/dev/null || echo "unknown")

# GPU temp + power
gpu_temp=""
gpu_power=""
gpu_hot=""
# Read from the resource watcher's NVML sample when fresh, so this applet wakes
# no GPU; see system.1l.1s.sh. nvidia-smi is the fallback.
watcher_state="${RESOURCE_WATCHER_STATE:-$HOME/.local/state/resource-watcher/current.json}"
printf -v now '%(%s)T' -1
if [[ -r "$watcher_state" ]] && (( now - $(stat -c %Y "$watcher_state" 2>/dev/null || echo 0) < 10 )); then
    IFS='|' read -r gpu_temp gpu_power gpu_hot < <(jq -r '"\(.gpu.temperature_c // "")|\(.gpu.power_w // "")|\(.gpu.hot_c // "")"' "$watcher_state" 2>/dev/null) || true
elif command -v nvidia-smi &>/dev/null; then
    gpu_temp=$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -1 || echo "")
    gpu_power=$(nvidia-smi --query-gpu=power.draw --format=csv,noheader,nounits 2>/dev/null | head -1 || echo "")
fi

# The CPU package colour follows the thermal target cpu-profile-auto holds
# (TjMax 105 C minus the TCC offset: 85 C on Balanced, 92 C on Performance
# since 26 Nov 2026). T:92C showed red at the designed Performance target and
# Piotr worried, so red now means more than 2 C over the target, the cap not
# holding; orange is the last 10 C up to it. An unreadable offset uses the
# firmware's 92 C.
tcc_offset=13
for tcc_file in ${HWMON_TCC_FILE:-/sys/bus/pci/drivers/proc_thermal_pci/*/tcc_offset_degree_celsius}; do
    read -r tcc_offset <"$tcc_file" 2>/dev/null || tcc_offset=13
    break
done
[[ "$tcc_offset" =~ ^[0-9]{1,2}$ ]] || tcc_offset=13
cpu_target=$((105 - tcc_offset))

color_for_cpu_temp() {
    local t=$1
    if [ "$t" -gt $((cpu_target + 2)) ]; then echo "#ff4444"
    elif [ "$t" -ge $((cpu_target - 10)) ]; then echo "#ff9900"
    else echo "#44ff44"; fi
}

# The GPU's own limit, where the watcher's gpu_hot alert fires.
[[ "$gpu_hot" =~ ^[0-9]{2,3}$ ]] || gpu_hot=87

color_for_temp() {
    local t=$1
    if [ "$t" -ge "$gpu_hot" ]; then echo "#ff4444"
    elif [ "$t" -gt 65 ]; then echo "#ff9900"
    else echo "#44ff44"; fi
}

# Fan speed, EPP and GPU power are effort, not danger, and no alert fires on
# them, so they stop at orange (red means an emergency, 2026-11-26). GPU
# temperature keeps red from the level where the watcher's gpu_hot alert fires (gpu.hot_c).
color_for_fan() {
    local rpm=$1
    if [ "$rpm" -gt 2500 ]; then echo "#ff9900"
    elif [ "$rpm" -gt 0 ]; then echo "#44ff44"
    else echo "#666666"; fi
}

color_for_epp() {
    case "$1" in
        balance_power|power) echo "#44ff44" ;;
        balance_performance|performance) echo "#ff9900" ;;
        *) echo "#666666" ;;
    esac
}

temp_color=$(color_for_cpu_temp "$pkg_temp")
fan1_color=$(color_for_fan "$fan1")
fan2_color=$(color_for_fan "$fan2")
epp_color=$(color_for_epp "$epp")

# Panel line. The leading spaces (kept by trim=false) pad this button out to
# the same gap the system monitor puts between its own CPU/GPU/VRAM/RAM
# fields, so T: reads as the next field of that row instead of a separate
# button jammed against RAM. Argos strips leading whitespace otherwise.
echo "<tt>  <b>T:</b></tt><tt><span color='${temp_color}'>${pkg_temp}C</span></tt> | font='monospace' size=${PANEL_SIZE} dropdown=false trim=false"

# Dropdown
echo "---"
echo "<b>CPU</b> | size=11"
echo "  Package: ${pkg_temp}°C | size=10 color=${temp_color}"
echo "  EPP: ${epp} | size=10 color=${epp_color}"
echo "---"
echo "<b>Fans</b> | size=11"
echo "  CPU: ${fan1} RPM | size=10 color=${fan1_color}"
echo "  GPU: ${fan2} RPM | size=10 color=${fan2_color}"
if [ -n "$gpu_temp" ]; then
    gpu_temp_color=$(color_for_temp "$gpu_temp")
    gpu_power_int=${gpu_power%.*}
    if [ "${gpu_power_int:-0}" -gt 80 ]; then gpu_power_color="#ff9900"
    else gpu_power_color="#44ff44"; fi
    echo "---"
    echo "<b>GPU</b> | size=11"
    echo "  Temp: ${gpu_temp}°C | size=10 color=${gpu_temp_color}"
    echo "  Power: ${gpu_power}W | size=10 color=${gpu_power_color}"
fi
echo "---"
echo "Set EPP balance_power | bash='sudo bash -c \"for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do echo balance_power > \\\$f; done\"' terminal=false refresh=true"
echo "Set EPP balance_performance | bash='sudo bash -c \"for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do echo balance_performance > \\\$f; done\"' terminal=false refresh=true"
echo "---"
echo "Refresh | refresh=true"

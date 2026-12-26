#!/usr/bin/env bash
set -eo pipefail

# CPU Usage - instant read from /proc/stat
get_cpu_usage() {
    local idle_prev total_prev idle_now total_now
    read -r _ vals < /proc/stat
    set -- $vals
    total_prev=$(( $1+$2+$3+$4+$5+$6+$7+${8:-0} ))
    idle_prev=$4
    sleep 0.2
    read -r _ vals < /proc/stat
    set -- $vals
    total_now=$(( $1+$2+$3+$4+$5+$6+$7+${8:-0} ))
    idle_now=$4
    local diff_total=$(( total_now - total_prev ))
    local diff_idle=$(( idle_now - idle_prev ))
    if [ "$diff_total" -gt 0 ]; then
        echo $(( (diff_total - diff_idle) * 100 / diff_total ))
    else
        echo 0
    fi
}

# Get all values
cpu_usage=$(get_cpu_usage)

# GPU power and VRAM. Watts, not usage: usage is the share of time the card did
# anything, and a resting card clocks so low that drawing one window reads 50 to
# 100%. On 26 Dec 2026 every sample above 50% drew under 30 W (desktop) or over
# 50 W (a game), so only watts tell the two apart. The bar shows them as a
# percentage of full power, like its neighbours, in steps of 10 to keep it calm:
# 10 or 20% is the desktop, 100% a heavy game. hwmon.2l.10s.sh has the watts. The resource watcher holds NVML open and rewrites both
# into current.json every ~2s, so reading that file costs no GPU wake-up. A
# fresh nvidia-smi every second re-initialised the driver each time and spiked
# the GPU on an idle desk (2026-11-09). nvidia-smi stays as the fallback for
# when the watcher is down or its file is stale.
watcher_state="${RESOURCE_WATCHER_STATE:-$HOME/.local/state/resource-watcher/current.json}"
gpu_text="N/A "
gpu_watts=""
GPU_FULL_W=100 # the firmware caps the card here
vram_text="N/A  "
vram_mib=""
printf -v now '%(%s)T' -1
if [[ -r "$watcher_state" ]] && (( now - $(stat -c %Y "$watcher_state" 2>/dev/null || echo 0) < 10 )); then
    IFS='|' read -r gpu_watts vram_mib < <(jq -r '"\(.gpu.power_w // "")|\(if .gpu.vram_used_mib == null then "" else (.gpu.vram_used_mib | floor) end)"' "$watcher_state" 2>/dev/null)
elif command -v nvidia-smi &> /dev/null; then
    IFS=', ' read -r gpu_watts vram_mib _ < <(nvidia-smi --query-gpu=power.draw,memory.used --format=csv,noheader,nounits 2>/dev/null | head -1)
fi
gpu_watts="${gpu_watts%%.*}"
if [[ -n "$gpu_watts$vram_mib" ]]; then
    # Only use if it's actually a number (nvidia-smi may output error to stdout)
    if [[ "$gpu_watts" =~ ^[0-9]+$ ]]; then
        gpu_percent=$(((gpu_watts * 10 + GPU_FULL_W / 2) / GPU_FULL_W * 10))
        [ "$gpu_percent" -le 100 ] || gpu_percent=100
        gpu_text=$(printf "%3d%%" "$gpu_percent")
    else
        gpu_watts=""
    fi
    if [[ "$vram_mib" =~ ^[0-9]+$ ]]; then
        vram_text=$(printf "%4.1fG" "$(echo "$vram_mib / 1024" | bc -l)")
    else
        vram_mib=""
    fi
fi

# Memory Usage
mem_percent=$(free | awk '/^Mem:/ {printf "%.0f", ($3/$2)*100}')

# Power profile, asked of system76-power's daemon over D-Bus (about 2 ms; the
# CLI costs 8 ms). GNOME's power menu does not follow switches made by
# cpu-profile-auto, so this is where the profile change shows (2026-11-26).
profile_reply=$(timeout 1 busctl --system call com.system76.PowerDaemon /com/system76/PowerDaemon \
    com.system76.PowerDaemon GetProfile 2>/dev/null || true)
case "$profile_reply" in
    *'"Performance"') prof_text="P"; prof_color="#ff9900" ;;
    *'"Balanced"') prof_text="B"; prof_color="#44ff44" ;;
    *'"Battery"') prof_text="E"; prof_color="#8be9fd" ;;
    *) prof_text="?"; prof_color="#666666" ;;
esac

# Determine colors. Red means an emergency to Piotr (2026-11-26), and a busy
# CPU or GPU is not one: the thermal target protects the machine and no alert
# fires on usage, so both stop at orange.
if [ $cpu_usage -gt 70 ]; then
    cpu_color="#ff9900"
else
    cpu_color="#44ff44"
fi

if [ -n "$gpu_watts" ]; then
    if [ "$gpu_percent" -gt 40 ]; then
        gpu_color="#ff9900"
    else
        gpu_color="#44ff44"
    fi
else
    gpu_color="#666666"
fi

# VRAM: the 12 GB card spills to system RAM above ~10.5 GB and every EVE client
# slows to PCIe speed. Slow is not an emergency, and red means one to Piotr
# (2026-11-26: "for me red means emergency"), so the spill is orange and red
# waits for about 98% of 12227 MiB, where new allocations start failing.
if [ -n "$vram_mib" ]; then
    if [ "$vram_mib" -gt 11980 ]; then
        vram_color="#ff4444"
    elif [ "$vram_mib" -gt 9728 ]; then
        vram_color="#ff9900"
    else
        vram_color="#44ff44"
    fi
else
    vram_color="#666666"
fi

if [ $mem_percent -gt 90 ]; then
    mem_color="#ff4444"
elif [ $mem_percent -gt 70 ]; then
    mem_color="#ff9900"
else
    mem_color="#44ff44"
fi

# Format each part with EXACT width using spaces
cpu_formatted=$(printf "%3d%%" $cpu_usage)
mem_formatted=$(printf "%3d%%" $mem_percent)

# The label lives in the panel's left box (the "1l" in the filename), which
# holds only the workspace pill, so it keeps the full readable form on every
# desk. The right box is bounded by the clock, and on a 1080p main screen the
# other indicators need all of it. Only the font size follows the screen.
source "$HOME/dev/dotfiles/scripts/__lib_screen.sh"
PANEL_SIZE=$(panel_label_size 12)
spacing="   "
l_cpu="CPU:"; l_gpu="GPU:"; l_vram="VRAM:"; l_ram="RAM:"; l_prof="PWR:"

# Output as ONE LINE with consistent spacing
echo "<tt><b>${l_cpu}</b></tt><tt><span color='${cpu_color}'>${cpu_formatted}</span></tt>${spacing}<tt><b>${l_gpu}</b></tt><tt><span color='${gpu_color}'>${gpu_text}</span></tt>${spacing}<tt><b>${l_vram}</b></tt><tt><span color='${vram_color}'>${vram_text}</span></tt>${spacing}<tt><b>${l_ram}</b></tt><tt><span color='${mem_color}'>${mem_formatted}</span></tt>${spacing}<tt><b>${l_prof}</b></tt><tt><span color='${prof_color}'>${prof_text}</span></tt> | font='monospace' size=${PANEL_SIZE} dropdown=false"

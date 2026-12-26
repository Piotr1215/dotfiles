#!/usr/bin/env bats
# The one-second system applet and the 10s hwmon applet read GPU numbers from
# the resource watcher's current.json instead of forking nvidia-smi. Each
# nvidia-smi run re-initialised the driver and spiked the GPU on an idle desk
# (2026-11-09). nvidia-smi stays as the fallback for a missing or stale file.

ARGOS="$(cd "$BATS_TEST_DIRNAME/../../.config/argos" && pwd)"

setup() {
    command -v jq >/dev/null || skip "jq not installed"
    WORK="$(mktemp -d)"
    mkdir -p "$WORK/bin"
    # A stub nvidia-smi that records each call and answers like the real one
    # for both applets' queries.
    cat >"$WORK/bin/nvidia-smi" <<EOF
#!/usr/bin/env bash
echo called >>"$WORK/nvidia-smi.calls"
case "\$*" in
    *power.draw,memory.used*) echo "77.41, 2048" ;;
    *temperature.gpu*) echo "66" ;;
    *power.draw*) echo "33.30" ;;
esac
EOF
    chmod +x "$WORK/bin/nvidia-smi"
    export PATH="$WORK/bin:$PATH"
    export RESOURCE_WATCHER_STATE="$WORK/current.json"
    echo '{"gpu":{"temperature_c":51,"power_w":14.54,"vram_used_mib":1109.3,"vram_total_mib":12227.0,"utilization_percent":12}}' >"$RESOURCE_WATCHER_STATE"
}

teardown() {
    rm -rf "$WORK"
}

calls() {
    [[ -f "$WORK/nvidia-smi.calls" ]] && wc -l <"$WORK/nvidia-smi.calls" || echo 0
}

@test "system applet reads a fresh watcher file and never runs nvidia-smi" {
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *">L<"* ]]
    [[ "$output" == *" 1.1G"* ]]
    [ "$(calls)" -eq 0 ]
}

@test "system applet falls back to nvidia-smi when the watcher file is stale" {
    touch -d '-1 minute' "$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *">M<"* ]]
    [[ "$output" == *" 2.0G"* ]]
    [ "$(calls)" -eq 1 ]
}

@test "system applet falls back to nvidia-smi when the watcher file is missing" {
    rm -f "$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *">M<"* ]]
    [ "$(calls)" -eq 1 ]
}

@test "system applet shows N/A when the watcher has no GPU" {
    echo '{"gpu":null}' >"$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"<span color='#666666'>?</span>"* ]]
    [ "$(calls)" -eq 0 ]
}

@test "hwmon applet reads GPU temp and power from a fresh watcher file" {
    run bash "$ARGOS/hwmon.2l.10s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"51°C"* ]]
    [[ "$output" == *"14"*W* ]]
    [ "$(calls)" -eq 0 ]
}

@test "hwmon applet still prints on a machine with no thermal zone" {
    HWMON_THERMAL_FILE="$WORK/no-thermal-zone" run bash "$ARGOS/hwmon.2l.10s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"51°C"* ]]
}

@test "hwmon applet falls back to nvidia-smi when the watcher file is stale" {
    touch -d '-1 minute' "$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/hwmon.2l.10s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"66°C"* ]]
    [ "$(calls)" -eq 2 ]
}

# Red means an emergency to Piotr (26 Nov 2026: "for me red means emergency").
# A spill past ~10.5 GB only slows GPU work, so it is orange; red is kept for a
# card about 98% full, where new allocations start failing.
@test "VRAM past the spill point is orange, not red" {
    echo '{"gpu":{"vram_used_mib":11023.2,"utilization_percent":12}}' >"$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"<span color='#ff9900'>10.8G</span>"* ]]
}

@test "VRAM at 98% of the 12 GB card is red" {
    echo '{"gpu":{"vram_used_mib":12000,"utilization_percent":12}}' >"$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"<span color='#ff4444'>11.7G</span>"* ]]
}

# Busy is not an emergency: the thermal target protects the machine, and no
# alert fires on usage, so CPU and GPU usage stop at orange (26 Nov 2026).
@test "a GPU at full power is orange, not red" {
    echo '{"gpu":{"vram_used_mib":2000,"utilization_percent":95,"power_w":98.7}}' >"$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"<span color='#ff9900'>H</span>"* ]]
    [[ "$output" != *"#ff4444"* ]]
}

# A resting card reads up to 100% usage from drawing one window (26 Dec 2026).
@test "desktop power is a green L however busy the card says it is" {
    for w in 5.1 14.47 40.9; do
        echo '{"gpu":{"vram_used_mib":2000,"utilization_percent":96,"power_w":'$w'}}' >"$RESOURCE_WATCHER_STATE"
        run bash "$ARGOS/system.1l.1s.sh"
        [ "$status" -eq 0 ]
        [[ "$output" == *"<span color='#44ff44'>L</span>"* ]]
    done
    echo '{"gpu":{"vram_used_mib":2000,"utilization_percent":96,"power_w":41}}' >"$RESOURCE_WATCHER_STATE"
    run bash "$ARGOS/system.1l.1s.sh"
    [[ "$output" == *"<span color='#f1fa8c'>M</span>"* ]]
}

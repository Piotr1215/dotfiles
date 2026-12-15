#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

notifications="$test_dir/state/kctx/notifications.log"
mailer_calls="$test_dir/msmtp-calls"
cat >"$test_dir/msmtp" <<'MSMTP'
#!/usr/bin/env bash
printf 'called\n' >>"$KCTX_TEST_MAILER_CALLS"
MSMTP
chmod +x "$test_dir/msmtp"

PATH="$test_dir:$PATH" \
KCTX_TEST_MAILER_CALLS="$mailer_calls" \
KCTX_NOTIFICATIONS_LOG="$notifications" \
KCTX_HEALTH_HOST="serval" \
KCTX_HEALTH_LOG=$'refresh failed: \033[31mexpired login\033[0m' \
    "$repo_root/scripts/__kctx_health_notify.sh"
grep -F 'host=serval health refresh failed' "$notifications"
grep -Fqx 'refresh failed: expired login' "$notifications"
[[ "$(stat -c '%a' "$test_dir/state/kctx")" == 700 ]]
[[ "$(stat -c '%a' "$notifications")" == 600 ]]
if grep -q $'\033' "$notifications"; then
    echo 'notification log contains an ANSI escape' >&2
    exit 1
fi
[[ ! -e "$mailer_calls" ]]

service="$repo_root/.config/systemd/user/kctx-health.service"
alert="$repo_root/.config/systemd/user/kctx-health-alert.service"
timer="$repo_root/.config/systemd/user/kctx-health.timer"
grep -Fqx 'OnFailure=kctx-health-alert.service' "$service"
grep -Fqx 'ExecStart=%h/.local/bin/kctx connections refresh --jobs 1' "$service"
# No CPU or IO limit (Piotr, 15 Dec: "cpu should go"). A bare ! grep never fails under set -e.
if grep -Eq '^(Nice|CPUQuota|CPUWeight|IOSchedulingClass)=' "$service"; then echo 'kctx-health.service carries a CPU or IO limit' >&2; exit 1; fi
grep -Fqx 'TimeoutStartSec=5min' "$service"
grep -Fqx 'OnCalendar=*:0/30' "$timer"
grep -Fqx 'Persistent=true' "$timer"
if grep -Eq '^On(Active|UnitActive)Sec=' "$timer"; then
    echo 'kctx timer has a reload-relative schedule' >&2
    exit 1
fi
grep -Fqx 'RandomizedDelaySec=2min' "$timer"
grep -Fqx 'ExecStart=%h/dev/dotfiles/scripts/__kctx_health_notify.sh' "$alert"
grep -Fqx 'Description=Record a kctx connection refresh failure' "$alert"
if rg -n 'msmtp|sendmail|mailx|mailto|KCTX_HEALTH_MAILER|KCTX_CREDENTIAL_MAILER' \
    "$repo_root/scripts/__kctx_health_notify.sh" \
    "$repo_root/scripts/__kctx_credential_notify.sh" \
    "$repo_root/.config/systemd/user/kctx-health.service" \
    "$repo_root/.config/systemd/user/kctx-health-alert.service"; then
    echo 'kctx notification sender still contains an email path' >&2
    exit 1
fi

printf 'kctx health local notification test passed\n'

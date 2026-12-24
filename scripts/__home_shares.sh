#!/usr/bin/env bash
# The NAS videos folder is there only while serval is on the home LAN.
#
# Its server has a home address, so elsewhere each look into /mnt/nas-vids (df, btop,
# updatedb) hangs for 15 seconds and fails, and a Flatpak app started in that time does
# not start at all: "bwrap: Can't bind mount /oldroot/mnt", LibreWolf on 23 Dec 2026.
# So the automount is off away from home. A drop-in holds it back at boot until this
# script has seen the home LAN (fstab's noauto does not hold back an automount):
#   /etc/systemd/system/mnt-nas\x2dvids.automount.d/home-only.conf
#     [Unit]
#     ConditionPathExists=/run/serval-home-lan
#
# A NetworkManager dispatcher script (args: interface, action), run by hand with no args.
# NM only runs root-owned files, so it is installed as a copy, first in the order because
# the others may wait on the network:
#   sudo install -m 755 -o root -g root scripts/__home_shares.sh \
#     /etc/NetworkManager/dispatcher.d/10-home-shares
set -eo pipefail
export PATH="${HOME_SHARES_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}"

dir=/mnt/nas-vids
unit='mnt-nas\x2dvids'
flag="${HOME_SHARES_FLAG:-/run/serval-home-lan}"

case "${2:-up}" in up | down) ;; *) exit 0 ;; esac
case "${1:-en}" in wl* | en*) ;; *) exit 0 ;; esac

# As Piotr: root must not run a file that he, or an agent, can change.
at_home() { timeout 15 runuser -u decoder -- /home/decoder/.claude/scripts/__net_place.sh has home-lan; }

if at_home; then
	[[ ! -e "$flag" ]] || exit 0
	: >"$flag"
	systemctl start "$unit.automount"
	logger -t home-shares "on the home LAN: $dir is available"
	exit 0
fi

rm -f -- "$flag"
systemctl is-active -q "$unit.automount" "$unit.mount" || exit 0
# Off the LAN an ordinary unmount would wait for the server.
[[ -z "$(findmnt -rn -t nfs,nfs4 --mountpoint "$dir")" ]] || umount -l "$dir" || true
timeout 40 systemctl stop "$unit.automount" "$unit.mount"
systemctl reset-failed "$unit.mount" 2>/dev/null || true
logger -t home-shares "away from the home LAN: $dir is off"

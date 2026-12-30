#!/usr/bin/env bash
# Page on a failing disk before and after it costs us a filesystem.
# On 2026-11-13 /mnt/data went emergency_ro while /proc/mounts still said
# `rw,…,emergency_ro`, and SMART stayed "PASSED" with 400 pending sectors.
#
# Also warns when the SSD root runs low: a nixpkgs bump needs ~22 GiB at once.
#
# Env: TELEGRAM_ALERT (injected by the module), SMART_DEVICES (dev:type,…).
body=""

ro=$(awk '$3 ~ /^(ext4|xfs|btrfs)$/ && $2 !~ /^\/nix\/store|^\/var\/lib\/agent-db\// \
          && $4 ~ /(^|,)(ro|emergency_ro)(,|$)/ { print $1, $2 }' /proc/mounts)
[ -n "$ro" ] && body+="read-only: $ro"$'\n'

# Kept in the superblock until fsck clears it.
for d in /sys/fs/ext4/*/; do
  [ -f "$d/errors_count" ] || continue
  n=$(<"$d/errors_count")
  [ "$n" -gt 0 ] || continue
  body+="ext4 $(basename "$d"): $n error(s), last in $(<"$d/last_error_func") at $(date -d @"$(<"$d/last_error_time")" '+%F %T')"$'\n'
done

for spec in ${SMART_DEVICES//,/ }; do
  dev=${spec%%:*}
  # smartctl's exit status is a bit mask: 1 and 2 mean it could not read the disk.
  smart=$(smartctl -j -A -d "${spec#*:}" "$dev") && rc=0 || rc=$?
  if [ $((rc & 3)) -ne 0 ]; then
    body+="SMART $dev: unreadable (smartctl exit $rc)"$'\n'
    continue
  fi
  if out=$(jq -r --arg dev "$dev" '
    .ata_smart_attributes.table[]? | select(.id == 5 or .id == 197 or .id == 198)
    | select(.raw.value > 0) | "SMART \($dev): \(.name)=\(.raw.value)"' <<<"$smart"); then
    [ -z "$out" ] || body+="$out"$'\n'
  else
    body+="SMART $dev: unparsable"$'\n'
  fi
done

[ -n "$body" ] && body="<code>${body%$'\n'}</code>"
printf '%s' "$body" | "$TELEGRAM_ALERT" disk-health "Disk failing on rpi5"

space=""
free=$(df --output=avail -BG / | tail -n 1 | tr -dc 0-9)
[ "$free" -lt 30 ] && space="<code>/: $free GiB free (alert below 30)</code>"
printf '%s' "$space" | "$TELEGRAM_ALERT" disk-space "SSD filling up on rpi5"

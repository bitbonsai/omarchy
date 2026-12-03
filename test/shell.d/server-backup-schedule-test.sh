#!/bin/bash

# Scheduled backups install daily backup and weekly verify systemd timers,
# store the repository password root-only, and surface stale/failed backup
# warnings in omarchy-status.

set -euo pipefail
source "$(dirname "$0")/base-test.sh"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

export HOME="$test_tmp/home"
export OMARCHY_BACKUP_ETC_DIR="$test_tmp/etc/omarchy"
export OMARCHY_BACKUP_STATE_DIR="$test_tmp/var/lib/omarchy"
export OMARCHY_BACKUP_SYSTEMD_DIR="$test_tmp/etc/systemd/system"
export OMARCHY_BACKUP_ALLOW_NONROOT=1
mkdir -p "$HOME" "$test_tmp/bin" "$OMARCHY_BACKUP_STATE_DIR"
PATH="$test_tmp/bin:$PATH"

systemctl_log="$test_tmp/systemctl.log"
cat >"$test_tmp/bin/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$systemctl_log"
case "\$1" in
  is-active) printf 'active\nactive\ninactive\n' ;;
  is-enabled) exit 1 ;;
  *) exit 0 ;;
esac
EOF
cat >"$test_tmp/bin/omarchy-cmd-present" <<'EOF'
#!/bin/bash
exit 1
EOF
cat >"$test_tmp/bin/omarchy-server-update-watch" <<'EOF'
#!/bin/bash
exit 0
EOF
cat >"$test_tmp/bin/omarchy-server-setup-steps" <<'EOF'
#!/bin/bash
exit 0
EOF
cat >"$test_tmp/bin/omarchy-version" <<'EOF'
#!/bin/bash
echo "test"
EOF
chmod +x "$test_tmp/bin/"*

backup="$ROOT/bin/omarchy-backup"
status="$ROOT/bin/omarchy-status"

# 1. Before backups are scheduled, omarchy-status does not show Backups.
out=$("$status")
[[ $out != *"Backups"* ]] || fail "status hides Backups before configured" "$out"
pass "status hides Backups before configured"

# 2. schedule creates timers, services, conf, and 0600 password file.
pw_in="$test_tmp/pw-input"
printf 'super-secret-pass\n' >"$pw_in"
RESTIC_PASSWORD_FILE="$pw_in" "$backup" schedule /mnt/nas/backup --stop >/dev/null

[[ -f $OMARCHY_BACKUP_ETC_DIR/backup.conf ]] || fail "backup.conf created"
[[ -f $OMARCHY_BACKUP_ETC_DIR/backup-password ]] || fail "backup-password created"
perm=$(stat -c '%a' "$OMARCHY_BACKUP_ETC_DIR/backup-password")
[[ $perm == "600" ]] || fail "backup-password is 0600" "$perm"
grep -q 'OnCalendar=\*-\*-\* 03:00:00' "$OMARCHY_BACKUP_SYSTEMD_DIR/omarchy-backup.timer" || fail "daily timer schedule"
grep -q 'OnCalendar=Sun \*-\*-\* 04:00:00' "$OMARCHY_BACKUP_SYSTEMD_DIR/omarchy-backup-verify.timer" || fail "weekly verify timer schedule"
grep -q -- '--yes --stop' "$OMARCHY_BACKUP_SYSTEMD_DIR/omarchy-backup.service" || fail "service passes --yes --stop"
grep -q 'enable --now omarchy-backup.timer omarchy-backup-verify.timer' "$systemctl_log" || fail "timers enabled"
pass "schedule installs timers, services, and 0600 password"

# 3. Scheduled but never run yet -> warning.
out=$("$status")
[[ $out == *"⚠ Backups"* && $out == *"not completed a run yet"* ]] || fail "warns when scheduled but never run" "$out"
pass "warns when scheduled but never run"

# 4. Recent good backup (1 hour ago) -> healthy.
now=1800000000
echo $(( now - 3600 )) >"$OMARCHY_BACKUP_STATE_DIR/backup-last-ok"
out=$(OMARCHY_NOW=$now "$status")
[[ $out == *"✓ Backups"* ]] || fail "healthy when last backup is recent" "$out"
pass "healthy when last backup is recent"

# 5. Stale backup (3 days ago) -> warning with age in days.
echo $(( now - 259200 )) >"$OMARCHY_BACKUP_STATE_DIR/backup-last-ok"
out=$(OMARCHY_NOW=$now "$status")
[[ $out == *"⚠ Backups"* && $out == *"3 days old"* ]] || fail "warns when backup is stale (>48h)" "$out"
pass "warns when backup is stale (>48h)"

# 6. Failed backup -> warning even if backup-last-ok is recent.
echo $(( now - 600 )) >"$OMARCHY_BACKUP_STATE_DIR/backup-last-ok"
echo "$now create: restic backup failed" >"$OMARCHY_BACKUP_STATE_DIR/backup-last-fail"
out=$(OMARCHY_NOW=$now "$status")
[[ $out == *"⚠ Backups"* && $out == *"Last backup failed"* ]] || fail "warns when last backup failed" "$out"
pass "warns when last backup failed"

# 7. unschedule removes timers, conf, and password.
"$backup" unschedule >/dev/null
[[ ! -e $OMARCHY_BACKUP_SYSTEMD_DIR/omarchy-backup.timer ]] || fail "daily timer removed"
[[ ! -e $OMARCHY_BACKUP_ETC_DIR/backup-password ]] || fail "backup-password removed"
pass "unschedule removes timers and credentials"

#!/bin/bash

# Tests for Omarchy Server journey features:
# - omarchy-server-install (Tailscale-only rootless Quadlets in ~/services/<app>)
# - omarchy-tunnel (publish/unpublish ingress + DNS route)
# - omarchy-server-alerts (ntfy setup, deduplicated alerts, recovery notice, disable)

set -euo pipefail
source "$(dirname "$0")/base-test.sh"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

export HOME="$test_tmp/home"
export OMARCHY_SERVICES_DIR="$HOME/services"
export OMARCHY_QUADLET_DIR="$HOME/.config/containers/systemd"
export OMARCHY_USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
export OMARCHY_TUNNEL_CONF="$HOME/.config/omarchy/tunnel.conf"
export OMARCHY_TUNNEL_ROUTES="$HOME/.config/omarchy/tunnel-routes"
export OMARCHY_CLOUDFLARED_DIR="$HOME/.cloudflared"
export OMARCHY_ALERTS_CONF="$HOME/.config/omarchy/alerts.conf"
export OMARCHY_ALERTS_STATE="$HOME/.local/state/omarchy/alerts-last"
mkdir -p "$HOME" "$test_tmp/bin"
PATH="$test_tmp/bin:$PATH"

log_systemctl="$test_tmp/systemctl.log"
log_cf="$test_tmp/cloudflared.log"
log_curl="$test_tmp/curl.log"
status_file="$test_tmp/status.out"

cat >"$test_tmp/bin/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$log_systemctl"
exit 0
EOF
cat >"$test_tmp/bin/tailscale" <<'EOF'
#!/bin/bash
[[ $1 == "ip" ]] && echo "100.64.0.42"
EOF
cat >"$test_tmp/bin/cloudflared" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$log_cf"
exit 0
EOF
cat >"$test_tmp/bin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$log_curl"
exit 0
EOF
cat >"$test_tmp/bin/omarchy-status" <<EOF
#!/bin/bash
cat "$status_file"
EOF
chmod +x "$test_tmp/bin/"*

# 1. Install Vaultwarden -> Quadlet binds localhost + Tailscale only, never 0.0.0.0.
"$ROOT/bin/omarchy-server-install" vaultwarden >/dev/null
qfile="$OMARCHY_QUADLET_DIR/vaultwarden.container"
[[ -f $qfile ]] || fail "vaultwarden quadlet created"
grep -q 'PublishPort=127.0.0.1:8222:80' "$qfile" || fail "binds localhost"
grep -q 'PublishPort=100.64.0.42:8222:80' "$qfile" || fail "binds tailscale IP"
! grep -q '0\.0\.0\.0' "$qfile" || fail "never binds 0.0.0.0"
[[ -f $OMARCHY_SERVICES_DIR/vaultwarden/.omarchy-app ]] || fail "app metadata written"
grep -q -- '--user start vaultwarden.service' "$log_systemctl" || fail "starts user service"
pass "omarchy-server-install creates Tailscale-only Quadlet and starts it"

# 2. Cloudflare Tunnel publish & unpublish
mkdir -p "$(dirname "$OMARCHY_TUNNEL_CONF")" "$OMARCHY_CLOUDFLARED_DIR"
cat >"$OMARCHY_TUNNEL_CONF" <<'EOF'
DOMAIN=yourdomain.com
TUNNEL_NAME=omarchy-test
TUNNEL_ID=11111111-2222-3333-4444-555555555555
EOF
"$ROOT/bin/omarchy-tunnel" publish vaultwarden 8222 >/dev/null
grep -q 'hostname: vaultwarden.yourdomain.com' "$OMARCHY_CLOUDFLARED_DIR/config.yml" || fail "ingress hostname written"
grep -q 'service: http://127.0.0.1:8222' "$OMARCHY_CLOUDFLARED_DIR/config.yml" || fail "ingress backend written"
grep -q 'tunnel route dns --overwrite-dns omarchy-test vaultwarden.yourdomain.com' "$log_cf" || fail "DNS route created"
pass "omarchy-tunnel publish updates ingress and DNS route"

"$ROOT/bin/omarchy-tunnel" unpublish vaultwarden >/dev/null
! grep -q 'vaultwarden.yourdomain.com' "$OMARCHY_CLOUDFLARED_DIR/config.yml" || fail "ingress hostname removed"
pass "omarchy-tunnel unpublish removes ingress route"

# 3. Alerts setup, dedupe, recovery, disable
"$ROOT/bin/omarchy-server-alerts" setup "https://ntfy.sh/omarchy-test-123" >/dev/null
[[ -f $OMARCHY_USER_SYSTEMD_DIR/omarchy-alerts.timer ]] || fail "alerts timer installed"
: >"$log_curl"

printf 'Omarchy Server\n✓ SSH  ⚠ Backups\n⚠ Last backup failed\n' >"$status_file"
"$ROOT/bin/omarchy-server-alerts" check
[[ $(wc -l <"$log_curl") -eq 1 ]] || fail "sends alert on new problem"
"$ROOT/bin/omarchy-server-alerts" check
[[ $(wc -l <"$log_curl") -eq 1 ]] || fail "deduplicates repeated identical problem"
pass "omarchy-server-alerts sends once per problem without spamming"

printf 'Omarchy Server\n✓ SSH  ✓ Backups\n' >"$status_file"
"$ROOT/bin/omarchy-server-alerts" check
[[ $(wc -l <"$log_curl") -eq 2 ]] || fail "sends all-clear when recovered"
pass "omarchy-server-alerts sends all-clear on recovery"

"$ROOT/bin/omarchy-server-alerts" disable >/dev/null
[[ ! -e $OMARCHY_ALERTS_CONF && ! -e $OMARCHY_USER_SYSTEMD_DIR/omarchy-alerts.timer ]] || fail "disable cleans up"
pass "omarchy-server-alerts disable removes config and timer"

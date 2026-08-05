#!/usr/bin/env bash
#
# setup-3x-ui.sh
#
# One-command installer for the 3x-ui panel (Xray-core web UI) on a fresh VDS.
#
# It wraps the official MHSanaei/3x-ui installer and drives it fully
# non-interactively, so the whole install is reproducible: credentials, panel
# port and panel path are pinned up front instead of being typed at prompts.
# On top of the upstream script it adds:
#
#   * pre-flight checks (root / apt / systemd / architecture)
#   * lockout-safe firewall handling — the real SSH port is detected from
#     sshd_config and the live session before any rule is touched
#   * post-install verification (service active, port listening, panel answers)
#
# Tested target: Debian 11/12, Ubuntu 20.04/22.04/24.04 (systemd + apt).
# Run as root on the server:
#
#     bash setup-3x-ui.sh
#
# Optional environment overrides:
#   PANEL_PORT=2053         Panel TCP port
#   PANEL_USER=admin        Panel username        (random if unset)
#   PANEL_PASS=secret       Panel password        (random if unset)
#   PANEL_PATH=mypanel      Panel URL base path   (random if unset)
#   SERVER_IP=1.2.3.4       Public IP used in the printed URL (auto-detected)
#   MANAGE_FIREWALL=true    Add an allow-rule for the panel port to an
#                           already-active ufw (default true; never enables ufw)
#   ENABLE_UFW=true         Additionally turn ufw ON if it is inactive, after
#                           allowing SSH + panel (default false — opt in only)
#   XUI_SSL_MODE=none       Passed through to the upstream installer
#                           (none | domain | ip); see README before enabling
#
set -euo pipefail

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# Read a bounded chunk from /dev/urandom and *then* filter it. Piping urandom
# into `head -c` instead would leave `tr` killed by SIGPIPE, which `pipefail`
# turns into a fatal error for the whole script.
gen_string() {
    local n="$1" out=""
    while [ "${#out}" -lt "$n" ]; do
        out+="$(head -c "$((n * 4 + 32))" /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
    done
    printf '%s' "${out:0:n}"
}

# ----------------------------------------------------------------------------
# Pre-flight
# ----------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "Please run this script as root."
command -v apt-get > /dev/null 2>&1 || die "This installer supports Debian/Ubuntu (apt) systems only."
[ -d /run/systemd/system ] || die "This installer requires systemd."

case "$(uname -m)" in
    x86_64 | amd64 | aarch64 | arm64 | armv7* | armv6* | armv5* | s390x | i*86 | x86) ;;
    *) die "Unsupported CPU architecture: $(uname -m)" ;;
esac

UPSTREAM_URL="${UPSTREAM_URL:-https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh}"
UPSTREAM_FALLBACK="https://raw.githubusercontent.com/MHSanaei/3x-ui/master/install.sh"

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
# Re-running the script must not silently rotate the login. If a previous run
# left its credentials file behind, those values become the defaults, so only
# what the caller explicitly overrides actually changes.
RESULT_FILE="/etc/x-ui/install-result.env"
if [ -r "$RESULT_FILE" ]; then
    log "Found a previous install (${RESULT_FILE}) — reusing its credentials."
    # shellcheck disable=SC1090
    . "$RESULT_FILE"
    PANEL_PORT="${PANEL_PORT:-${XUI_PANEL_PORT:-}}"
    PANEL_USER="${PANEL_USER:-${XUI_USERNAME:-}}"
    PANEL_PASS="${PANEL_PASS:-${XUI_PASSWORD:-}}"
    PANEL_PATH="${PANEL_PATH:-${XUI_WEB_BASE_PATH:-}}"
fi

PANEL_PORT="${PANEL_PORT:-2053}"
PANEL_USER="${PANEL_USER:-admin}"
PANEL_PASS="${PANEL_PASS:-$(gen_string 16)}"
PANEL_PATH="${PANEL_PATH:-$(gen_string 12)}"
MANAGE_FIREWALL="${MANAGE_FIREWALL:-true}"
ENABLE_UFW="${ENABLE_UFW:-false}"

[[ "$PANEL_PORT" =~ ^[0-9]+$ ]] && [ "$PANEL_PORT" -ge 1 ] && [ "$PANEL_PORT" -le 65535 ] \
    || die "PANEL_PORT must be a number between 1 and 65535 (got: '${PANEL_PORT}')."
[ "${#PANEL_PASS}" -ge 8 ] || die "PANEL_PASS must be at least 8 characters long."
[[ "$PANEL_PATH" =~ ^[A-Za-z0-9_-]{4,}$ ]] \
    || die "PANEL_PATH must be >=4 chars of letters/digits/-/_ (got: '${PANEL_PATH}')."

log "Installing base packages (curl, ca-certificates, tar, ...) ..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y curl ca-certificates tar tzdata

# Detect the public IP used only to compose the printed access URL. The panel
# itself always binds 0.0.0.0, so a failed lookup is not fatal.
if [ -z "${SERVER_IP:-}" ]; then
    for provider in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
        SERVER_IP="$(curl -fsS --max-time 8 "$provider" 2> /dev/null | tr -d '[:space:]' || true)"
        [[ "$SERVER_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break
        SERVER_IP=""
    done
fi
if [ -z "$SERVER_IP" ]; then
    SERVER_IP="$(ip -4 route get 1.1.1.1 2> /dev/null | grep -oP 'src \K\S+' | head -n1 || true)"
fi
[ -n "$SERVER_IP" ] || warn "Could not detect the public IP; the access URL will need it filled in by hand."

log "Panel port  : ${PANEL_PORT}"
log "Panel user  : ${PANEL_USER}"
log "Panel path  : /${PANEL_PATH}/"
log "Server IP   : ${SERVER_IP:-<unknown>}"

# ----------------------------------------------------------------------------
# Firewall — figure out every port that keeps SSH alive BEFORE touching rules.
#
# The panel port is useless if the box becomes unreachable, so the SSH port is
# read from sshd_config and from the live connection rather than assumed to be
# 22. A server moved to a custom port is the normal case, not the exception.
# ----------------------------------------------------------------------------
detect_ssh_ports() {
    local ports=""
    if command -v sshd > /dev/null 2>&1; then
        ports="$(sshd -T 2> /dev/null | awk '/^port /{print $2}' || true)"
    fi
    if [ -z "$ports" ]; then
        ports="$(awk '/^[[:space:]]*[Pp]ort[[:space:]]+[0-9]+/{print $2}' \
            /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2> /dev/null || true)"
    fi
    # The port this very session arrived on is authoritative if anything is.
    if [ -n "${SSH_CONNECTION:-}" ]; then
        ports="${ports}"$'\n'"$(awk '{print $4}' <<< "$SSH_CONNECTION")"
    fi
    [ -n "$(tr -d '[:space:]' <<< "$ports")" ] || ports="22"
    tr ' ' '\n' <<< "$ports" | grep -E '^[0-9]+$' | sort -un
}

configure_firewall() {
    [ "$MANAGE_FIREWALL" = "true" ] || { log "MANAGE_FIREWALL=false, leaving the firewall untouched."; return 0; }
    command -v ufw > /dev/null 2>&1 || { log "ufw is not installed, leaving the firewall untouched."; return 0; }

    local ssh_ports active
    ssh_ports="$(detect_ssh_ports)"
    active="$(ufw status 2> /dev/null | head -n1 || true)"

    if grep -q "Status: active" <<< "$active"; then
        log "ufw is active — allowing panel port ${PANEL_PORT}/tcp."
        ufw allow "${PANEL_PORT}/tcp" > /dev/null 2>&1 || warn "Failed to add the ufw rule for ${PANEL_PORT}/tcp."
        return 0
    fi

    if [ "$ENABLE_UFW" != "true" ]; then
        log "ufw is inactive and ENABLE_UFW is not set — not enabling it (nothing is blocked)."
        return 0
    fi

    log "Enabling ufw. Keeping SSH reachable on: $(tr '\n' ' ' <<< "$ssh_ports")"
    local p
    while read -r p; do
        [ -n "$p" ] && ufw allow "${p}/tcp" > /dev/null 2>&1
    done <<< "$ssh_ports"
    ufw allow "${PANEL_PORT}/tcp" > /dev/null 2>&1
    ufw --force enable > /dev/null 2>&1 || warn "Failed to enable ufw."
}

# ----------------------------------------------------------------------------
# Install 3x-ui via the official installer, driven non-interactively
# ----------------------------------------------------------------------------
INSTALLER="$(mktemp /tmp/3x-ui-install.XXXXXX.sh)"
cleanup() { rm -f "$INSTALLER"; }
trap cleanup EXIT

log "Downloading the official 3x-ui installer ..."
if ! curl -fsSL --max-time 60 -o "$INSTALLER" "$UPSTREAM_URL"; then
    warn "Primary URL failed, trying the fallback branch ..."
    curl -fsSL --max-time 60 -o "$INSTALLER" "$UPSTREAM_FALLBACK" \
        || die "Could not download the 3x-ui installer. Check the server's outbound connectivity to raw.githubusercontent.com."
fi
[ -s "$INSTALLER" ] || die "Downloaded installer is empty."
head -n1 "$INSTALLER" | grep -q '^#!' || die "Downloaded installer does not look like a shell script."

log "Running the 3x-ui installer (non-interactive) ..."
XUI_NONINTERACTIVE=1 \
XUI_USERNAME="$PANEL_USER" \
XUI_PASSWORD="$PANEL_PASS" \
XUI_PANEL_PORT="$PANEL_PORT" \
XUI_WEB_BASE_PATH="$PANEL_PATH" \
XUI_SERVER_IP="${SERVER_IP:-}" \
XUI_SSL_MODE="${XUI_SSL_MODE:-none}" \
XUI_DB_TYPE="${XUI_DB_TYPE:-sqlite}" \
    bash "$INSTALLER"

# The upstream script only applies pinned settings on a *fresh* database. On a
# re-run over an existing install it leaves the old values alone, so enforce
# them here to keep the script idempotent and its output truthful.
if [ -x /usr/local/x-ui/x-ui ]; then
    log "Enforcing panel settings ..."
    /usr/local/x-ui/x-ui setting \
        -username "$PANEL_USER" \
        -password "$PANEL_PASS" \
        -port "$PANEL_PORT" \
        -webBasePath "$PANEL_PATH" > /dev/null
    systemctl restart x-ui
fi

configure_firewall

# ----------------------------------------------------------------------------
# Verification
# ----------------------------------------------------------------------------
log "Verifying the installation ..."
FAILED=0

systemctl is-enabled x-ui > /dev/null 2>&1 \
    && log "x-ui is enabled at boot" \
    || { warn "x-ui is NOT enabled at boot"; FAILED=1; }

# The service needs a moment to bind after the restart above.
for _ in $(seq 1 15); do
    systemctl is-active --quiet x-ui && break
    sleep 1
done
systemctl is-active --quiet x-ui \
    && log "x-ui service is running" \
    || { warn "x-ui service is NOT running (journalctl -u x-ui -n 50)"; FAILED=1; }

for _ in $(seq 1 15); do
    curl -fsS --max-time 5 -o /dev/null "http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/" && break
    sleep 1
done
if curl -fsS --max-time 5 -o /dev/null "http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/"; then
    log "Panel answers on port ${PANEL_PORT} at /${PANEL_PATH}/"
else
    warn "Panel did NOT answer on http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/"
    FAILED=1
fi

if compgen -G '/usr/local/x-ui/bin/xray-linux-*' > /dev/null; then
    log "Xray-core binary is present"
else
    warn "Xray-core binary not found under /usr/local/x-ui/bin/"
    FAILED=1
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
ACCESS_URL="http://${SERVER_IP:-<SERVER_IP>}:${PANEL_PORT}/${PANEL_PATH}/"

echo
echo "============================================================"
if [ "$FAILED" -eq 0 ]; then
    echo "  3x-ui is installed and running"
else
    echo "  3x-ui installed WITH WARNINGS — see the [!] lines above"
fi
echo "============================================================"
echo "  URL       : ${ACCESS_URL}"
echo "  Username  : ${PANEL_USER}"
echo "  Password  : ${PANEL_PASS}"
echo "------------------------------------------------------------"
echo "  Credentials are also saved to /etc/x-ui/install-result.env"
echo "  Panel management CLI: x-ui"
echo "============================================================"
echo
warn "The panel is served over plain HTTP. Put it behind TLS before"
warn "using it seriously — see the README section 'HTTPS'."

exit "$FAILED"

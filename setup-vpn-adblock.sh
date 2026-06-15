#!/usr/bin/env bash
#
# setup-vpn-adblock.sh
#
# One-command installer for a personal VPN with built-in ad/tracker blocking:
#   * WireGuard      -> fast, modern VPN tunnel
#   * AdGuard Home   -> DNS-level ad & tracker blocking for every connected device
#
# Tested target: Debian 11/12, Ubuntu 20.04/22.04/24.04 (systemd + apt).
# Run as root on a fresh VDS:
#
#     bash setup-vpn-adblock.sh
#
# When it finishes it prints a QR code: scan it with the WireGuard app on your
# phone and you are connected. All traffic is tunneled and ad-filtered.
#
# Optional environment overrides:
#   ENDPOINT=1.2.3.4      Public IP/hostname clients connect to (auto-detected otherwise)
#   WG_PORT=51820         WireGuard UDP port
#   WG_NET=10.8.0         VPN /24 network prefix (server becomes <prefix>.1)
#   FIRST_CLIENT=phone    Name of the first generated client config
#
set -euo pipefail

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Please run this script as root."
command -v apt-get >/dev/null 2>&1 || die "This installer supports Debian/Ubuntu (apt) systems only."
[ -d /run/systemd/system ] || die "This installer requires systemd."

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
WG_PORT="${WG_PORT:-51820}"
WG_NET="${WG_NET:-10.8.0}"
WG_IFACE="wg0"
SERVER_WG_IP="${WG_NET}.1"
FIRST_CLIENT="${FIRST_CLIENT:-client1}"
CLIENT_DIR="/root/wireguard-clients"
PARAMS="/etc/wireguard/params"

# Detect the interface that reaches the internet (for NAT/masquerade).
EGRESS_IFACE="$(ip -4 route ls default 2>/dev/null | grep -oP 'dev \K\S+' | head -n1 || true)"
[ -n "$EGRESS_IFACE" ] || die "Could not detect the default network interface."

# Detect / accept the public endpoint clients will dial.
if [ -z "${ENDPOINT:-}" ]; then
    ENDPOINT="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
    [ -n "$ENDPOINT" ] || ENDPOINT="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -n1 || true)"
fi
[ -n "$ENDPOINT" ] || die "Could not auto-detect public IP. Re-run with ENDPOINT=<your.public.ip>."

log "Egress interface : $EGRESS_IFACE"
log "Public endpoint  : ${ENDPOINT}:${WG_PORT}/udp"
log "VPN network      : ${WG_NET}.0/24 (server ${SERVER_WG_IP})"

# ----------------------------------------------------------------------------
# Packages
# ----------------------------------------------------------------------------
log "Installing packages (wireguard, qrencode, ...) ..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y wireguard wireguard-tools iptables qrencode curl ca-certificates apache2-utils

# ----------------------------------------------------------------------------
# Kernel IP forwarding (persistent)
# ----------------------------------------------------------------------------
log "Enabling IPv4 forwarding ..."
cat > /etc/sysctl.d/99-wireguard.conf <<EOF
net.ipv4.ip_forward = 1
EOF
sysctl --system >/dev/null

# ----------------------------------------------------------------------------
# WireGuard server
# ----------------------------------------------------------------------------
umask 077
mkdir -p /etc/wireguard "$CLIENT_DIR"

if [ -f "/etc/wireguard/${WG_IFACE}.conf" ]; then
    warn "/etc/wireguard/${WG_IFACE}.conf already exists - leaving it untouched."
    # shellcheck disable=SC1090
    source "$PARAMS"
else
    log "Generating WireGuard server keys ..."
    SERVER_PRIV_KEY="$(wg genkey)"
    SERVER_PUB_KEY="$(echo "$SERVER_PRIV_KEY" | wg pubkey)"

    cat > "$PARAMS" <<EOF
ENDPOINT=${ENDPOINT}
WG_PORT=${WG_PORT}
WG_NET=${WG_NET}
WG_IFACE=${WG_IFACE}
SERVER_WG_IP=${SERVER_WG_IP}
SERVER_PUB_KEY=${SERVER_PUB_KEY}
EGRESS_IFACE=${EGRESS_IFACE}
CLIENT_DIR=${CLIENT_DIR}
EOF

    log "Writing /etc/wireguard/${WG_IFACE}.conf ..."
    cat > "/etc/wireguard/${WG_IFACE}.conf" <<EOF
# Managed by setup-vpn-adblock.sh - add peers with add-client.sh
[Interface]
Address = ${SERVER_WG_IP}/24
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV_KEY}

# NAT + forwarding so VPN clients reach the internet through this server
PostUp   = iptables -A FORWARD -i ${WG_IFACE} -j ACCEPT
PostUp   = iptables -A FORWARD -o ${WG_IFACE} -j ACCEPT
PostUp   = iptables -t nat -A POSTROUTING -o ${EGRESS_IFACE} -j MASQUERADE
PostDown = iptables -D FORWARD -i ${WG_IFACE} -j ACCEPT
PostDown = iptables -D FORWARD -o ${WG_IFACE} -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -o ${EGRESS_IFACE} -j MASQUERADE
EOF
fi

log "Enabling and starting wg-quick@${WG_IFACE} ..."
systemctl enable --now "wg-quick@${WG_IFACE}" >/dev/null 2>&1 || systemctl restart "wg-quick@${WG_IFACE}"

# ----------------------------------------------------------------------------
# AdGuard Home (DNS ad/tracker blocking)
# ----------------------------------------------------------------------------
ADGUARD_DIR="/opt/AdGuardHome"
ADGUARD_BIN="${ADGUARD_DIR}/AdGuardHome"
ADGUARD_CONF="${ADGUARD_DIR}/AdGuardHome.yaml"
ADGUARD_USER="admin"
ADGUARD_PASS=""

if [ ! -x "$ADGUARD_BIN" ]; then
    log "Installing AdGuard Home ..."
    curl -fsSL https://raw.githubusercontent.com/AdguardTeam/AdGuardHome/master/scripts/install.sh | sh -s -- -v
fi

# Stop the service while we (re)write the configuration.
systemctl stop AdGuardHome >/dev/null 2>&1 || "$ADGUARD_BIN" -s stop >/dev/null 2>&1 || true

if [ -f "$ADGUARD_CONF" ] && grep -q "managed-by-setup-vpn-adblock" "$ADGUARD_CONF" 2>/dev/null; then
    warn "AdGuard Home already configured by this script - keeping existing settings."
    ADGUARD_PASS="(unchanged - see earlier run)"
else
    log "Generating AdGuard Home admin credentials and config ..."
    ADGUARD_PASS="$(openssl rand -base64 12)"
    ADGUARD_HASH="$(htpasswd -nbBC 10 "$ADGUARD_USER" "$ADGUARD_PASS" | cut -d: -f2)"

    cat > "$ADGUARD_CONF" <<EOF
# managed-by-setup-vpn-adblock
http:
  address: ${SERVER_WG_IP}:3000
users:
  - name: ${ADGUARD_USER}
    password: ${ADGUARD_HASH}
auth_attempts: 5
block_auth_min: 15
dns:
  bind_hosts:
    - ${SERVER_WG_IP}
    - 127.0.0.1
  port: 53
  upstream_dns:
    - https://dns.quad9.net/dns-query
    - https://dns.cloudflare.com/dns-query
  bootstrap_dns:
    - 9.9.9.9
    - 1.1.1.1
  upstream_mode: load_balance
  enable_dnssec: true
  ratelimit: 0
filtering:
  protection_enabled: true
  filtering_enabled: true
  parental_enabled: false
  safe_search:
    enabled: false
filters:
  - enabled: true
    url: https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt
    name: AdGuard DNS filter
    id: 1
  - enabled: true
    url: https://adguardteam.github.io/HostlistsRegistry/assets/filter_2.txt
    name: AdAway Default Blocklist
    id: 2
  - enabled: true
    url: https://adguardteam.github.io/HostlistsRegistry/assets/filter_11.txt
    name: Peter Lowe's Blocklist
    id: 3
schema_version: 27
EOF
fi

# AdGuard binds to ${SERVER_WG_IP}, which only exists once wg0 is up.
# Make the service start after the VPN interface so the bind always succeeds.
mkdir -p /etc/systemd/system/AdGuardHome.service.d
cat > /etc/systemd/system/AdGuardHome.service.d/override.conf <<EOF
[Unit]
Requires=wg-quick@${WG_IFACE}.service
After=wg-quick@${WG_IFACE}.service
EOF
systemctl daemon-reload

log "Starting AdGuard Home ..."
systemctl enable --now AdGuardHome >/dev/null 2>&1 || "$ADGUARD_BIN" -s start >/dev/null 2>&1 || true
sleep 3

# ----------------------------------------------------------------------------
# First client
# ----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ ! -f "${CLIENT_DIR}/${FIRST_CLIENT}.conf" ]; then
    log "Creating first client '${FIRST_CLIENT}' ..."
    if [ -x "${SCRIPT_DIR}/add-client.sh" ]; then
        bash "${SCRIPT_DIR}/add-client.sh" "$FIRST_CLIENT"
    else
        warn "add-client.sh not found next to this script; skipping client creation."
        warn "Copy add-client.sh to the server and run: bash add-client.sh ${FIRST_CLIENT}"
    fi
fi

# ----------------------------------------------------------------------------
# Health check + summary
# ----------------------------------------------------------------------------
echo
log "Verifying services ..."
WG_OK=no; ADG_OK=no
systemctl is-active --quiet "wg-quick@${WG_IFACE}" && WG_OK=yes
systemctl is-active --quiet AdGuardHome && ADG_OK=yes

echo
echo "============================================================"
echo "  VPN + Ad-blocker setup complete"
echo "============================================================"
echo "  WireGuard service : ${WG_OK}"
echo "  AdGuard Home      : ${ADG_OK}"
echo "  Endpoint          : ${ENDPOINT}:${WG_PORT}/udp"
echo "  Client DNS        : ${SERVER_WG_IP} (AdGuard, ads blocked)"
echo "  Client configs    : ${CLIENT_DIR}/"
echo
echo "  AdGuard admin panel (reachable only over the VPN):"
echo "      http://${SERVER_WG_IP}:3000"
echo "      user: ${ADGUARD_USER}"
echo "      pass: ${ADGUARD_PASS}"
echo
echo "  Add more devices later:  bash add-client.sh <name>"
echo "============================================================"
echo

if [ "$WG_OK" != yes ] || [ "$ADG_OK" != yes ]; then
    warn "One or more services are not active. Check logs:"
    warn "  journalctl -u wg-quick@${WG_IFACE} --no-pager -n 40"
    warn "  journalctl -u AdGuardHome --no-pager -n 40"
fi

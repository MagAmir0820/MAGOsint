#!/usr/bin/env bash
#
# add-client.sh <name>
#
# Adds a new WireGuard client/device to the VPN created by setup-vpn-adblock.sh.
# Generates the client config, applies it live (no downtime), saves the file to
# /root/wireguard-clients/<name>.conf and prints a QR code for mobile apps.
#
#     bash add-client.sh laptop
#
set -euo pipefail

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Please run as root."
PARAMS="/etc/wireguard/params"
[ -f "$PARAMS" ] || die "Missing $PARAMS - run setup-vpn-adblock.sh first."
# shellcheck disable=SC1090
source "$PARAMS"

CLIENT_NAME="${1:-}"
[ -n "$CLIENT_NAME" ] || die "Usage: $0 <client-name>"
echo "$CLIENT_NAME" | grep -qE '^[a-zA-Z0-9_-]+$' || die "Name may contain only letters, digits, '-' and '_'."

CONF="${WG_IFACE}.conf"
CLIENT_FILE="${CLIENT_DIR}/${CLIENT_NAME}.conf"
[ -f "$CLIENT_FILE" ] && die "Client '${CLIENT_NAME}' already exists at ${CLIENT_FILE}."

# Pick the next free address in the /24.
USED_IPS="$(grep -oP "${WG_NET}\.\K[0-9]+" "/etc/wireguard/${CONF}" 2>/dev/null || true)"
NEXT=2
while echo "$USED_IPS" | grep -qx "$NEXT"; do
    NEXT=$((NEXT + 1))
    [ "$NEXT" -le 254 ] || die "No free addresses left in ${WG_NET}.0/24."
done
CLIENT_WG_IP="${WG_NET}.${NEXT}"

log "Generating keys for '${CLIENT_NAME}' (${CLIENT_WG_IP}) ..."
CLIENT_PRIV_KEY="$(wg genkey)"
CLIENT_PUB_KEY="$(echo "$CLIENT_PRIV_KEY" | wg pubkey)"
CLIENT_PSK="$(wg genpsk)"

# Append the peer to the server config.
cat >> "/etc/wireguard/${CONF}" <<EOF

# BEGIN ${CLIENT_NAME}
[Peer]
PublicKey = ${CLIENT_PUB_KEY}
PresharedKey = ${CLIENT_PSK}
AllowedIPs = ${CLIENT_WG_IP}/32
# END ${CLIENT_NAME}
EOF

# Apply live without dropping existing tunnels.
wg syncconf "${WG_IFACE}" <(wg-quick strip "${WG_IFACE}")

# Write the client config (full-tunnel, DNS through AdGuard for ad blocking).
umask 077
mkdir -p "$CLIENT_DIR"
cat > "$CLIENT_FILE" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIV_KEY}
Address = ${CLIENT_WG_IP}/24
DNS = ${SERVER_WG_IP}

[Peer]
PublicKey = ${SERVER_PUB_KEY}
PresharedKey = ${CLIENT_PSK}
Endpoint = ${ENDPOINT}:${WG_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

log "Saved client config: ${CLIENT_FILE}"
echo
echo "Scan this QR with the WireGuard mobile app:"
echo
qrencode -t ansiutf8 < "$CLIENT_FILE"
echo
log "Or import the file above on desktop. All traffic is tunneled and ad-filtered."

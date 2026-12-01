#!/usr/bin/env bash
# One-time setup of the SpiritNet RADIUS node (Ubuntu 22.04/24.04 or Debian 12).
# Creates WireGuard wg0 (10.255.0.1/16) that every MikroTik dials into, and a firewall that only
# exposes WireGuard publicly; RADIUS (1812/1813) is only reachable through the tunnel.
set -euo pipefail
WG_PORT="${WG_PORT:-51820}"

apt-get update -y
apt-get install -y wireguard-tools ufw docker.io docker-compose-v2

install -d -m 700 /etc/wireguard
if [ ! -f /etc/wireguard/server.key ]; then
  umask 077
  wg genkey | tee /etc/wireguard/server.key | wg pubkey > /etc/wireguard/server.pub
fi
cat > /etc/wireguard/wg0.conf <<CONF
[Interface]
Address = 10.255.0.1/16
ListenPort = ${WG_PORT}
PrivateKey = $(cat /etc/wireguard/server.key)
# Peers are managed live by radius-agent from the routers table.
SaveConfig = false
# Routers may only talk to this server, never to each other through it.
PostUp = iptables -I FORWARD 1 -i wg0 -o wg0 -j DROP
PostDown = iptables -D FORWARD -i wg0 -o wg0 -j DROP
CONF
systemctl enable --now wg-quick@wg0

ufw allow OpenSSH
ufw allow "${WG_PORT}"/udp
ufw allow in on wg0 to any port 1812 proto udp
ufw allow in on wg0 to any port 1813 proto udp
ufw route deny in on wg0 out on wg0
ufw --force enable

echo
echo "WireGuard server public key (set as WG_SERVER_PUBLIC_KEY in Supabase secrets):"
cat /etc/wireguard/server.pub
echo "Next: cp .env.example .env && edit it, then: docker compose up -d --build"

#!/usr/bin/env bash
# Makes a server a VPN node's home (lib/vpn_node.dart): wg0, its traffic out of a second address of its own, the mail
# ports shut, nothing of this server's own reachable from the tunnel, and the roots the node hangs each device's speed
# on. Run as root, once, before ghost-vpn.service:
#
#   SUBNET=3 EXIT_IP=203.0.113.9 PORT=51820 bash vpn-setup.sh
#
# EXIT_IP must already be on one of the server's interfaces (Vultr: an additional IPv4, added to netplan), and must not
# be the address the relay answers on: abuse reports and blocklists for what devices do then name that address alone.
# Prints the interface's WireGuard public key (GHOST_VPN_SERVER) at the end. Safe to run again.
set -euo pipefail

: "${SUBNET:?SUBNET, 1 to 250}"
: "${EXIT_IP:?EXIT_IP, the second address}"
PORT="${PORT:-51820}"
NET="10.64.${SUBNET}.0/24"
GW="10.64.${SUBNET}.1"

if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$EXIT_IP"; then
  echo "EXIT_IP $EXIT_IP is not on any interface here: add it first" >&2
  exit 1
fi
OUT_IF="$(ip -4 -o addr show | awk -v ip="$EXIT_IP" '{split($4,a,"/"); if (a[1]==ip) print $2}' | head -1)"

export DEBIAN_FRONTEND=noninteractive
apt-get install -y -q wireguard-tools nftables iproute2 >/dev/null

install -d -m 700 /etc/wireguard
if [ ! -f /etc/wireguard/wg0.key ]; then
  umask 077
  wg genkey > /etc/wireguard/wg0.key
fi
cat > /etc/wireguard/wg0.conf <<CONF
[Interface]
Address = ${GW}/24
ListenPort = ${PORT}
PostUp = wg set %i private-key /etc/wireguard/wg0.key
PostUp = tc qdisc replace dev %i root handle 1: htb default ffff
PostUp = tc qdisc replace dev %i handle ffff: ingress
SaveConfig = false
CONF
chmod 600 /etc/wireguard/wg0.conf

sysctl -q -w net.ipv4.ip_forward=1
echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/90-ghost-vpn.conf

# Its own table, so the server's other rules are left as they are.
cat > /etc/nftables.d-ghost-vpn.nft <<NFT
table inet ghost_vpn
delete table inet ghost_vpn
table inet ghost_vpn {
  chain forward {
    type filter hook forward priority 0; policy accept;
    iifname "wg0" tcp dport { 25, 465, 587 } drop
    iifname "wg0" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16, 127.0.0.0/8 } drop
    iifname "wg0" oifname "wg0" drop
  }
  chain input {
    type filter hook input priority 0; policy accept;
    # From the tunnel, this server itself answers nothing (its relay, its ssh, its node's HTTP).
    iifname "wg0" drop
  }
  chain postrouting {
    type nat hook postrouting priority 100;
    ip saddr ${NET} oifname "${OUT_IF}" snat ip to ${EXIT_IP}
  }
}
NFT
nft -f /etc/nftables.d-ghost-vpn.nft
grep -q nftables.d-ghost-vpn /etc/nftables.conf 2>/dev/null || echo 'include "/etc/nftables.d-ghost-vpn.nft"' >> /etc/nftables.conf
systemctl enable -q nftables

# No IPv6 through the tunnel yet: devices send it all here and it goes nowhere, rather than around the tunnel.
systemctl enable -q --now wg-quick@wg0
systemctl restart wg-quick@wg0

id ghost-vpn >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin ghost-vpn
install -d -o ghost-vpn -g ghost-vpn -m 700 /var/lib/ghost-vpn
install -d -m 755 /etc/ghost-vpn /opt/ghost-vpn

echo "GHOST_VPN_SERVER=$(wg pubkey < /etc/wireguard/wg0.key)"

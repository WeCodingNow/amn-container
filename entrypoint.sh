#!/usr/bin/env bash
# Starts the AmneziaWG tunnel, the reply routing for the SSH entry point, and
#
# The interface is configured directly: amneziawg-go is started with -f and
# handed its config via awg setconf (the userspace UAPI path). awg-quick is
# only used for `strip`, which reduces the config file to the keys the daemon
# accepts.
#
# Config lookup: $AWG_CONFIG_FILE, else the first *.conf under $CONFIG_DIR.
set -euo pipefail

AWG_INTERFACE="${AWG_INTERFACE:-awg0}"
CONFIG_DIR="${CONFIG_DIR:-/etc/amnezia}"
AWG_CONFIG_FILE="${AWG_CONFIG_FILE:-}"
LAN_TABLE="${LAN_TABLE:-200}"
VPN_TABLE="${VPN_TABLE:-51820}"

SSH_ENABLE="${SSH_ENABLE:-auto}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_USER="${SSH_USER:-proxy}"
SSH_AUTHORIZED_KEYS_FILE="${SSH_AUTHORIZED_KEYS_FILE:-}"
SSH_HOST_KEY_DIR="${SSH_HOST_KEY_DIR:-/etc/ssh/keys}"
# Exit when the newest handshake is older than this many seconds; Docker's
# restart policy then brings the container back up fresh. The sshd forwarding
# code holds a socket fd per failed proxied connect, so a dead tunnel drains
# the session's fd budget; restarting resets it.
HANDSHAKE_STALE_EXIT="${HANDSHAKE_STALE_EXIT:-600}"

RUN_CONF="/run/${AWG_INTERFACE}.conf"
DAEMON_LOG="/run/${AWG_INTERFACE}-daemon.log"
RESOLV_BACKUP="/run/resolv.conf.pre-tunnel"
DAEMON_PID=""

log() { echo "[amn-vpn] $*"; }
die() { echo "[amn-vpn] ERROR: $*" >&2; exit 1; }

command -v amneziawg-go >/dev/null || die "amneziawg-go is not installed"
command -v awg-quick    >/dev/null || die "awg-quick is not installed"
[[ -e /dev/net/tun ]] || die "/dev/net/tun is not available; pass --device /dev/net/tun and CAP_NET_ADMIN"

# --- locate and validate the config ------------------------------------------

if [[ -z $AWG_CONFIG_FILE ]]; then
  AWG_CONFIG_FILE=$(find "$CONFIG_DIR" -maxdepth 3 -name '*.conf' -type f | sort | head -n 1)
fi
if [[ -z $AWG_CONFIG_FILE || ! -r $AWG_CONFIG_FILE ]]; then
  die "no readable config; mount an AmneziaWG .conf under $CONFIG_DIR or set AWG_CONFIG_FILE"
fi

grep -q '^\[Interface\]' "$AWG_CONFIG_FILE" || die "missing [Interface] section in $AWG_CONFIG_FILE"
grep -qi '^PrivateKey'    "$AWG_CONFIG_FILE" || die "missing PrivateKey in $AWG_CONFIG_FILE"
grep -q '^\[Peer\]'       "$AWG_CONFIG_FILE" || die "missing [Peer] section in $AWG_CONFIG_FILE"
grep -qi '^PublicKey'     "$AWG_CONFIG_FILE" || die "missing peer PublicKey in $AWG_CONFIG_FILE"
grep -qi '^Endpoint'      "$AWG_CONFIG_FILE" || die "missing peer Endpoint in $AWG_CONFIG_FILE"

# --- parse the values the bring-up needs ---------------------------------------
# Optional keys are read with sed so a missing key cannot fail the pipeline.

mapfile -t ADDRESSES < <(sed -nE 's/^[Aa]ddress[[:space:]]*=[[:space:]]*//p' "$AWG_CONFIG_FILE" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
[[ ${#ADDRESSES[@]} -gt 0 ]] || die "no Address in $AWG_CONFIG_FILE"

MTU=$(sed -nE 's/^[Mm][Tt][Uu][[:space:]]*=[[:space:]]*([^[:space:]]*)[[:space:]]*$/\1/p' "$AWG_CONFIG_FILE" | head -n 1)
MTU=${MTU:-1420}

mapfile -t DNS_SERVERS < <(sed -nE 's/^[Dd][Nn][Ss][[:space:]]*=[[:space:]]*//p' "$AWG_CONFIG_FILE" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

mapfile -t ALLOWED < <(sed -nE 's/^[Aa]llowed[Ii][Pp]s[[:space:]]*=[[:space:]]*//p' "$AWG_CONFIG_FILE" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
[[ ${#ALLOWED[@]} -gt 0 ]] || die "no AllowedIPs in $AWG_CONFIG_FILE"

FULL_TUNNEL_V4=0
FULL_TUNNEL_V6=0
for cidr in "${ALLOWED[@]}"; do
  case $cidr in
    0.0.0.0/0) FULL_TUNNEL_V4=1 ;;
    '::/0')    FULL_TUNNEL_V6=1 ;;
  esac
done

# --- resolve the endpoint (before the tunnel changes /etc/resolv.conf) --------

ENDPOINT=$(sed -nE 's/^[Ee]ndpoint[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' "$AWG_CONFIG_FILE" | head -n 1)
if [[ -z $ENDPOINT ]]; then
  die "empty Endpoint"
fi
if [[ $ENDPOINT == *:* ]]; then
  ENDPOINT_PORT=${ENDPOINT##*:}
  ENDPOINT_HOST=${ENDPOINT%:*}
else
  ENDPOINT_PORT=51820
  ENDPOINT_HOST=$ENDPOINT
fi
ENDPOINT_HOST=${ENDPOINT_HOST#\[}
ENDPOINT_HOST=${ENDPOINT_HOST%\]}

mapfile -t ENDPOINT_CANDIDATES < <(getent hosts "$ENDPOINT_HOST" 2>/dev/null | awk '{print $1}' | sort -u)
ENDPOINT_IP=""
if [[ ${#ENDPOINT_CANDIDATES[@]} -gt 0 ]]; then
  for candidate in "${ENDPOINT_CANDIDATES[@]}"; do
    if [[ $candidate != *:* ]]; then ENDPOINT_IP=$candidate; break; fi
  done
  if [[ -z $ENDPOINT_IP ]]; then
    ENDPOINT_IP=${ENDPOINT_CANDIDATES[0]}
  fi
fi
if [[ -z $ENDPOINT_IP ]]; then
  die "cannot resolve endpoint host '$ENDPOINT_HOST'"
fi
log "endpoint: $ENDPOINT_HOST:$ENDPOINT_PORT ($ENDPOINT_IP)"

# --- snapshot the uplink -------------------------------------------------------

LAN_IF=$(ip -4 route show default | awk 'NR==1{print $5}')
LAN_GW=$(ip -4 route show default | awk 'NR==1{print $3}')
if [[ -z $LAN_IF || -z $LAN_GW ]]; then
  die "cannot determine the existing default route"
fi
LAN_IP=$(ip -4 -o addr show dev "$LAN_IF" scope global | awk 'NR==1{split($4,a,"/");print a[1]}')
if [[ -z $LAN_IP ]]; then
  die "no global IPv4 address on $LAN_IF"
fi
log "uplink: $LAN_IF (address $LAN_IP, gateway $LAN_GW)"

# Replies to connections accepted on the uplink (the SSH session) must go back
# over the uplink; everything else is pulled into the tunnel by the rules
# below. This table holds the pre-tunnel default route for those replies.
while ip rule del priority 100 2>/dev/null; do :; done
ip route replace default via "$LAN_GW" dev "$LAN_IF" table "$LAN_TABLE"
ip rule add priority 100 from "$LAN_IP" table "$LAN_TABLE"

cleanup() {
  log "shutting down"
  if [[ -n $DAEMON_PID ]] && kill "$DAEMON_PID" 2>/dev/null; then
    sleep 1
    kill -9 "$DAEMON_PID" 2>/dev/null || true
  fi
  ip link del dev "$AWG_INTERFACE" 2>/dev/null || true
  while ip rule del priority 100 2>/dev/null; do :; done
  ip rule del not fwmark "$VPN_TABLE" table "$VPN_TABLE" 2>/dev/null || true
  ip rule del table main suppress_prefixlength 0 2>/dev/null || true
  if [[ -f $RESOLV_BACKUP ]]; then
    cat "$RESOLV_BACKUP" > /etc/resolv.conf 2>/dev/null || true
  fi
  exit 0
}
trap 'cleanup' TERM INT

# --- tunnel up -----------------------------------------------------------------

install -m 600 "$AWG_CONFIG_FILE" "$RUN_CONF"
log "starting userspace daemon for $AWG_INTERFACE"
amneziawg-go "$AWG_INTERFACE" >"$DAEMON_LOG" 2>&1
DAEMON_PID=$(pgrep -x amneziawg-go | head -n 1 || true)
for _ in $(seq 1 50); do
  awg show "$AWG_INTERFACE" >/dev/null 2>&1 && break
  sleep 0.2
done
awg show "$AWG_INTERFACE" >/dev/null 2>&1 || die "daemon did not create $AWG_INTERFACE"

log "applying config via awg setconf"
expected_peers=$(grep -c '^\[Peer\]' "$AWG_CONFIG_FILE")
peers_ok() {
  local n
  n=$(awg show "$AWG_INTERFACE" peers 2>/dev/null | grep -c . || true)
  [[ $n -ge $expected_peers ]]
}
STRIPPED_CONF="/run/${AWG_INTERFACE}-stripped.conf"
awg-quick strip "$RUN_CONF" > "$STRIPPED_CONF"
apply_config() {
  awg setconf "$AWG_INTERFACE" "$STRIPPED_CONF"
}
# Bring-up is only considered complete once every [Peer] section of the config
# is visible in the running interface; if it is not, the application is
# retried before failing the container.
sleep 1
apply_config
for _ in $(seq 1 20); do
  peers_ok && break
  sleep 1
  apply_config
done
if ! peers_ok; then
  die "peers from the config did not land after retries; the config was not applied"
fi

for addr in "${ADDRESSES[@]}"; do
  if [[ $addr == *:* ]]; then
    ip -6 address add "$addr" dev "$AWG_INTERFACE"
  else
    ip -4 address add "$addr" dev "$AWG_INTERFACE"
  fi
done
ip link set mtu "$MTU" up dev "$AWG_INTERFACE"

# --- DNS -----------------------------------------------------------------------

if [[ ${#DNS_SERVERS[@]} -gt 0 ]]; then
  if [[ ! -f $RESOLV_BACKUP ]]; then
    cp /etc/resolv.conf "$RESOLV_BACKUP" 2>/dev/null || true
  fi
  {
    for ns in "${DNS_SERVERS[@]}"; do printf 'nameserver %s\n' "$ns"; done
  } > /etc/resolv.conf
  log "DNS via tunnel: ${DNS_SERVERS[*]}"
fi

# --- routing -------------------------------------------------------------------

if [[ $FULL_TUNNEL_V4 == 1 ]]; then
  src_valid_mark=$(cat /proc/sys/net/ipv4/conf/all/src_valid_mark 2>/dev/null || echo 0)
  if [[ $src_valid_mark != 1 ]]; then
    log "WARNING: net.ipv4.conf.all.src_valid_mark is '$src_valid_mark'; full-tunnel traffic may be lost to reverse-path filtering."
    log "WARNING: run the container with --sysctl net.ipv4.conf.all.src_valid_mark=1"
  fi
  # The daemon's own UDP carries this fwmark, so the two rules below do not
  # pull its endpoint traffic into the tunnel; everything else goes to table
  # $VPN_TABLE, whose only route is the tunnel. The CONNMARK pair keeps
  # inbound endpoint traffic out of that table as well, so handshake replies
  # are delivered locally instead of being forwarded into the tunnel.
  awg set "$AWG_INTERFACE" fwmark "$VPN_TABLE"
  ip -4 rule add not fwmark "$VPN_TABLE" table "$VPN_TABLE"
  ip -4 rule add table main suppress_prefixlength 0
  ip -4 route add 0.0.0.0/0 dev "$AWG_INTERFACE" table "$VPN_TABLE"
  iptables -w -t mangle -A POSTROUTING -m mark --mark "$VPN_TABLE" -p udp -j CONNMARK --save-mark
  iptables -w -t mangle -A PREROUTING  -p udp -j CONNMARK --restore-mark
else
  for cidr in "${ALLOWED[@]}"; do
    if [[ $cidr == *:* || $cidr == '::/0' ]]; then continue; fi
    ip -4 route add "$cidr" dev "$AWG_INTERFACE" 2>/dev/null || true
  done
fi
if [[ $FULL_TUNNEL_V6 == 1 ]] && ip -6 addr show dev "$AWG_INTERFACE" 2>/dev/null | grep -q inet6; then
  awg set "$AWG_INTERFACE" fwmark "$VPN_TABLE"
  ip -6 rule add not fwmark "$VPN_TABLE" table "$VPN_TABLE"
  ip -6 rule add table main suppress_prefixlength 0
  ip -6 route add ::/0 dev "$AWG_INTERFACE" table "$VPN_TABLE"
fi

log "tunnel is up:"
awg show "$AWG_INTERFACE"

# --- sshd ----------------------------------------------------------------------

if [[ -z $SSH_AUTHORIZED_KEYS_FILE ]]; then
  for candidate in "$CONFIG_DIR/ssh/authorized_keys" "$CONFIG_DIR/authorized_keys"; do
    if [[ -r $candidate ]]; then SSH_AUTHORIZED_KEYS_FILE=$candidate; break; fi
  done
fi

case "${SSH_ENABLE,,}" in
  auto)
    if [[ -n $SSH_AUTHORIZED_KEYS_FILE ]]; then SSH_ON=1; else SSH_ON=0; fi
    ;;
  1|true|yes|on)
    if [[ -z $SSH_AUTHORIZED_KEYS_FILE ]]; then
      die "SSH_ENABLE=$SSH_ENABLE but no authorized_keys file found under $CONFIG_DIR"
    fi
    SSH_ON=1
    ;;
  *)
    SSH_ON=0
    ;;
esac

SSHD_PIDFILE=/run/sshd-amn.pid
if [[ $SSH_ON == 1 ]]; then
  log "starting sshd on port $SSH_PORT (user $SSH_USER, public key auth only)"
  if ! id "$SSH_USER" >/dev/null 2>&1; then
    adduser -D -s /bin/sh "$SSH_USER"
    # adduser -D leaves the shadow field at "!" (locked), and sshd refuses
    # pubkey login for locked accounts. "*" keeps password login impossible
    # without locking the account.
    sed -i "s|^\\(${SSH_USER}\\):!:|\\1:*:|" /etc/shadow
    if grep -q "^${SSH_USER}:!:" /etc/shadow; then
      passwd -u "$SSH_USER" >/dev/null 2>&1 || true
    fi
  fi
  install -d -m 700 -o "$SSH_USER" -g "$SSH_USER" "/home/$SSH_USER/.ssh"
  install -m 600 -o "$SSH_USER" -g "$SSH_USER" "$SSH_AUTHORIZED_KEYS_FILE" \
    "/home/$SSH_USER/.ssh/authorized_keys"

  install -d -m 700 "$SSH_HOST_KEY_DIR"
  for key_type in ed25519 rsa; do
    key="$SSH_HOST_KEY_DIR/ssh_host_${key_type}_key"
    if [[ ! -f $key ]]; then
      ssh-keygen -q -t "$key_type" -N '' -f "$key"
    fi
  done

  cat > /run/sshd-amn.conf <<EOF
Port $SSH_PORT
ListenAddress 0.0.0.0
PidFile $SSHD_PIDFILE
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
AllowTcpForwarding yes
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
GatewayPorts no
UseDNS no
LogLevel INFO
HostKey $SSH_HOST_KEY_DIR/ssh_host_ed25519_key
HostKey $SSH_HOST_KEY_DIR/ssh_host_rsa_key
EOF
  SSHD_BIN=$(command -v sshd)
  "$SSHD_BIN" -t -f /run/sshd-amn.conf
  "$SSHD_BIN" -f /run/sshd-amn.conf -E /run/sshd-amn.log
  log "ready: ssh -D 1080 -N -p $SSH_PORT $SSH_USER@<host> ; point clients at socks5h://127.0.0.1:1080"
fi

# --- supervise -------------------------------------------------------------------

handshake_base=$(date +%s)
while :; do
  sleep 5 & wait $!
  # When the userspace daemon dies the TUN device closes and the link
  # disappears with it.
  if ! ip link show dev "$AWG_INTERFACE" >/dev/null 2>&1; then
    log "interface $AWG_INTERFACE vanished; exiting"
    exit 1
  fi
  if [[ -n $DAEMON_PID ]] && ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    log "amneziawg-go daemon died; exiting"
    exit 1
  fi
  last_hs=$(awg show "$AWG_INTERFACE" latest-handshakes 2>/dev/null \
    | awk '{if ($2 > m) m = $2} END {print m}')
  # A peer that has never handshook is judged from bring-up time, so a
  # tunnel that never came alive still trips the threshold.
  case $last_hs in ''|0) last_hs=$handshake_base ;; esac
  if (( $(date +%s) - last_hs > HANDSHAKE_STALE_EXIT )); then
    log "no handshake in the last ${HANDSHAKE_STALE_EXIT}s; exiting for a clean restart"
    exit 1
  fi
done

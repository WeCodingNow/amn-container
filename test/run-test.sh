#!/usr/bin/env bash
# Offline end-to-end test, no VPN server needed. The container runs with a
# throwaway config whose endpoint is a dead reserved IP, so a correct run
# means: interface up, policy routing in place, firewall on, sshd reachable,
# DNS rewritten, and SOCKS-forwarded traffic dying in the dead tunnel instead
# of leaking out via the uplink.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE=amn-vpn:test
CTR=amn-vpn-test
PORT=2223
SOCKS_PORT=11080
WORK=$(mktemp -d)
cleanup() {
  docker rm -f "$CTR" >/dev/null 2>&1 || true
  if [[ -f $WORK/sshctl ]]; then
    ssh -S "$WORK/sshctl" -O exit -p "$PORT" proxy@127.0.0.1 >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  docker logs "$CTR" 2>&1 | tail -40 >&2 || true
  exit 1
}
ok() { echo "ok  - $*"; }

echo "== building $IMAGE"
docker build -t "$IMAGE" .

echo "== generating throwaway identities"
PRIV=$(docker run --rm --entrypoint sh "$IMAGE" -c 'umask 077; awg genkey')
PEER_PUB=$(docker run --rm --entrypoint sh "$IMAGE" -c 'umask 077; awg genkey' | docker run --rm -i --entrypoint sh "$IMAGE" -c 'awg pubkey')
SSH_PRIV="$WORK/id_ed25519"
ssh-keygen -q -t ed25519 -N '' -f "$SSH_PRIV"

cat > "$WORK/awg0.conf" <<EOF
[Interface]
PrivateKey = $PRIV
Address = 10.64.0.2/32
DNS = 192.0.2.10
MTU = 1280
Jc = 4
Jmin = 40
Jmax = 70
S1 = 116
S2 = 127
H1 = 63145975
H2 = 2074383
H3 = 908547946
H4 = 78956306

[Peer]
PublicKey = $PEER_PUB
AllowedIPs = 0.0.0.0/0
Endpoint = 192.0.2.1:51820
PersistentKeepalive = 25
EOF
cp "$SSH_PRIV.pub" "$WORK/authorized_keys"

echo "== starting $CTR"
docker run -d --name "$CTR" \
  --cap-add NET_ADMIN --cap-add NET_RAW \
  --device /dev/net/tun \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  -p "127.0.0.1:$PORT:2222" \
  -v "$WORK:/etc/amnezia:ro" \
  "$IMAGE" >/dev/null

for i in $(seq 1 30); do
  docker exec "$CTR" ip link show awg0 >/dev/null 2>&1 && break
  if [[ $i == 30 ]]; then fail "interface awg0 never came up"; fi
  sleep 1
done
ok "interface awg0 exists"

# The entrypoint settles the fresh interface and verifies/retries the config
# application itself; wait for that to finish before asserting the peer.
GOT_PEER=""
for i in $(seq 1 30); do
  GOT_PEER=$(docker exec "$CTR" awg show awg0 peers 2>/dev/null | head -n 1)
  [[ $GOT_PEER == "$PEER_PUB" ]] && break
  if [[ $i == 30 ]]; then
    fail "peer key mismatch: got [$GOT_PEER] want [$PEER_PUB]"
  fi
  sleep 1
done
ok "peer configured with the exact key from the config"

docker exec "$CTR" ip rule show | grep -q 'lookup 200' || fail "reply-routing ip rule missing"
docker exec "$CTR" ip route show table 200 | grep -q '^default' || fail "table 200 default route missing"
ok "reply routing (table 200 + priority-100 rule) installed"

docker exec "$CTR" ip route show table 51820 | grep -q 'dev awg0' || fail "full-tunnel table 51820 route missing"
docker exec "$CTR" awg show awg0 | grep -qi 'fwmark' || fail "fwmark not set on interface"
ok "full-tunnel routing (fwmark table) installed"

docker exec "$CTR" cat /etc/resolv.conf | grep -q '192.0.2.10' || fail "DNS from config not applied to /etc/resolv.conf"
ok "resolv.conf uses tunnel DNS"

SSHD_UP=0
for i in $(seq 1 20); do
  if docker exec "$CTR" ss -tln 2>/dev/null | grep -q ':2222'; then SSHD_UP=1; break; fi
  sleep 1
done
[[ $SSHD_UP == 1 ]] || fail "sshd not listening on 2222"
ok "sshd listening"

echo "== ssh session (proves replies route back over the uplink)"
SSH_OPTS=(-i "$SSH_PRIV" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
SSH_OUT=""
for i in $(seq 1 15); do
  SSH_OUT=$(ssh "${SSH_OPTS[@]}" proxy@127.0.0.1 'echo SSH_OK' 2>&1 || true)
  grep -q SSH_OK <<<"$SSH_OUT" && break
  if [[ $i == 15 ]]; then fail "ssh session failed: $SSH_OUT"; fi
  sleep 1
done
ok "ssh works with key auth"

echo "== socks5 via ssh -D"
ssh "${SSH_OPTS[@]}" -f -N -D "127.0.0.1:$SOCKS_PORT" -S "$WORK/sshctl" proxy@127.0.0.1 2>/dev/null \
  || fail "ssh -D tunnel did not start"
# Sanity: the host itself has internet, so the failure below is the tunnel
# eating the traffic, not the machine being offline.
curl -sS --max-time 10 -o /dev/null http://example.com || fail "host has no internet; test result meaningless"
if curl -sS --max-time 8 -o /dev/null --socks5-hostname "127.0.0.1:$SOCKS_PORT" http://example.com 2>/dev/null; then
  fail "SOCKS traffic reached the internet despite a dead tunnel — it left via the uplink instead of the tunnel"
fi
ok "SOCKS-forwarded traffic follows the tunnel (dead endpoint → nothing gets out)"

echo "== healthcheck reports the dead tunnel unhealthy (expected: no handshake)"
docker exec "$CTR" /usr/local/bin/healthcheck.sh && fail "healthcheck passed without a handshake"
ok "healthcheck fails without a handshake"

echo
echo "ALL CHECKS PASSED"

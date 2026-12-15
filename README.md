# amn-vpn

AmneziaWG client container. It reads an AmneziaWG `.conf` from a read-only
mount, brings the tunnel up on the image's own version-matched userspace
daemon, and — when an `authorized_keys` file is present — serves SSH as a
`ssh -D` SOCKS5 entry point. Built from pinned upstream sources:
[amneziawg-go] and [amneziawg-tools].

[amneziawg-go]: https://github.com/amnezia-vpn/amneziawg-go
[amneziawg-tools]: https://github.com/amnezia-vpn/amneziawg-tools

## Quick start

```sh
cp config/awg0.conf.example config/<name>.conf     # paste your Amnezia export
cp config/ssh/authorized_keys.example config/ssh/authorized_keys
                                                   # add your public key(s)
# add a compose service for the new config (see Instances), then:
just up                                            # build + start all instances
ssh -D 1080 -N -p 2222 proxy@127.0.0.1             # SOCKS5 on localhost:1080 (vpn-lith)
```

Point Firefox or Telegram at `socks5h://127.0.0.1:1080` — the `socks5h`
scheme matters: it sends DNS through the proxy too, so hostname resolution
also uses the tunnel.

## Layout

| Path | Purpose |
| --- | --- |
| `config/*.conf` | AmneziaWG configs, mounted read-only at `/etc/amnezia`; each instance selects one via `AWG_CONFIG_FILE` |
| `config/ssh/authorized_keys` | its presence starts sshd; keys allowed to connect, shared by every instance |
| `ssh-host-keys-<name>` volumes | per-instance sshd host keys, so clients see a stable identity across restarts |

`config/` is gitignored and excluded from the build context; nothing in it
ever leaves the machine or enters the image.

## Instances

`docker-compose.yml` holds one service per config. `x-vpn-base` carries what
every instance shares — capabilities, `/dev/net/tun`, the sysctls, the fd
ulimit — and each service pulls it in with `<<: *vpn-base` and sets the bits
that differ: `container_name`, `AWG_CONFIG_FILE`, the host side of the SSH
port mapping, and its own host-key volume. Instances run in separate network
namespaces, so the interface name and routing tables are identical in every
container. The `just` recipes take the instance name (`just status neth`)
and default to `lith`.

## Environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `SSH_ENABLE` | `auto` | `auto`: sshd starts iff an `authorized_keys` file is mounted; `1`/`0` force. |
| `SSH_PORT` | `2222` | sshd listen port; keep the compose `ports:` mapping in sync. |
| `SSH_USER` | `proxy` | unprivileged user the sshd session runs as. |
| `SSH_AUTHORIZED_KEYS_FILE` | — | alternate path for the authorized_keys file. |
| `SSH_HOST_KEY_DIR` | `/etc/ssh/keys` | where host keys are generated and kept. |
| `AWG_CONFIG_FILE` | — | explicit config path; default is the first `*.conf` under `CONFIG_DIR`. |
| `AWG_INTERFACE` | `awg0` | tunnel interface name. |
| `LAN_TABLE` | `200` | routing table holding the pre-tunnel default route (see below). |
| `VPN_TABLE` | `51820` | routing table + fwmark for the full-tunnel rules (see below). |
| `HANDSHAKE_MAX_AGE` | `180` | seconds since the last handshake before the container reports unhealthy. |

## Network behavior

- The tunnel runs on `amneziawg-go` (userspace), configured with
  `awg setconf`. The host's `amneziawg` kernel module, if loaded, is bypassed:
  a kernel module of a different protocol vintage than the tools can accept a
  config while dropping the peers, so the image always uses its own
  version-matched daemon (amneziawg-go and amneziawg-tools are pinned to the
  same `v3.1.20260812` release), and the entrypoint refuses to continue if
  the peers from the config did not land.
- Full-tunnel `AllowedIPs = 0.0.0.0/0` is routed the wg-quick way: the
  daemon's UDP carries an fwmark equal to `VPN_TABLE`, and the two `ip rule`
  entries send everything unmarked to `VPN_TABLE`, whose only route is the
  tunnel. The daemon's own traffic and (via CONNMARK) the endpoint's replies
  fall through to the main table and reach the endpoint over the uplink. For
  a split-tunnel config, plain routes for each `AllowedIPs` range are added
  instead, and traffic outside those ranges stays on the uplink.
- Replies to connections accepted on the uplink — the SSH session — are
  pinned to the pre-tunnel default route by an `ip rule` on the container's
  uplink address (`table $LAN_TABLE`, priority 100). Without it, the tunnel's
  default route would swallow the SSH replies and the session would hang.
- DNS: the config's `DNS =` list replaces `/etc/resolv.conf` (the original is
  restored on shutdown), so name resolution inside the container — and inside
  `ssh -D` with `socks5h` — uses the tunnel.
- There is no packet filter here: whether traffic uses the tunnel is decided
  by routes alone. IPv6 stays off in the namespace via the compose sysctl.
  The healthcheck requires a handshake within `HANDSHAKE_MAX_AGE` seconds;
  keep `PersistentKeepalive = 25` in the config so an idle tunnel stays
  fresh.

## Running another container on the tunnel

```yaml
  myapp:
    image: myapp
    network_mode: "service:vpn-lith"
    depends_on: [vpn-lith]
```

The joined container shares the VPN container's network namespace, so its
traffic follows the same routes.

## Checking it works

- `just status [instance]` — `awg show`; the `latest handshake` line should advance.
- `docker exec amn-vpn-lith curl -s https://am.i.mullvad.net/ip` — the exit IP,
  fetched through the tunnel.
- `docker inspect -f '{{.State.Health.Status}}' amn-vpn-lith`
- `just test` — offline end-to-end run against a dead endpoint: asserts
  interface setup, the peer key, reply routing, full-tunnel routes, sshd
  reachability, DNS rewrite, and that SOCKS-forwarded traffic follows the
  tunnel (with a dead endpoint nothing gets out). A live handshake test
  needs your real server.

## Troubleshooting

- Unhealthy but traffic flows: the config lacks `PersistentKeepalive`, so the
  handshake ages out; add it or raise `HANDSHAKE_MAX_AGE`.
- `REMOTE HOST IDENTIFICATION HAS CHANGED`: the instance's
  `ssh-host-keys-<name>` volume was recreated; `ssh-keygen -R '[127.0.0.1]:2222'`
  and reconnect.
- Port `2222` already in use: change `SSH_PORT` and that instance's `ports:`
  mapping together.
- `Failed to create interface`: `/dev/net/tun` missing in the container or
  the `tun` module not loaded on the host (`lsmod | grep tun`).
- Container logs: `just logs`; the daemon log is at
  `/run/awg0-daemon.log` and the sshd log at `/run/sshd-amn.log` inside the
  container.

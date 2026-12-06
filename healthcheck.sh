#!/bin/sh
# Healthy while the tunnel reports a handshake within $HANDSHAKE_MAX_AGE
# seconds. Keep PersistentKeepalive set in the config so an idle tunnel still
# refreshes the handshake.
iface="${AWG_INTERFACE:-awg0}"
max_age="${HANDSHAKE_MAX_AGE:-180}"
last="$(awg show "$iface" latest-handshakes 2>/dev/null | awk '{if ($2 > m) m = $2} END {print m}')"
case "$last" in ''|0) exit 1 ;; esac
now="$(date +%s)"
[ $((now - last)) -lt "$max_age" ] || exit 1

#!/usr/bin/env bash
set -euo pipefail

# 1. UniVPNCS process must be running
pgrep -x UniVPNCS >/dev/null 2>&1 || exit 1

# 2. Virtual VPN interface must exist and have an IPv4 address
ip -4 -o addr show | grep -qE ' (cnem_vnic[0-9]*|ipsec_vnic[0-9]*|tun[0-9]+) ' || exit 1

# 3. Enabled proxies must be alive and actively listening
if [ "${ENABLE_SOCKS5:-1}" = "1" ]; then
    pgrep -x microsocks >/dev/null 2>&1 || exit 1
    ss -tln | grep -qE ":${SOCKS5_PORT:-1080}\b" || exit 1
fi

if [ "${ENABLE_HTTP:-1}" = "1" ]; then
    pgrep -x tinyproxy >/dev/null 2>&1 || exit 1
    ss -tln | grep -qE ":${HTTP_PORT:-8888}\b" || exit 1
fi

exit 0

#!/usr/bin/env bash
set -euo pipefail

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [entrypoint] $*"
}

SOCKS5_PID=""
HTTP_PID=""
VPN_PID=""
STOPPING=0

cleanup_vpn_state() {
    pkill -9 -x UniVPNCS >/dev/null 2>&1 || true
    rm -f /var/run/univpncs.lock
}

shutdown() {
    if [ "$STOPPING" -eq 1 ]; then
        return
    fi
    STOPPING=1
    log "Shutting down services..."

    if [ -n "$VPN_PID" ] && kill -0 "$VPN_PID" 2>/dev/null; then
        kill -TERM "$VPN_PID" 2>/dev/null || true
        wait "$VPN_PID" 2>/dev/null || true
    fi
    cleanup_vpn_state

    if [ -n "$SOCKS5_PID" ] && kill -0 "$SOCKS5_PID" 2>/dev/null; then
        kill -TERM "$SOCKS5_PID" 2>/dev/null || true
    fi
    if [ -n "$HTTP_PID" ] && kill -0 "$HTTP_PID" 2>/dev/null; then
        kill -TERM "$HTTP_PID" 2>/dev/null || true
    fi
    exit 0
}

trap shutdown SIGTERM SIGINT

# 1. Verify TUN device availability
if [ ! -c /dev/net/tun ]; then
    log "ERROR: /dev/net/tun not found. Run container with '--device /dev/net/tun --cap-add NET_ADMIN'."
    exit 1
fi

# 1.5 Configure Policy-Based Routing (PBR) so inbound proxy replies always exit via the container's
# primary interface even if the VPN pushes overlapping LAN routes (e.g. 192.168.1.0/24 or 0.0.0.0/0)
setup_pbr() {
    local eth_if eth_ip eth_gw eth_net
    eth_if=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
    eth_gw=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')
    [ -n "$eth_if" ] && [ -n "$eth_gw" ] || return 0

    eth_ip=$(ip -4 -o addr show dev "$eth_if" | awk '{print $4}' | cut -d/ -f1 | head -n 1)
    eth_net=$(ip -4 route show dev "$eth_if" proto kernel scope link | awk '{print $1}' | head -n 1)
    [ -n "$eth_ip" ] || return 0

    if [ -n "$eth_net" ]; then
        ip route replace "$eth_net" dev "$eth_if" scope link src "$eth_ip" table 100
    fi
    ip route replace default via "$eth_gw" dev "$eth_if" table 100
    ip rule del from "${eth_ip}/32" lookup 100 2>/dev/null || true
    ip rule add from "${eth_ip}/32" lookup 100 priority 100
    # Disable strict reverse-path filtering so LAN SYN packets aren't dropped when VPN pushes overlapping subnets
    for rp in /proc/sys/net/ipv4/conf/all/rp_filter "/proc/sys/net/ipv4/conf/${eth_if}/rp_filter"; do
        [ -w "$rp" ] && echo 0 > "$rp" 2>/dev/null || true
    done
    log "Configured PBR: from ${eth_ip}/32 -> table 100 (via ${eth_gw} dev ${eth_if})"
}
setup_pbr

# 2. Clean stale locks/processes from any prior crash
cleanup_vpn_state

# 3. Ensure user config directory exists
mkdir -p /root/UniVPN/config /root/UniVPN/log

# 4. Start SOCKS5 proxy (microsocks)
if [ "${ENABLE_SOCKS5:-1}" = "1" ]; then
    SOCKS5_PORT="${SOCKS5_PORT:-1080}"
    if [ -n "${PROXY_USER:-}" ] && [ -n "${PROXY_PASS:-}" ]; then
        log "Starting microsocks (SOCKS5 with auth) on 0.0.0.0:${SOCKS5_PORT}"
        microsocks -i 0.0.0.0 -p "$SOCKS5_PORT" -u "$PROXY_USER" -P "$PROXY_PASS" &
    else
        log "Starting microsocks (SOCKS5) on 0.0.0.0:${SOCKS5_PORT}"
        microsocks -i 0.0.0.0 -p "$SOCKS5_PORT" &
    fi
    SOCKS5_PID=$!
fi

# 5. Start HTTP/HTTPS CONNECT proxy (tinyproxy)
if [ "${ENABLE_HTTP:-1}" = "1" ]; then
    HTTP_PORT="${HTTP_PORT:-8888}"
    cat > /tmp/tinyproxy.conf <<EOF
User nobody
Group nogroup
Port ${HTTP_PORT}
Listen 0.0.0.0
Timeout 600
LogLevel Notice
MaxClients 100
DisableViaHeader Yes
EOF
    if [ -n "${PROXY_USER:-}" ] && [ -n "${PROXY_PASS:-}" ]; then
        echo "BasicAuth ${PROXY_USER} ${PROXY_PASS}" >> /tmp/tinyproxy.conf
        log "Starting tinyproxy (HTTP/HTTPS with BasicAuth) on 0.0.0.0:${HTTP_PORT}"
    else
        log "Starting tinyproxy (HTTP/HTTPS) on 0.0.0.0:${HTTP_PORT}"
    fi
    tinyproxy -d -c /tmp/tinyproxy.conf &
    HTTP_PID=$!
fi

# 6. Interactive CLI mode (attach directly to UniVPNCS menu)
if [ "${VPN_INTERACTIVE:-0}" = "1" ]; then
    log "Starting UniVPNCS in interactive mode..."
    exec /usr/local/UniVPN/serviceclient/UniVPNCS
fi

# 7. Automated CLI mode with optional auto-reconnect
if [ -z "${VPN_SERVER:-}" ] && [ -z "$(ls -A /root/UniVPN/config 2>/dev/null)" ]; then
    log "ERROR: Neither VPN_SERVER is set nor any saved profile exists in /root/UniVPN/config."
    log "Set VPN_SERVER/VPN_USER/VPN_PASS in .env, or run with VPN_INTERACTIVE=1."
    exit 1
fi

RECONNECT_DELAY="${RECONNECT_DELAY:-5}"
AUTO_RECONNECT="${AUTO_RECONNECT:-1}"

while true; do
    cleanup_vpn_state

    # If VPN_SERVER is provided via env, reset profile dir so env changes always apply cleanly
    if [ -n "${VPN_SERVER:-}" ]; then
        rm -rf /root/UniVPN/config/* /root/UniVPN/sysconfig.ini
    fi

    log "Starting UniVPNCS via expect driver..."
    /usr/local/bin/connect.exp &
    VPN_PID=$!

    set +e
    wait "$VPN_PID"
    RC=$?
    set -e
    VPN_PID=""

    if [ "$STOPPING" -eq 1 ]; then
        break
    fi

    if [ "$RC" -eq 3 ]; then
        log "Fatal authentication/policy error (code 3); stopping auto-reconnect to prevent account lockout."
        exit 3
    fi

    if [ "$AUTO_RECONNECT" != "1" ]; then
        log "UniVPNCS exited with code ${RC} and AUTO_RECONNECT=0; stopping."
        exit "$RC"
    fi

    log "UniVPNCS exited (code ${RC}). Reconnecting in ${RECONNECT_DELAY}s..."
    sleep "$RECONNECT_DELAY"
done

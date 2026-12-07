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

    if [ "$AUTO_RECONNECT" != "1" ]; then
        log "UniVPNCS exited with code ${RC} and AUTO_RECONNECT=0; stopping."
        exit "$RC"
    fi

    log "UniVPNCS exited (code ${RC}). Reconnecting in ${RECONNECT_DELAY}s..."
    sleep "$RECONNECT_DELAY"
done

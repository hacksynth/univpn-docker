# Stage 1: Extract only the CLI components from the official UniVPN installer archive
FROM debian:bookworm-slim AS extractor

ARG UNIVPN_URL=https://download.leagsoft.com/download/UniVPN/linux/univpn-linux-64-10781.21.0.0831.zip

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
# Optionally reuse a local univpn-linux-*.zip if present in the build context;
# Dockerfile is included only so COPY succeeds even when no local zip exists.
COPY Dockerfile univpn-linux-*.zip /build/context/

RUN set -eux; \
    LOCAL_ZIP=$(ls /build/context/univpn-linux-*.zip 2>/dev/null | head -n 1 || true); \
    if [ -n "$LOCAL_ZIP" ]; then \
        cp "$LOCAL_ZIP" /build/univpn.zip; \
    else \
        curl -fSL -o /build/univpn.zip "${UNIVPN_URL}"; \
    fi; \
    unzip -q /build/univpn.zip -d /build/unpacked; \
    RUN_FILE=$(ls /build/unpacked/univpn-linux-*.run | head -n 1); \
    PAYLOAD_LINE=$(sed -n 's/^lines=\([0-9][0-9]*\).*/\1/p' "$RUN_FILE" | head -n 1); \
    test -n "$PAYLOAD_LINE"; \
    mkdir -p /build/extracted; \
    tail -n +"$PAYLOAD_LINE" "$RUN_FILE" | tar -zxf - -C /build/extracted


# Stage 2: Minimal runtime image with UniVPNCS CLI + SOCKS5/HTTP proxies
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    USER=root \
    HOME=/root \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    SOCKS5_PORT=1080 \
    HTTP_PORT=8888 \
    ENABLE_SOCKS5=1 \
    ENABLE_HTTP=1 \
    AUTO_RECONNECT=1 \
    RECONNECT_DELAY=5 \
    VPN_NAME=docker_vpn \
    VPN_PORT=443 \
    VPN_TUNNEL_MODE=3 \
    VPN_CERT_ENABLE=0 \
    VPN_CERT_INDEX=1 \
    VPN_GMSSL_ENABLE=0

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        expect \
        iproute2 \
        microsocks \
        net-tools \
        procps \
        psmisc \
        sudo \
        tinyproxy \
    && rm -rf /var/lib/apt/lists/*

# Install only CLI binaries & crypto libraries (skipping Qt5/GUI/PDFs)
RUN mkdir -p /usr/local/UniVPN/serviceclient \
             /usr/local/UniVPN/certificate \
             /usr/local/UniVPN/config \
             /usr/local/UniVPN/log \
             /root/UniVPN

COPY --from=extractor /build/extracted/serviceclient/ /usr/local/UniVPN/serviceclient/
COPY --from=extractor /build/extracted/sysconfig.ini /usr/local/UniVPN/sysconfig.ini

RUN mv /usr/local/UniVPN/serviceclient/libgmcrypto.so /lib/libgmcrypto.so \
    && ldconfig \
    && chmod 755 /usr/local/UniVPN/serviceclient/UniVPNCS \
    && chmod u+s /usr/local/UniVPN/serviceclient/UniVPNCS \
    && chmod 777 /usr/local/UniVPN/log

COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/connect.exp /usr/local/bin/connect.exp
COPY scripts/healthcheck.sh /usr/local/bin/healthcheck.sh
RUN chmod +x /usr/local/bin/entrypoint.sh \
             /usr/local/bin/connect.exp \
             /usr/local/bin/healthcheck.sh

EXPOSE 1080 8888

HEALTHCHECK --interval=30s --timeout=5s --start-period=25s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]

WORKDIR /usr/local/UniVPN/serviceclient
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

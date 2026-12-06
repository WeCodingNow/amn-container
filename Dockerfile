# AmneziaWG client container: brings up the tunnel from a read-only config
# mount, enforces a leak firewall, and serves SSH for `ssh -D` SOCKS5 proxying.
ARG ALPINE_VERSION=3.25
ARG GO_IMAGE=golang:1.25-alpine
ARG AWG_GO_VERSION=v3.1.20260812
ARG AWG_TOOLS_VERSION=v3.1.20260812

FROM ${GO_IMAGE} AS awg-go-build
ARG AWG_GO_VERSION
RUN apk add --no-cache git make
RUN git clone --branch "${AWG_GO_VERSION}" https://github.com/amnezia-vpn/amneziawg-go /src
WORKDIR /src
RUN make amneziawg-go

FROM alpine:${ALPINE_VERSION} AS awg-tools-build
ARG AWG_TOOLS_VERSION
RUN apk add --no-cache build-base git make linux-headers
RUN git clone --branch "${AWG_TOOLS_VERSION}" https://github.com/amnezia-vpn/amneziawg-tools /src
WORKDIR /src/src
RUN make PLATFORM=linux WITH_WGQUICK=yes WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no \
 && make install PLATFORM=linux WITH_WGQUICK=yes WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no DESTDIR=/out

FROM alpine:${ALPINE_VERSION}
LABEL org.opencontainers.image.title="amn-vpn" \
      org.opencontainers.image.description="AmneziaWG client with a leak firewall and an SSH SOCKS5 entry point" \
      org.opencontainers.image.source="https://github.com/amnezia-vpn/amneziawg-go"
RUN apk add --no-cache \
      bash \
      iproute2 \
      iptables \
      ip6tables \
      openssh-server \
      openssh-keygen \
      ca-certificates \
      curl
COPY --from=awg-go-build /src/amneziawg-go /usr/bin/amneziawg-go
COPY --from=awg-tools-build /out/ /
COPY entrypoint.sh healthcheck.sh /usr/local/bin/

ENV CONFIG_DIR=/etc/amnezia \
    AWG_INTERFACE=awg0 \
    SSH_ENABLE=auto \
    SSH_PORT=2222 \
    SSH_USER=proxy

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD ["/usr/local/bin/healthcheck.sh"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

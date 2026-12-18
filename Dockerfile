ARG TOR_VERSION
ARG LYREBIRD_VERSION
ARG WEBTUNNEL_VERSION

# Tor is compiled from the signed upstream tarball, never from distro packages.
# The base is pinned by digest so a rebuild cannot silently pick up a new image.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS tor-build
ARG TOR_VERSION

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Package versions are not pinned here. The base image is pinned by digest,
# and Debian removes superseded versions from trixie, so exact pins would
# break on security updates.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential \
      pkg-config \
      ca-certificates \
      curl \
      gpg \
      gpgv \
      libevent-dev \
      libssl-dev \
      zlib1g-dev \
      libzstd-dev \
      liblzma-dev \
      libseccomp-dev \
      libcap-dev \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /src
COPY keys/tor-release.asc scripts/verify-tor-source.sh scripts/collect-libs.sh /src/

RUN gpg --dearmor < /src/tor-release.asc > /src/tor-release.gpg \
 && chmod +x /src/verify-tor-source.sh \
 && /src/verify-tor-source.sh "$TOR_VERSION" /src/tor-release.gpg /src/work

RUN tar -xzf "/src/work/tor-$TOR_VERSION.tar.gz" -C /src

WORKDIR /src/tor-${TOR_VERSION}

# Fail closed: the configure summary must show seccomp and zstd support.
RUN ./configure \
      --prefix=/usr \
      --sysconfdir=/etc \
      --localstatedir=/var \
      --disable-asciidoc \
      --disable-manpage \
      --disable-html-manual \
      --disable-unittests \
      2>&1 | tee /src/configure.out \
 && grep -Eq 'libseccomp \(--disable-seccomp\):[[:space:]]+yes' /src/configure.out \
 && grep -Eq 'libzstd \(--enable-zstd\):[[:space:]]+yes' /src/configure.out \
 && make -j"$(nproc)" \
 && make install DESTDIR=/out

RUN chmod +x /src/collect-libs.sh \
 && /src/collect-libs.sh /out/usr/bin/tor /rootfs \
 && mkdir -p /rootfs/usr/bin \
 && cp -a /out/usr/bin/tor /rootfs/usr/bin/tor \
 && mkdir -p /rootfs/usr/share/tor \
 && cp -a /out/usr/share/tor/geoip /out/usr/share/tor/geoip6 /rootfs/usr/share/tor/ \
 && mkdir -p /var/lib/tor \
 && chown 65532:65532 /var/lib/tor \
 && chmod 0700 /var/lib/tor

# torinit is a static Go binary. No cgo, no external modules.
FROM golang:1.27.5-trixie@sha256:0927a69e8e51ee2a7c8a9eebd81faf0dc9b363f3192a7e84f8c9b41635565f3c AS torinit-build
ARG TORINIT_VERSION=dev

WORKDIR /src
COPY go.mod ./
COPY cmd/ ./cmd/
COPY internal/ ./internal/

RUN CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w -X main.version=${TORINIT_VERSION}" \
      -o /torinit ./cmd/torinit

# lyrebird is the obfs4 pluggable transport. The tag is pinned in
# LYREBIRD_VERSION and the main package path is ./cmd/lyrebird.
FROM golang:1.27.5-trixie@sha256:0927a69e8e51ee2a7c8a9eebd81faf0dc9b363f3192a7e84f8c9b41635565f3c AS pt-build
ARG LYREBIRD_VERSION
ARG LYREBIRD_COMMIT
ARG WEBTUNNEL_VERSION
ARG WEBTUNNEL_COMMIT

ENV GOFLAGS=-mod=readonly \
    GOTOOLCHAIN=local

RUN set -eu; \
    [ -n "${LYREBIRD_COMMIT}" ] || { echo "LYREBIRD_COMMIT is required" >&2; exit 1; }; \
    git clone --depth 1 --branch "${LYREBIRD_VERSION}" \
      https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/lyrebird.git /src/lyrebird; \
    [ "$(git -C /src/lyrebird rev-parse HEAD)" = "${LYREBIRD_COMMIT}" ] \
      || { echo "lyrebird ${LYREBIRD_VERSION} does not match commit ${LYREBIRD_COMMIT}" >&2; exit 1; }

WORKDIR /src/lyrebird

# lyrebird 0.10.0 pins golang.org/x/net v0.59.0, github.com/pion/dtls/v3
# v3.1.5 and github.com/klauspost/compress v1.19.2, which have CRITICAL and HIGH
# advisories fixed in x/net v0.64.0, dtls v3.1.14 and compress v1.20.2. Bump
# them at build time until upstream releases a new tag.
RUN go get golang.org/x/net@v0.64.0 github.com/pion/dtls/v3@v3.1.16 \
      github.com/klauspost/compress@v1.20.2 && \
    CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w -X main.lyrebirdVersion=${LYREBIRD_VERSION}" \
      -o /pt/lyrebird ./cmd/lyrebird

# hadolint ignore=DL3059
RUN set -eu; \
    [ -n "${WEBTUNNEL_COMMIT}" ] || { echo "WEBTUNNEL_COMMIT is required" >&2; exit 1; }; \
    git clone --depth 1 --branch "${WEBTUNNEL_VERSION}" \
      https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/webtunnel.git /src/webtunnel; \
    [ "$(git -C /src/webtunnel rev-parse HEAD)" = "${WEBTUNNEL_COMMIT}" ] \
      || { echo "webtunnel ${WEBTUNNEL_VERSION} does not match commit ${WEBTUNNEL_COMMIT}" >&2; exit 1; }

WORKDIR /src/webtunnel

RUN CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w" \
      -o /pt/webtunnel ./main/server

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd AS runtime
ARG TOR_VERSION
ARG REVISION=unknown

LABEL org.opencontainers.image.source="https://github.com/Unshakled-Inc/tor-relay" \
      org.opencontainers.image.licenses="BSD-3-Clause" \
      org.opencontainers.image.vendor="Unshakled Inc." \
      org.opencontainers.image.version="${TOR_VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.title="tor-relay"

ENV TORINIT_VARIANT=runtime

COPY --from=tor-build /rootfs/ /
COPY --from=torinit-build /torinit /usr/local/bin/torinit
COPY --from=pt-build /pt/lyrebird /usr/local/bin/lyrebird
COPY --from=pt-build /pt/webtunnel /usr/local/bin/webtunnel
COPY --from=tor-build --chown=65532:65532 --chmod=0700 /var/lib/tor /var/lib/tor

USER 65532:65532
VOLUME /var/lib/tor
EXPOSE 9001

STOPSIGNAL SIGINT

ENTRYPOINT ["/usr/local/bin/torinit"]
CMD ["run"]

HEALTHCHECK --interval=60s --timeout=5s --start-period=120s CMD ["/usr/local/bin/torinit","healthcheck"]

# The debug variant adds nyx on top of the same tor and pluggable transport
# binaries. It uses the same pinned Debian base as the builder.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS debug
ARG TOR_VERSION
ARG REVISION=unknown

LABEL org.opencontainers.image.source="https://github.com/Unshakled-Inc/tor-relay" \
      org.opencontainers.image.licenses="BSD-3-Clause" \
      org.opencontainers.image.vendor="Unshakled Inc." \
      org.opencontainers.image.version="${TOR_VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.title="tor-relay-debug"

# Package versions are not pinned here. The base image is pinned by digest,
# and Debian removes superseded versions from trixie, so exact pins would
# break on security updates. Upgrade the base packages so the debug image
# does not keep an older library from the pinned base.
# hadolint ignore=DL3008
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      nyx \
 && rm -rf /var/lib/apt/lists/*

COPY --from=tor-build /rootfs/ /
COPY --from=torinit-build /torinit /usr/local/bin/torinit
COPY --from=pt-build /pt/lyrebird /usr/local/bin/lyrebird
COPY --from=pt-build /pt/webtunnel /usr/local/bin/webtunnel
COPY --from=tor-build --chown=65532:65532 --chmod=0700 /var/lib/tor /var/lib/tor

RUN groupadd --gid 65532 nonroot \
 && useradd --uid 65532 --gid 65532 --home-dir /var/lib/tor --no-create-home --shell /usr/sbin/nologin nonroot

ENV TORINIT_VARIANT=debug \
    HOME=/var/lib/tor

USER 65532:65532
VOLUME /var/lib/tor
EXPOSE 9001

STOPSIGNAL SIGINT

ENTRYPOINT ["/usr/local/bin/torinit"]
CMD ["run"]

HEALTHCHECK --interval=60s --timeout=5s --start-period=120s CMD ["/usr/local/bin/torinit","healthcheck"]


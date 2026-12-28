# ── build stage ──────────────────────────────────────────────
# Digest-pinned so a build today and a build next year use byte-identical
# base layers; a tag alone (golang:1.25-alpine) can move under you. Pin
# corresponds to golang:1.25-alpine as of 2026-08-17 — see
# DEPLOY.md "供应链: 基础镜像 digest" for the bump procedure and review cadence.
#
# --platform=$BUILDPLATFORM: the compiler always runs natively on the build
# host and cross-compiles for the target (pure Go, CGO off), so a multi-arch
# `docker buildx build --platform linux/amd64,linux/arm64` needs no QEMU
# emulation of the Go toolchain.
FROM --platform=$BUILDPLATFORM golang:1.25-alpine@sha256:1e0126852075c9c60731c8ba49088448b91f63e2aed97ca9d1a9791622a05946 AS build
WORKDIR /src

# Dependencies first: this layer is cached until go.mod/go.sum change.
COPY go.mod go.sum ./
RUN go mod download

COPY . .
ARG VERSION=dev
# Set automatically by BuildKit from --platform (defaults to the host).
ARG TARGETOS
ARG TARGETARCH
# CGO off keeps the binary static — that is what lets the runtime stage be
# this thin and the process run with a read-only root filesystem.
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath \
    -ldflags "-s -w -X main.version=${VERSION}" \
    -o /out/geoverse ./cmd/geoverse

# Empty directory used to create the cache mount point with the right owner
# without a RUN step in the runtime stage (see below).
RUN mkdir -p /out/empty

# ── runtime stage ────────────────────────────────────────────
# Pin corresponds to alpine:3.20 as of 2026-08-17; same bump procedure as
# the build stage above.
#
# No RUN steps here on purpose: a RUN in the target-arch stage would have to
# execute under QEMU for every non-native platform. Nothing needs one — the
# alpine base already ships ca-certificates-bundle (TLS to remote
# PostGIS/MySQL) and busybox wget (the HEALTHCHECK below).
FROM alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc

COPY --from=build /out/geoverse /usr/local/bin/geoverse

# Out-of-the-box config + sample data, so `docker run -p 8080:8080 <image>`
# serves something instead of exiting on a missing config. Owned by root and
# read-only to the service user: the WebUI detects this and stays read-only.
# Real deployments bind-mount their own file over /etc/geoverse/config.yaml.
COPY deploy/image/config.yaml /etc/geoverse/config.yaml
COPY examples/data/ /usr/share/geoverse/examples/

# Disk-cache mount point, pre-owned by the service user. A fresh named volume
# mounted here inherits this ownership; without it Docker creates the mount
# point as root and the cache writes fail with EACCES.
COPY --from=build --chown=10001:10001 /out/empty /var/cache/geoverse

# Numeric UID, not just a name: Kubernetes' runAsNonRoot admission check
# cannot verify a username against the image, so a named-only USER is
# rejected by `securityContext.runAsNonRoot: true`. No /etc/passwd entry is
# needed — nothing in the process looks the user up by name.
USER 10001:10001
EXPOSE 8080

# Probes the readiness endpoint, which is exempt from API-key auth precisely
# so that infrastructure can reach it. Port is the in-container default; if
# you override server.port in config, override this too.
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/readyz || exit 1

ENTRYPOINT ["geoverse"]
CMD ["-config", "/etc/geoverse/config.yaml"]

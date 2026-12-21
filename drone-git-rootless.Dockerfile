# syntax=docker/dockerfile:1
# Stage 1: build drone-git from source against an up-to-date Go toolchain so
# the produced binary embeds the patched stdlib + golang.org/x/crypto.
# Hardened go -dev image (shell + git + apk) replaces golang:1.25.11.
FROM pkg.qa0.harness.io/ppblw9yprharzps_jtwt7g/hhi-images-fm7xmh/go:1.25.14-dev@sha256:89c2ba249d069751750a0df36b8d0a03ced25ed11b22ba82ea44d992f3eac930 AS drone-git-builder
WORKDIR /src
COPY drone-git/go.mod drone-git/go.sum ./
RUN go mod download
COPY drone-git/ .
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -ldflags='-s -w' \
        -o /out/drone-git ./

# Stage 2: build git-lfs from source under the same Go toolchain. The
# pre-built upstream tarball ships with go1.25.3 stdlib (drives the critical
# CVE in this image), so we re-vendor it here.
FROM pkg.qa0.harness.io/ppblw9yprharzps_jtwt7g/hhi-images-fm7xmh/go:1.25.14-dev@sha256:89c2ba249d069751750a0df36b8d0a03ced25ed11b22ba82ea44d992f3eac930 AS git-lfs-builder
ARG GIT_LFS_VERSION=v3.7.1
RUN git clone --depth 1 --branch ${GIT_LFS_VERSION} https://github.com/git-lfs/git-lfs.git /src
WORKDIR /src
# Pull patched x/* modules so the built binary doesn't embed stale crypto/net/sys/text (CI-23158).
RUN go get golang.org/x/crypto@v0.52.0 \
           golang.org/x/net@v0.55.0 \
           golang.org/x/sys@v0.45.0 \
           golang.org/x/text@v0.37.0 && \
    go mod tidy
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -ldflags='-s -w' \
        -o /out/git-lfs .

# Stage 3: runtime image. ubi10-minimal:10.2 ships openssl-libs 3.5.5-4.el10_2
# (resolves CVE-2026-45447) and refreshed perl/git RPMs.
# Generic OS base with no language runtime: hardened busybox -dev (shell + apk
# are needed for the RUN steps below and by drone-git's embedded posix scripts).
FROM pkg.qa0.harness.io/ppblw9yprharzps_jtwt7g/hhi-images-fm7xmh/busybox:1.38.0-dev@sha256:8f1cbcca29029476a2b20cc3b7c712764b8f9337dd3931ddebe2817debf9a78e
USER root

# microdnf packages replaced by catalogue apk packages: shadow-utils -> shadow,
# tar -> gnutar, openssh -> openssh-client. ca-certificates is kept explicitly.
# aws-cli-2 replaces the downloaded AWS CLI v2 installer (no URL download).
# GNU tools (tar, find, grep, sed, awk, ...) and curl are kept because busybox
# applets lack GNU options.
RUN apk add --no-cache \
      ca-certificates \
      unzip \
      git \
      gnutar \
      openssh-client \
      perl \
      shadow \
      findutils \
      aws-cli-2 \
      curl \
      bash \
      coreutils \
      grep \
      sed \
      gawk \
      gzip \
      diffutils \
      zip \
      less \
      file \
      gnupg \
      ncurses \
      util-linux-misc

COPY --from=git-lfs-builder /out/git-lfs /usr/local/bin/git-lfs
RUN chmod +x /usr/local/bin/git-lfs

RUN mkdir -p /etc/ssh && chmod -R 777 /etc/ssh

# Remove unnecessary SSL keys
RUN rm -rf /usr/share/doc/perl-IO-Socket-SSL \
          /usr/share/doc/perl-Net-SSLeay/examples/server_key.pem


# The hardened busybox base already owns uid/gid 1000 (user/group busybox); free them for drone.
RUN userdel busybox; (getent group busybox >/dev/null && groupdel busybox || true) \
    && groupadd -g 1000 drone && useradd -g drone -s /bin/sh -u 1000 -m drone
# Add enhanced binary with embedded scc and telemetry
# The binary embeds all posix scripts, so we don't need to copy them separately
COPY --from=drone-git-builder /out/drone-git /usr/local/bin/drone-git
RUN chmod +x /usr/local/bin/drone-git

# Create symlink for backward compatibility with old entrypoints
RUN ln -s /usr/local/bin/drone-git /usr/local/bin/clone

USER drone:drone
RUN chmod -R 777 /home/drone

# Use old entrypoint for backward compatibility (now points to enhanced binary)
ENTRYPOINT ["/usr/local/bin/clone"]
# The original image has no CMD; clear the hardened base's so it is not passed to clone.
CMD []

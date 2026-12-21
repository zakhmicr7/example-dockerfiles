# syntax=docker/dockerfile:1
# Stage 1: build drone-git from source against an up-to-date Go toolchain so
# the produced binary embeds the patched stdlib + golang.org/x/crypto.
# Hardened go -dev image replaces golang (builder stage needs shell and git).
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

# Stage 3: runtime image. ubi10-minimal has no hardened equivalent and the
# image ships no language runtime, so the hardened busybox -dev image (shell
# + apk, needed by the drone-git posix scripts) replaces it; packages come
# from the hardened catalogue via apk.
FROM pkg.qa0.harness.io/ppblw9yprharzps_jtwt7g/hhi-images-fm7xmh/busybox:1.38.0-dev@sha256:8f1cbcca29029476a2b20cc3b7c712764b8f9337dd3931ddebe2817debf9a78e
USER root

# microdnf packages -> catalogue: git, openssh (client, keygen, keyscan),
# perl, shadow-utils -> shadow, tar -> gnutar, findutils, unzip,
# ca-certificates. Also kept from the original image: bash, coreutils, curl,
# grep, sed, gawk, gzip, diffutils (GNU tools; busybox applets lack options).
# AWS CLI v2 comes from the aws-cli-2 package instead of the downloaded zip.
RUN apk add --no-cache \
      ca-certificates \
      unzip \
      git \
      gnutar \
      openssh-client \
      openssh-keygen \
      openssh-keyscan \
      perl \
      shadow \
      findutils \
      bash \
      coreutils \
      curl \
      grep \
      sed \
      gawk \
      gzip \
      diffutils \
      zip \
      less \
      file \
      util-linux-misc \
      gnupg \
      aws-cli-2

COPY --from=git-lfs-builder /out/git-lfs /usr/local/bin/git-lfs
RUN chmod +x /usr/local/bin/git-lfs

RUN mkdir -p /etc/ssh && chmod -R 777 /etc/ssh

# Remove unnecessary SSL keys
RUN rm -rf /usr/share/doc/perl-IO-Socket-SSL \
          /usr/share/doc/perl-Net-SSLeay/examples/server_key.pem


# The hardened busybox base already defines uid/gid 1000 (user "busybox"); free
# them so the original drone:drone (1000:1000) account can be created.
RUN u="$(getent passwd 1000 | cut -d: -f1)"; g="$(getent group 1000 | cut -d: -f1)"; \
    if [ -n "$u" ]; then userdel -f "$u" || true; fi; \
    if [ -n "$g" ]; then groupdel "$g" || true; fi; \
    rm -rf /home/busybox; \
    groupadd -g 1000 drone && useradd -g drone -m -s /bin/sh -u 1000 drone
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
